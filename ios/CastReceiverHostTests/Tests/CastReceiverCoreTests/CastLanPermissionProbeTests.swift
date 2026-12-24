//
//  CastLanPermissionProbeTests.swift
//  CastReceiverCoreTests
//
//  Host-side coverage for the multicast entitlement + Local Network privacy
//  permission core. The NWConnection probe itself is not exercised live here:
//  a headless `swift test` run must not trigger macOS Local Network prompt
//  dialogs. The thin NW wrapper is verified by iOS simulator typecheck and
//  Task 19 real-device evidence; every decision it relies on is pure and
//  covered below through fakes and the classify() helper.
//

import XCTest
import Network
@testable import CastReceiverCore

private final class FakeEntitlementReader: CastEntitlementReading {
    private let enabled: Bool
    init(enabled: Bool) { self.enabled = enabled }
    func hasMulticastEntitlement() -> Bool { enabled }
}

private final class FakeProbe: CastLocalNetworkProbing {
    private(set) var cancellations = 0
    private(set) var observedTimeouts: [TimeInterval] = []
    private let outcome: CastLocalNetworkAuthState

    init(outcome: CastLocalNetworkAuthState) {
        self.outcome = outcome
    }

    func probe(timeout: TimeInterval,
               completion: @escaping (CastLocalNetworkAuthState) -> Void) {
        observedTimeouts.append(timeout)
        completion(outcome)
    }

    func cancel() {
        cancellations += 1
    }
}

private final class PendingProbe: CastLocalNetworkProbing {
    private(set) var cancellations = 0
    private var stored: ((CastLocalNetworkAuthState) -> Void)?

    func probe(timeout: TimeInterval,
               completion: @escaping (CastLocalNetworkAuthState) -> Void) {
        stored = completion
    }

    func resolve(_ state: CastLocalNetworkAuthState) {
        stored?(state)
        stored = nil
    }

    func cancel() {
        cancellations += 1
        // Mirrors the real probe contract: after cancel() the completion
        // closure must never fire again.
        stored = nil
    }
}

final class CastLanPermissionProbeTests: XCTestCase {

    // MARK: - payload wire contract

    func testPayloadWireDictionaryUsesStableKeysAndRawValues() {
        for state in [CastLocalNetworkAuthState.undetermined, .granted, .denied] {
            let payload = CastLanPermissionPayload(
                multicastEntitlement: true,
                localNetwork: state
            )
            let wire = payload.wireDictionary
            XCTAssertEqual(wire["multicastEntitlement"] as? Bool, true)
            XCTAssertEqual(wire["localNetwork"] as? String, state.rawValue)
        }

        let denied = CastLanPermissionPayload(
            multicastEntitlement: false,
            localNetwork: .denied
        )
        XCTAssertEqual(denied.wireDictionary["multicastEntitlement"] as? Bool, false)
        XCTAssertEqual(denied.wireDictionary["localNetwork"] as? String, "denied")
    }

    func testPayloadsAreEquatableByBothFields() {
        let a = CastLanPermissionPayload(multicastEntitlement: true, localNetwork: .granted)
        let b = CastLanPermissionPayload(multicastEntitlement: true, localNetwork: .granted)
        let c = CastLanPermissionPayload(multicastEntitlement: false, localNetwork: .granted)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
    }

    // MARK: - error classification (pure)

    func testClassifyMapsPermissionErrorsToDeniedAndEverythingElseToUndetermined() {
        XCTAssertEqual(
            CastNWLocalNetworkProbe.classify(posixCode: EACCES, description: "Permission denied"),
            .denied
        )
        XCTAssertEqual(
            CastNWLocalNetworkProbe.classify(posixCode: EPERM, description: "Operation not permitted"),
            .denied
        )
        XCTAssertEqual(
            CastNWLocalNetworkProbe.classify(posixCode: EHOSTDOWN, description: "Host is down"),
            .undetermined
        )
        XCTAssertEqual(
            CastNWLocalNetworkProbe.classify(posixCode: 0, description: "Local Network permission denied"),
            .denied,
            "Non-posix errors must still be classified through their description text"
        )
        XCTAssertEqual(
            CastNWLocalNetworkProbe.classify(posixCode: 0, description: "generic failure"),
            .undetermined
        )
    }

    func testClassifyNWErrorWrapsPosixAndOtherErrorKinds() {
        XCTAssertEqual(
            CastNWLocalNetworkProbe.classify(.posix(.EACCES)),
            .denied
        )
        let dnsError = NWError.dns(DNSServiceErrorType(kDNSServiceErr_BadFlags))
        XCTAssertEqual(
            CastNWLocalNetworkProbe.classify(dnsError),
            .undetermined,
            "DNS errors carry no Local Network permission signal"
        )
    }

    // MARK: - controller capabilities

    func testCapabilitiesStartUndeterminedAndNeverTriggerAProbe() {
        var factoryCalls = 0
        let controller = CastLanPermissionController(
            entitlementReader: FakeEntitlementReader(enabled: true),
            probeFactory: {
                factoryCalls += 1
                return FakeProbe(outcome: .granted)
            }
        )

        let payload = controller.currentPayload()

        XCTAssertTrue(payload.multicastEntitlement)
        XCTAssertEqual(payload.localNetwork, .undetermined)
        XCTAssertEqual(factoryCalls, 0, "capabilities() is a read-only snapshot and must not prompt")
    }

    func testEntitlementFlagIsReadOnceAndReflectedInEveryPayload() {
        let controller = CastLanPermissionController(
            entitlementReader: FakeEntitlementReader(enabled: false),
            probeFactory: { FakeProbe(outcome: .granted) }
        )

        let expectation = expectation(description: "request completes")
        controller.requestLocalNetwork(timeout: 3) { payload in
            XCTAssertFalse(payload.multicastEntitlement)
            XCTAssertEqual(payload.localNetwork, .granted)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2)

        XCTAssertFalse(controller.currentPayload().multicastEntitlement)
        XCTAssertEqual(controller.currentPayload().localNetwork, .granted)
    }

    func testRequestLocalNetworkCachesEveryOutcomeAndForwardsTimeout() {
        for outcome in [CastLocalNetworkAuthState.granted, .denied, .undetermined] {
            let probe = FakeProbe(outcome: outcome)
            let controller = CastLanPermissionController(
                entitlementReader: FakeEntitlementReader(enabled: true),
                probeFactory: { probe }
            )

            let expectation = expectation(description: "probe outcome \(outcome.rawValue)")
            controller.requestLocalNetwork(timeout: 7) { payload in
                XCTAssertEqual(payload.localNetwork, outcome)
                expectation.fulfill()
            }
            wait(for: [expectation], timeout: 2)

            XCTAssertEqual(probe.observedTimeouts, [7])
            XCTAssertEqual(controller.currentPayload().localNetwork, outcome)
        }
    }

    func testNewRequestCancelsTheInFlightProbeAndIgnoresItsLateReply() {
        let first = PendingProbe()
        let second = PendingProbe()
        var probes = [first, second]
        let controller = CastLanPermissionController(
            entitlementReader: FakeEntitlementReader(enabled: true),
            probeFactory: { probes.removeFirst() }
        )

        let firstExpectation = expectation(description: "first request reply")
        firstExpectation.isInverted = true
        controller.requestLocalNetwork(timeout: 5) { _ in
            firstExpectation.fulfill()
        }
        let secondExpectation = expectation(description: "second request reply")
        controller.requestLocalNetwork(timeout: 5) { payload in
            XCTAssertEqual(payload.localNetwork, .granted)
            secondExpectation.fulfill()
        }

        XCTAssertEqual(first.cancellations, 1)
        first.resolve(.denied)
        second.resolve(.granted)
        wait(for: [secondExpectation], timeout: 2)
        wait(for: [firstExpectation], timeout: 1)

        XCTAssertEqual(controller.currentPayload().localNetwork, .granted,
                       "A canceled probe must not be able to overwrite the newest state")
    }

    // MARK: - Flutter-free channel handler

    func testHandlerRepliesWithStructuredPayloadsAndRejectsUnknownMethods() {
        let controller = CastLanPermissionController(
            entitlementReader: FakeEntitlementReader(enabled: true),
            probeFactory: { FakeProbe(outcome: .denied) }
        )

        var syncReply: [String: Any]?
        let handled = controller.handle(
            method: "capabilities",
            reply: { syncReply = $0 },
            unknownMethod: { XCTFail("capabilities is a known method") }
        )
        XCTAssertTrue(handled)
        XCTAssertEqual(syncReply?["multicastEntitlement"] as? Bool, true)
        XCTAssertEqual(syncReply?["localNetwork"] as? String, "undetermined")

        let asyncExpectation = expectation(description: "request reply")
        let asyncHandled = controller.handle(
            method: "requestLocalNetwork",
            reply: { payload in
                XCTAssertEqual(payload["localNetwork"] as? String, "denied")
                asyncExpectation.fulfill()
            },
            unknownMethod: { XCTFail("requestLocalNetwork is a known method") }
        )
        XCTAssertTrue(asyncHandled)
        wait(for: [asyncExpectation], timeout: 2)

        var unknownCalled = false
        let unknownHandled = controller.handle(
            method: "nope",
            reply: { _ in XCTFail("unknown methods must not reply with a payload") },
            unknownMethod: { unknownCalled = true }
        )
        XCTAssertFalse(unknownHandled)
        XCTAssertTrue(unknownCalled)
    }

    // MARK: - SecTask SPI smoke

    func testSecTaskEntitlementReaderReturnsAValueWithoutCrashing() {
        // The headless test runner is signed without the multicast
        // entitlement; the contract here is "returns a Bool, never crashes",
        // the production value is asserted on device in Task 19.
        let reader = CastSecTaskEntitlementReader()
        _ = reader.hasMulticastEntitlement()
    }
}
