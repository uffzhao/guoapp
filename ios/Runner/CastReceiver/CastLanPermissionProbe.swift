//
//  CastLanPermissionProbe.swift
//  Runner
//
//  Flutter-free core behind the `duanju/cast-lan-permission` channel.
//
//  Physical SSDP multicast on iOS needs two independent gates:
//    1. the Multicast Networking entitlement, signed into the installed
//       build (Apple manual approval required on the Developer portal);
//    2. the user's Local Network privacy grant (the system prompt).
//
//  Apple exposes no public API to read either fact directly. The entitlement
//  is read through the exported-but-private SecTask SPI (resolved via dlsym
//  so this file needs no bridging header and degrades to `false` when the
//  symbols are unavailable), and the privacy state is inferred from a
//  link-local NWConnection probe — the documented trigger for the prompt.
//
//  Every decision is either pure or hidden behind a protocol so the whole
//  file is covered by macOS host XCTests without a device or a live network.
//

import Foundation
import Network

/// Wire-level Local Network privacy states shared with the Dart side.
enum CastLocalNetworkAuthState: String, Equatable {
    case undetermined
    case granted
    case denied
}

/// Snapshot returned over the permission channel.
struct CastLanPermissionPayload: Equatable {
    let multicastEntitlement: Bool
    let localNetwork: CastLocalNetworkAuthState

    var wireDictionary: [String: Any] {
        return [
            "multicastEntitlement": multicastEntitlement,
            "localNetwork": localNetwork.rawValue,
        ]
    }
}

/// Reads whether the Multicast Networking entitlement is effective.
protocol CastEntitlementReading {
    func hasMulticastEntitlement() -> Bool
}

/// Default entitlement reader backed by the SecTask private SPI.
///
/// `SecTaskCreateFromSelf` / `SecTaskCopyValueForEntitlement` are exported by
/// Security.framework on iOS and macOS but missing from the public SDK
/// headers. Resolving them dynamically keeps this source self-contained
/// (the host SwiftPM package has no Runner bridging header) and means a
/// stripped/future OS simply yields `false` instead of a dyld crash.
struct CastSecTaskEntitlementReader: CastEntitlementReading {
    static let multicastEntitlementKey = "com.apple.developer.networking.multicast"
    private static let frameworkPath =
        "/System/Library/Frameworks/Security.framework/Security"

    func hasMulticastEntitlement() -> Bool {
        guard let handle = dlopen(Self.frameworkPath, RTLD_NOW) else {
            return false
        }
        typealias CreateFromSelfFn =
            @convention(c) (CFAllocator?) -> CFTypeRef?
        typealias CopyValueFn =
            @convention(c) (
                CFTypeRef, CFString,
                UnsafeMutablePointer<Unmanaged<CFError>?>?
            ) -> CFTypeRef?

        guard
            let createSymbol = dlsym(handle, "SecTaskCreateFromSelf"),
            let copySymbol = dlsym(handle, "SecTaskCopyValueForEntitlement")
        else {
            return false
        }
        let createFromSelf = unsafeBitCast(
            createSymbol, to: CreateFromSelfFn.self
        )
        let copyValue = unsafeBitCast(copySymbol, to: CopyValueFn.self)

        guard let task = createFromSelf(nil) else { return false }
        let key = Self.multicastEntitlementKey as CFString
        guard let value = copyValue(task, key, nil) else { return false }
        if let boolValue = value as? Bool {
            return boolValue
        }
        return (value as? NSNumber)?.boolValue ?? false
    }
}

/// Probes Local Network privacy authorization.
///
/// Contract: after `cancel()` the completion must never be called.
protocol CastLocalNetworkProbing: AnyObject {
    func probe(
        timeout: TimeInterval,
        completion: @escaping (CastLocalNetworkAuthState) -> Void
    )
    func cancel()
}

/// NWConnection-based implementation. Starting a UDP connection to a
/// link-local address is the documented way to trigger the Local Network
/// privacy prompt: `.ready` means the grant exists, a waiting/failed
/// `EACCES`/`EPERM` means denial, and anything else stays undetermined
/// until the timeout (the prompt may still be on screen).
final class CastNWLocalNetworkProbe: CastLocalNetworkProbing {
    static let linkLocalHost = "169.254.1.1"
    static let linkLocalPort = NWEndpoint.Port(rawValue: 1900)!

    private let queue = DispatchQueue(
        label: "com.duanju.cast.lan-permission-probe"
    )
    private var connection: NWConnection?
    private var timeoutWork: DispatchWorkItem?
    private var didFinish = false

    /// Pure classification of a Network error into a privacy state.
    static func classify(
        posixCode: Int32,
        description: String
    ) -> CastLocalNetworkAuthState {
        if posixCode == EACCES || posixCode == EPERM {
            return .denied
        }
        if description.range(
            of: "permission",
            options: .caseInsensitive
        ) != nil {
            return .denied
        }
        return .undetermined
    }

    static func classify(_ error: NWError) -> CastLocalNetworkAuthState {
        switch error {
        case .posix(let code):
            return classify(
                posixCode: code.rawValue,
                description: error.localizedDescription
            )
        default:
            return classify(
                posixCode: 0,
                description: error.localizedDescription
            )
        }
    }

    func probe(
        timeout: TimeInterval,
        completion: @escaping (CastLocalNetworkAuthState) -> Void
    ) {
        let connection = NWConnection(
            host: NWEndpoint.Host(Self.linkLocalHost),
            port: Self.linkLocalPort,
            using: .udp
        )
        self.connection = connection

        let finish: (CastLocalNetworkAuthState) -> Void = { [weak self] state in
            self?.queue.async {
                guard let self, !self.didFinish else { return }
                self.didFinish = true
                self.timeoutWork?.cancel()
                self.connection?.cancel()
                completion(state)
            }
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                // A ready UDP path proves Local Network access was granted.
                finish(.granted)
            case .waiting(let error):
                // Denial is terminal; other waiting errors mean the prompt is
                // still pending or the network is unavailable — keep waiting.
                if Self.classify(error) == .denied {
                    finish(.denied)
                }
            case .failed(let error):
                finish(Self.classify(error))
            case .setup, .preparing, .cancelled:
                break
            @unknown default:
                break
            }
        }

        let work = DispatchWorkItem {
            finish(.undetermined)
        }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + timeout, execute: work)
        connection.start(queue: queue)
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            self.didFinish = true
            self.timeoutWork?.cancel()
            self.connection?.cancel()
        }
    }
}

/// Holds the cached privacy state and serializes probing. All public methods
/// are safe to call from any queue; the Flutter wrapper marshals replies to
/// the main queue itself.
final class CastLanPermissionController {
    static let defaultProbeTimeout: TimeInterval = 10

    private let entitlementEnabled: Bool
    private let probeFactory: () -> CastLocalNetworkProbing
    private let lock = NSLock()
    private var cachedState: CastLocalNetworkAuthState = .undetermined
    private var activeProbe: CastLocalNetworkProbing?

    init(
        entitlementReader: CastEntitlementReading =
            CastSecTaskEntitlementReader(),
        probeFactory: @escaping () -> CastLocalNetworkProbing = {
            CastNWLocalNetworkProbe()
        }
    ) {
        self.entitlementEnabled = entitlementReader.hasMulticastEntitlement()
        self.probeFactory = probeFactory
    }

    /// Read-only snapshot; never starts a probe or triggers the prompt.
    func currentPayload() -> CastLanPermissionPayload {
        lock.lock()
        defer { lock.unlock() }
        return CastLanPermissionPayload(
            multicastEntitlement: entitlementEnabled,
            localNetwork: cachedState
        )
    }

    /// Actively probes the Local Network grant (first call shows the system
    /// prompt). A newer request cancels the in-flight probe, and a canceled
    /// probe can no longer overwrite the cached state.
    func requestLocalNetwork(
        timeout: TimeInterval = CastLanPermissionController.defaultProbeTimeout,
        completion: @escaping (CastLanPermissionPayload) -> Void
    ) {
        let probe = probeFactory()
        lock.lock()
        activeProbe?.cancel()
        activeProbe = probe
        lock.unlock()

        probe.probe(timeout: timeout) { [weak self] state in
            guard let self else { return }
            self.lock.lock()
            self.cachedState = state
            self.activeProbe = nil
            self.lock.unlock()
            completion(
                CastLanPermissionPayload(
                    multicastEntitlement: self.entitlementEnabled,
                    localNetwork: state
                )
            )
        }
    }
}

/// Channel method names shared with `CastLanPermissionChannel` (Flutter glue)
/// and the Dart `castLanPermissionChannel` constant.
enum CastLanPermissionChannelMethod: String {
    case capabilities
    case requestLocalNetwork
}

extension CastLanPermissionController {
    /// Flutter-free core of the method-channel handler so the wire contract
    /// is covered by host XCTests. Returns false for unknown methods.
    @discardableResult
    func handle(
        method: String,
        reply: @escaping ([String: Any]) -> Void,
        unknownMethod: () -> Void
    ) -> Bool {
        switch CastLanPermissionChannelMethod(rawValue: method) {
        case .capabilities:
            reply(currentPayload().wireDictionary)
            return true
        case .requestLocalNetwork:
            requestLocalNetwork { payload in
                reply(payload.wireDictionary)
            }
            return true
        case nil:
            unknownMethod()
            return false
        }
    }
}
