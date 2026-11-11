//
//  CastVirtualReceiverTransportTests.swift
//  CastReceiverCoreTests
//
//  Host verification for the in-page transport controls (Task 27): the debug
//  page drives pause / resume / stop / seek / volume through the receiver's
//  serial queue without going through SOAP. Idle receivers reject every
//  command (.notRunning) and invalid arguments never reach the engine.
//

import XCTest
@testable import CastReceiverCore

final class CastVirtualReceiverTransportTests: XCTestCase {

    private var receiver: CastVirtualReceiver!

    override func setUp() {
        super.setUp()
        receiver = .shared
        let stopped = expectation(description: "receiver stopped before test")
        receiver.stop { stopped.fulfill() }
        wait(for: [stopped], timeout: 5)
    }

    override func tearDown() {
        let stopped = expectation(description: "receiver stopped after test")
        receiver.stop { stopped.fulfill() }
        wait(for: [stopped], timeout: 5)
        receiver = nil
        super.tearDown()
    }

    // MARK: helpers

    private func startReceiver(with engine: CastMediaEngine) {
        let started = expectation(description: "receiver started")
        receiver.start(engine: engine) { result in
            if case .failure(let error) = result {
                XCTFail("receiver start failed: \(error)")
            }
            started.fulfill()
        }
        wait(for: [started], timeout: 5)
        XCTAssertTrue(receiver.isRunning)
    }

    @discardableResult
    private func run(_ block: (@escaping (Result<Void, Error>) -> Void) -> Void) -> Result<Void, Error> {
        let completed = expectation(description: "transport completion")
        var outcome: Result<Void, Error>!
        block { result in
            outcome = result
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
        return outcome
    }

    // MARK: TR-27.2a — idle receiver rejects every transport command

    func testTransportBeforeStartFailsAndEngineIsUntouched() {
        let engine = FakeMediaEngine()

        XCTAssertEqual(run { receiver.pausePlayback(completion: $0) }.lifecycleError, .notRunning)
        XCTAssertEqual(run { receiver.resumePlayback(completion: $0) }.lifecycleError, .notRunning)
        XCTAssertEqual(run { receiver.stopPlayback(completion: $0) }.lifecycleError, .notRunning)
        XCTAssertEqual(run { receiver.seekPlayback(seconds: 12, completion: $0) }.lifecycleError,
                       .notRunning)
        XCTAssertEqual(run { receiver.setPlaybackVolume(40, completion: $0) }.lifecycleError,
                       .notRunning)

        XCTAssertTrue(engine.trace.events.isEmpty)
    }

    // MARK: TR-27.2b — running receiver forwards play-state commands

    func testPauseResumeStopForwardToEngine() {
        let engine = FakeMediaEngine()
        startReceiver(with: engine)

        XCTAssertNil(run { receiver.pausePlayback(completion: $0) }.lifecycleError)
        XCTAssertNil(run { receiver.resumePlayback(completion: $0) }.lifecycleError)
        XCTAssertNil(run { receiver.stopPlayback(completion: $0) }.lifecycleError)

        XCTAssertEqual(engine.trace.events, ["pause", "resume", "stop"])
    }

    // MARK: TR-27.2c — seek validation

    func testValidSeekForwardsSeconds() {
        let engine = FakeMediaEngine()
        startReceiver(with: engine)

        let outcome = run { receiver.seekPlayback(seconds: 78.5, completion: $0) }

        XCTAssertNil(outcome.lifecycleError)
        XCTAssertEqual(engine.trace.seekCalls, [78.5])
    }

    func testNegativeSeekRejectedWithoutEngineTouch() {
        let engine = FakeMediaEngine()
        startReceiver(with: engine)

        let outcome = run { receiver.seekPlayback(seconds: -0.1, completion: $0) }

        XCTAssertEqual(outcome.lifecycleError, .invalidArgument)
        XCTAssertTrue(engine.trace.seekCalls.isEmpty)
        XCTAssertTrue(engine.trace.events.isEmpty)
    }

    // MARK: TR-27.2d — volume validation

    func testInRangeVolumeForwardsValue() {
        let engine = FakeMediaEngine()
        startReceiver(with: engine)

        XCTAssertNil(run { receiver.setPlaybackVolume(0, completion: $0) }.lifecycleError)
        XCTAssertNil(run { receiver.setPlaybackVolume(100, completion: $0) }.lifecycleError)

        XCTAssertEqual(engine.trace.volumeCalls, [0, 100])
    }

    func testOutOfRangeVolumeRejectedWithoutEngineTouch() {
        let engine = FakeMediaEngine()
        startReceiver(with: engine)

        XCTAssertEqual(run { receiver.setPlaybackVolume(-1, completion: $0) }.lifecycleError,
                       .invalidArgument)
        XCTAssertEqual(run { receiver.setPlaybackVolume(101, completion: $0) }.lifecycleError,
                       .invalidArgument)

        XCTAssertTrue(engine.trace.volumeCalls.isEmpty)
        XCTAssertTrue(engine.trace.events.isEmpty)
    }
}

private extension Result where Failure == Error {
    var lifecycleError: CastVirtualReceiver.Lifecycle? {
        guard case .failure(let error) = self else { return nil }
        return error as? CastVirtualReceiver.Lifecycle
    }
}

/// Thread-safe engine seam recording transport calls from the receiver's
/// serial queue; the test thread reads the trace after expectations fulfill.
private final class FakeMediaEngine: CastMediaEngine {
    var onStatusChange: (() -> Void)?

    struct Trace {
        var events: [String] = []
        var seekCalls: [Double] = []
        var volumeCalls: [Int] = []
    }

    private let lock = NSLock()
    private var published = CastMediaSnapshot()
    private var traceStorage = Trace()

    var snapshot: CastMediaSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return published
    }

    var trace: Trace {
        lock.lock()
        defer { lock.unlock() }
        return traceStorage
    }

    func load(url: URL, metadata: String?) {
        lock.lock()
        traceStorage.events.append("load")
        published.mediaURL = url
        lock.unlock()
    }

    func play() {
        lock.lock()
        traceStorage.events.append("resume")
        published.state = .playing
        lock.unlock()
    }

    func pause() {
        lock.lock()
        traceStorage.events.append("pause")
        published.state = .paused
        lock.unlock()
    }

    func stop() {
        lock.lock()
        traceStorage.events.append("stop")
        published.state = .stopped
        lock.unlock()
    }

    func seek(seconds: Double) {
        lock.lock()
        traceStorage.events.append("seek")
        traceStorage.seekCalls.append(seconds)
        published.position = max(0, seconds)
        lock.unlock()
    }

    func setVolume(_ value: Int) {
        lock.lock()
        traceStorage.events.append("volume")
        traceStorage.volumeCalls.append(value)
        published.volume = value
        lock.unlock()
    }

    func setMuted(_ value: Bool) {
        lock.lock()
        published.muted = value
        lock.unlock()
    }

    func teardown() {
        lock.lock()
        published = CastMediaSnapshot()
        traceStorage = Trace()
        lock.unlock()
    }
}
