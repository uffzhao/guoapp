//
//  CastVirtualReceiverDirectPlayTests.swift
//  CastReceiverCoreTests
//
//  Host verification for the standalone playUrl channel (FR-19): the virtual
//  TV loads and plays an arbitrary http(s) URL without a live SOAP cast
//  session, so the debug page can verify picture independently after the
//  sender page has torn its cast session down.
//

import XCTest
@testable import CastReceiverCore

final class CastVirtualReceiverDirectPlayTests: XCTestCase {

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
    private func play(_ rawURL: String, metadata: String? = nil) -> Result<Void, Error> {
        let completed = expectation(description: "play completion")
        var outcome: Result<Void, Error>!
        receiver.play(url: rawURL, metadata: metadata) { result in
            outcome = result
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
        return outcome
    }

    // MARK: TR-21.1 — idle receiver rejects without touching any engine

    func testPlayBeforeStartFailsAndEngineIsUntouched() {
        let engine = FakeMediaEngine()

        let outcome = play("https://example.com/episode.mp4")

        XCTAssertEqual(outcome.lifecycleError, .notRunning)
        XCTAssertTrue(engine.trace.events.isEmpty)
        XCTAssertEqual(engine.trace.loadCount, 0)
        XCTAssertEqual(engine.trace.playCount, 0)
    }

    // MARK: TR-21.2 — invalid URLs never reach the engine

    func testInvalidURLsFailWithoutEngineInteraction() {
        let engine = FakeMediaEngine()
        startReceiver(with: engine)

        let invalidInputs = [
            "",
            "ftp://host/episode.mp4",
            "file:///local/episode.mp4",
            "no-scheme-token",
        ]
        for raw in invalidInputs {
            let outcome = play(raw)
            XCTAssertEqual(outcome.lifecycleError, .invalidURL,
                           "expected invalidURL for input: \(raw)")
        }

        XCTAssertTrue(engine.trace.events.isEmpty)
        XCTAssertEqual(engine.trace.loadCount, 0)
        XCTAssertEqual(engine.trace.playCount, 0)
    }

    // MARK: TR-21.3 — valid URL loads then plays, metadata passes through

    func testValidHTTPSURLLoadsAndPlaysInOrder() {
        let engine = FakeMediaEngine()
        startReceiver(with: engine)
        let url = "https://example.com/episode.mp4"

        let outcome = play(url)

        XCTAssertNil(outcome.lifecycleError)
        XCTAssertEqual(engine.trace.events, ["load", "play"])
        XCTAssertEqual(engine.trace.loadCount, 1)
        XCTAssertEqual(engine.trace.playCount, 1)
        XCTAssertEqual(engine.snapshot.mediaURL, URL(string: url))
        XCTAssertNil(engine.trace.lastMetadata)
    }

    func testPlayPassesMetadataThrough() {
        let engine = FakeMediaEngine()
        startReceiver(with: engine)
        let url = "http://127.0.0.1:18080/episode.mp4"
        let metadata = "<DIDL-Lite><item/></DIDL-Lite>"

        let outcome = play(url, metadata: metadata)

        XCTAssertNil(outcome.lifecycleError)
        XCTAssertEqual(engine.trace.events, ["load", "play"])
        XCTAssertEqual(engine.trace.lastMetadata, metadata)
        XCTAssertEqual(engine.snapshot.mediaURL, URL(string: url))
    }
}

private extension Result where Failure == Error {
    var lifecycleError: CastVirtualReceiver.Lifecycle? {
        guard case .failure(let error) = self else { return nil }
        return error as? CastVirtualReceiver.Lifecycle
    }
}

/// Thread-safe engine seam: the receiver drives it from its serial queue
/// while the test thread reads the recorded trace after expectations fulfill.
private final class FakeMediaEngine: CastMediaEngine {
    var onStatusChange: (() -> Void)?

    struct Trace {
        var events: [String] = []
        var loadCount = 0
        var playCount = 0
        var lastMetadata: String?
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
        traceStorage.loadCount += 1
        traceStorage.lastMetadata = metadata
        published.mediaURL = url
        published.state = .transitioning
        lock.unlock()
    }

    func play() {
        lock.lock()
        traceStorage.events.append("play")
        traceStorage.playCount += 1
        published.state = .playing
        lock.unlock()
    }

    func pause() {
        lock.lock()
        published.state = .paused
        lock.unlock()
    }

    func stop() {
        lock.lock()
        published.state = .stopped
        published.position = 0
        lock.unlock()
    }

    func seek(seconds: Double) {
        lock.lock()
        published.position = max(0, seconds)
        lock.unlock()
    }

    func setVolume(_ value: Int) {
        lock.lock()
        published.volume = min(max(value, 0), 100)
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
