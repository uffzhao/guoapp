//
//  CastVirtualReceiver.swift
//  Runner
//
//  Lifecycle owner for the on-device virtual TV. A process-wide singleton that
//  starts/stops the loopback SSDP responder + DLNA HTTP server and binds them
//  to a media engine (AVPlayer in production, injectable for host tests).
//
//  Defaults to stopped; at most one instance ever binds the fixed ports.
//

import Foundation

public final class CastVirtualReceiver {
    public static let shared = CastVirtualReceiver()

    public enum Lifecycle: Error, Equatable {
        case alreadyStarting
        case bindFailed(String)
        /// A playback request arrived while the receiver was not running.
        case notRunning
        /// The supplied URL was missing or not an http/https resource.
        case invalidURL
        /// A transport argument was outside its valid domain (e.g. negative
        /// seek, volume outside 0...100). The engine is never touched.
        case invalidArgument
    }

    private enum Phase { case idle, starting, running, stopping }

    public let friendlyName = "红果鉴虚拟电视"
    public let manufacturer = "duanju"
    public let modelName = "VirtualTV"
    public private(set) var udn: String

    private let queue = DispatchQueue(label: "duanju.cast.receiver")
    private var ssdp: CastSsdpResponder?
    private var http: CastDLNAHttpServer?
    private var engine: CastMediaEngine?
    private var phase: Phase = .idle

    /// Forwarded from the active media engine (position/state/volume changes).
    public var onStatusChange: (() -> Void)?

    private static let udnDefaultsKey = "duanju.cast.virtualtv.udn"

    private init() {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: Self.udnDefaultsKey), existing.hasPrefix("uuid:") {
            udn = existing
        } else {
            udn = "uuid:\(UUID().uuidString.lowercased())"
            defaults.set(udn, forKey: Self.udnDefaultsKey)
        }
    }

    public var usn: String { "\(udn)::\(CastURN.mediaRendererDevice)" }

    public var isRunning: Bool {
        var running = false
        queue.sync { running = phase == .running }
        return running
    }

    public var snapshot: CastMediaSnapshot {
        var result = CastMediaSnapshot()
        queue.sync { result = engine?.snapshot ?? CastMediaSnapshot() }
        return result
    }

    /// The media engine owned by a running receiver (nil while stopped).
    /// The PlatformView uses it to attach its AVPlayerLayer.
    public var activeEngine: CastMediaEngine? {
        var result: CastMediaEngine?
        queue.sync { result = engine }
        return result
    }

    // MARK: lifecycle

    /// Starts the receiver. Idempotent: a running receiver reports immediate
    /// success and never creates a second listener.
    public func start(engine injected: CastMediaEngine? = nil,
                      completion: ((Result<Void, Error>) -> Void)? = nil) {
        queue.async { [self] in
            switch phase {
            case .running:
                completion?(.success(()))
                return
            case .starting:
                completion?(.failure(Lifecycle.alreadyStarting))
                return
            default:
                break
            }
            phase = .starting

            let media = injected ?? CastAVPlayerEngine()
            media.onStatusChange = { [weak self] in self?.onStatusChange?() }
            self.engine = media

            let gate = _StartGate()
            gate.onResult = { [self] result in
                self.queue.async {
                    switch result {
                    case .success:
                        self.phase = .running
                    case .failure(let error):
                        self.stopInternal()
                        self.phase = .idle
                        completion?(.failure(error))
                    }
                }
            }
            // Success completion is delivered once both listeners are ready.
            gate.onSuccess = { [self] in
                self.queue.async {
                    if self.phase == .starting {
                        self.phase = .running
                        completion?(.success(()))
                    }
                }
            }

            let http = CastDLNAHttpServer(queue: self.queue) { [weak self] request in
                self?.route(request) ?? CastHTTPResponse(status: 503, reason: "Unavailable",
                                                         contentType: "text/plain; charset=utf-8",
                                                         body: Data("receiver stopping".utf8))
            }
            http.onReady = { gate.signal() }
            http.onFailure = { gate.fail(Lifecycle.bindFailed("http: \($0)")) }

            let ssdp = CastSsdpResponder(queue: self.queue, usn: { [weak self] in
                self?.usn ?? ""
            })
            ssdp.onReady = { gate.signal() }
            ssdp.onFailure = { gate.fail(Lifecycle.bindFailed("ssdp: \($0)")) }

            do {
                try http.start()
                try ssdp.start()
            } catch {
                http.stop()
                ssdp.stop()
                gate.fail(error)
                return
            }
            self.http = http
            self.ssdp = ssdp
        }
    }

    /// Stops SSDP/HTTP, tears down the media engine and releases the ports.
    public func stop(completion: (() -> Void)? = nil) {
        queue.async { [self] in
            switch phase {
            case .idle:
                completion?()
                return
            case .stopping:
                completion?()
                return
            default:
                phase = .stopping
            }

            let active = (http?.isBound ?? false ? 1 : 0) + (ssdp?.isBound ?? false ? 1 : 0)
            if active == 0 {
                finishStop(completion)
                return
            }
            var remaining = active
            let decrement = { [self] in
                self.queue.async {
                    remaining -= 1
                    if remaining == 0 { self.finishStop(completion) }
                }
            }
            http?.onStopped = decrement
            ssdp?.onStopped = decrement
            http?.stop()
            ssdp?.stop()
        }
    }

    private func stopInternal() {
        http?.stop()
        ssdp?.stop()
        engine?.teardown()
        engine = nil
        http = nil
        ssdp = nil
    }

    private func finishStop(_ completion: (() -> Void)?) {
        engine?.teardown()
        engine = nil
        http = nil
        ssdp = nil
        phase = .idle
        completion?()
    }

    // MARK: standalone URL playback (playUrl channel)

    /// Loads and plays an arbitrary http(s) URL directly, bypassing SOAP.
    /// Lets the debug page verify picture on its own after the cast sender
    /// has torn its session down; the engine is never touched on failure.
    public func play(url rawURL: String,
                     metadata: String? = nil,
                     completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            guard self.phase == .running, let engine = self.engine else {
                completion(.failure(Lifecycle.notRunning))
                return
            }
            guard let url = URL(string: rawURL),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                completion(.failure(Lifecycle.invalidURL))
                return
            }
            engine.load(url: url, metadata: metadata)
            engine.play()
            completion(.success(()))
        }
    }

    // MARK: in-page transport controls

    /// Pauses the current item. Fails with `.notRunning` when stopped; the
    /// engine is only touched while the receiver is running.
    public func pausePlayback(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            guard self.phase == .running, let engine = self.engine else {
                completion(.failure(Lifecycle.notRunning))
                return
            }
            engine.pause()
            completion(.success(()))
        }
    }

    /// Resumes playback of the current item.
    public func resumePlayback(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            guard self.phase == .running, let engine = self.engine else {
                completion(.failure(Lifecycle.notRunning))
                return
            }
            engine.play()
            completion(.success(()))
        }
    }

    /// Stops playback and resets the position on the engine.
    public func stopPlayback(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            guard self.phase == .running, let engine = self.engine else {
                completion(.failure(Lifecycle.notRunning))
                return
            }
            engine.stop()
            completion(.success(()))
        }
    }

    /// Seeks to an absolute position in seconds; negative values are rejected
    /// before the engine is touched.
    public func seekPlayback(seconds: Double,
                             completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            guard self.phase == .running, let engine = self.engine else {
                completion(.failure(Lifecycle.notRunning))
                return
            }
            guard seconds.isFinite, seconds >= 0 else {
                completion(.failure(Lifecycle.invalidArgument))
                return
            }
            engine.seek(seconds: seconds)
            completion(.success(()))
        }
    }

    /// Sets the renderer volume; the valid domain is the UPnP 0...100 range.
    public func setPlaybackVolume(_ value: Int,
                                  completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            guard self.phase == .running, let engine = self.engine else {
                completion(.failure(Lifecycle.notRunning))
                return
            }
            guard (0...100).contains(value) else {
                completion(.failure(Lifecycle.invalidArgument))
                return
            }
            engine.setVolume(value)
            completion(.success(()))
        }
    }

    // MARK: HTTP / SOAP routing

    private func route(_ request: CastHTTPRequest) -> CastHTTPResponse {
        switch (request.method.uppercased(), request.path) {
        case ("GET", "/description.xml"):
            return .xml(CastDescription.deviceXML(
                udn: udn, friendlyName: friendlyName,
                manufacturer: manufacturer, modelName: modelName))
        case ("GET", "/service/avtransport.xml"):
            return .xml(CastDescription.avTransportSCPD)
        case ("GET", "/service/rendering.xml"):
            return .xml(CastDescription.renderingControlSCPD)
        case ("POST", "/control/avtransport"):
            return control(request, service: CastURN.avTransport)
        case ("POST", "/control/rendering"):
            return control(request, service: CastURN.renderingControl)
        default:
            return CastHTTPResponse(status: 404, reason: "Not Found",
                                    contentType: "text/plain; charset=utf-8",
                                    body: Data("not found".utf8))
        }
    }

    private func control(_ request: CastHTTPRequest, service: String) -> CastHTTPResponse {
        let call: CastSoapCall
        do {
            call = try CastSoap.parseCall(
                soapActionHeader: request.header("SOAPAction"),
                body: String(data: request.body, encoding: .utf8) ?? "")
        } catch {
            return fault(code: "400", description: "Invalid SOAP request")
        }

        do {
            let elements = try dispatch(service: service, call: call)
            return .xml(CastSoap.response(service: service, action: call.action, elements: elements))
        } catch let error as ControlError {
            return fault(code: error.code, description: error.message)
        } catch {
            return fault(code: "501", description: "Action failed")
        }
    }

    private func fault(code: String, description: String) -> CastHTTPResponse {
        CastHTTPResponse(status: 500, reason: "Internal Server Error",
                         contentType: "text/xml; charset=utf-8",
                         body: Data(CastSoap.fault(code: code, description: description).utf8))
    }

    private struct ControlError: Error {
        let code: String
        let message: String
        static let invalidArgs = ControlError(code: "402", message: "Invalid Args")
        static let invalidAction = ControlError(code: "401", message: "Invalid Action")
    }

    private func dispatch(service: String, call: CastSoapCall) throws -> [(name: String, value: String)] {
        guard let media = engine else { throw ControlError(code: "701", message: "No media engine") }

        if service == CastURN.avTransport {
            switch call.action {
            case "SetAVTransportURI":
                let raw = call.arguments["CurrentURI"] ?? ""
                guard let url = URL(string: raw),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else {
                    throw ControlError.invalidArgs
                }
                media.load(url: url, metadata: call.arguments["CurrentURIMetaData"])
                return []
            case "Play":
                media.play()
                return []
            case "Pause":
                media.pause()
                return []
            case "Stop":
                media.stop()
                return []
            case "Seek":
                let unit = (call.arguments["Unit"] ?? "REL_TIME").uppercased()
                guard unit == "REL_TIME",
                      let target = CastRelTime.parse(call.arguments["Target"]) else {
                    throw ControlError.invalidArgs
                }
                media.seek(seconds: target)
                return []
            case "GetPositionInfo":
                let snap = media.snapshot
                return [
                    ("Track", "0"),
                    ("TrackDuration", CastRelTime.format(seconds: snap.duration)),
                    ("RelTime", CastRelTime.format(seconds: snap.position)),
                ]
            case "GetTransportInfo":
                return [("CurrentTransportState", media.snapshot.state.rawValue)]
            default:
                throw ControlError.invalidAction
            }
        }

        if service == CastURN.renderingControl {
            switch call.action {
            case "SetVolume":
                guard let raw = call.arguments["DesiredVolume"], let value = Int(raw) else {
                    throw ControlError.invalidArgs
                }
                media.setVolume(value)
                return []
            case "GetVolume":
                return [("CurrentVolume", String(media.snapshot.volume))]
            case "SetMute":
                let raw = (call.arguments["DesiredMute"] ?? "").lowercased()
                media.setMuted(raw == "1" || raw == "true")
                return []
            case "GetMute":
                return [("CurrentMute", media.snapshot.muted ? "1" : "0")]
            default:
                throw ControlError.invalidAction
            }
        }

        throw ControlError.invalidAction
    }
}

// MARK: - start readiness gate

/// Fires `onSuccess` once two ready signals arrive, or `onResult(.failure)`
/// on the first failure (whichever comes first, one-shot).
private final class _StartGate {
    private let lock = NSLock()
    private var readyCount = 0
    private var fired = false
    var onResult: ((Result<Void, Error>) -> Void)?
    var onSuccess: (() -> Void)?

    func signal() {
        lock.lock()
        readyCount += 1
        let done = readyCount >= 2 && !fired
        if done { fired = true }
        lock.unlock()
        if done {
            onSuccess?()
            onResult?(.success(()))
        }
    }

    func fail(_ error: Error) {
        lock.lock()
        let shouldFire = !fired
        if shouldFire { fired = true }
        lock.unlock()
        if shouldFire { onResult?(.failure(error)) }
    }
}
