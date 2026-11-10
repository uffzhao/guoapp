//
//  CastPlaybackStateMachineTests.swift
//  CastReceiverCoreTests
//
//  Deterministic, queue-free reproductions of the KVO/intent orderings that
//  previously wedged the AVPlayer engine in STOPPED while audio kept playing.
//  The state machine has no threading of its own: every scenario is a plain
//  ordered sequence of method calls, which is exactly how the production
//  engine drives it after all KVO closures hop onto the main queue.
//

import XCTest
@testable import CastReceiverCore

final class CastPlaybackStateMachineTests: XCTestCase {

    private let url = URL(string: "http://127.0.0.1:18080/episode.mp4")!

    private func loadedMachine() -> CastPlaybackStateMachine {
        var machine = CastPlaybackStateMachine()
        machine.load(url: url)
        return machine
    }

    // MARK: baseline

    func testStartsWithoutMedia() {
        let machine = CastPlaybackStateMachine()
        XCTAssertEqual(machine.snapshot.state, .noMediaPresent)
        XCTAssertFalse(machine.wantsToPlay)
        XCTAssertNil(machine.snapshot.mediaURL)
    }

    func testLoadTransitionsAndResetsPlayback() {
        var machine = loadedMachine()
        XCTAssertEqual(machine.snapshot.state, .transitioning)
        XCTAssertFalse(machine.wantsToPlay)
        XCTAssertEqual(machine.snapshot.mediaURL, url)
        XCTAssertEqual(machine.snapshot.position, 0)
        XCTAssertEqual(machine.snapshot.duration, 0)
    }

    // MARK: TR-16.1 — the reported wedge orderings

    func testReadyBeforePlayDoesNotWedgeAndPlayIntentRecovers() {
        var machine = loadedMachine()

        // Item becomes ready before the Play SOAP call arrives. With no play
        // intent the UPnP-correct state is STOPPED, but it must be a stable
        // resting state that the later play intent leaves immediately.
        let reassert = machine.itemStatusChanged(.readyToPlay, isPlayerPlaying: false)
        XCTAssertFalse(reassert)
        XCTAssertEqual(machine.snapshot.state, .stopped)
        XCTAssertFalse(machine.wantsToPlay)

        machine.intentPlay()
        XCTAssertTrue(machine.wantsToPlay)
        XCTAssertEqual(machine.snapshot.state, .playing)
    }

    func testPlayBeforeReadyReassertsPlaybackOnceReady() {
        var machine = loadedMachine()
        machine.intentPlay()
        XCTAssertEqual(machine.snapshot.state, .playing)

        // AVPlayer is still buffering after play() was issued.
        machine.timeControlChanged(.waitingToPlay)
        XCTAssertEqual(machine.snapshot.state, .transitioning)

        // Ready arrives while the player has not actually started: the machine
        // must ask the engine to call play() again and report PLAYING.
        let reassertWhileWaiting = machine.itemStatusChanged(.readyToPlay, isPlayerPlaying: false)
        XCTAssertTrue(reassertWhileWaiting)
        XCTAssertEqual(machine.snapshot.state, .playing)

        // A duplicate ready callback while already playing must not re-assert.
        let reassertWhilePlaying = machine.itemStatusChanged(.readyToPlay, isPlayerPlaying: true)
        XCTAssertFalse(reassertWhilePlaying)
        XCTAssertEqual(machine.snapshot.state, .playing)
    }

    func testFailedFlickerWithPlayIntentKeepsTransitioningThenRecovers() {
        var machine = loadedMachine()
        machine.intentPlay()

        machine.itemStatusChanged(.failed, isPlayerPlaying: false)
        XCTAssertEqual(machine.snapshot.state, .transitioning,
                       "A transient failure with a live Play intent must not wedge STOPPED")
        XCTAssertTrue(machine.wantsToPlay)

        let reassert = machine.itemStatusChanged(.readyToPlay, isPlayerPlaying: false)
        XCTAssertTrue(reassert)
        XCTAssertEqual(machine.snapshot.state, .playing)
    }

    func testFailureWithoutPlayIntentIsStoppedAndLateReadyStaysStopped() {
        var machine = loadedMachine()
        machine.itemStatusChanged(.failed, isPlayerPlaying: false)
        XCTAssertEqual(machine.snapshot.state, .stopped)

        // No Play ever arrived: a later ready notification must not resurrect
        // playback or flip back to TRANSITIONING.
        machine.itemStatusChanged(.readyToPlay, isPlayerPlaying: false)
        XCTAssertEqual(machine.snapshot.state, .stopped)
        XCTAssertFalse(machine.wantsToPlay)
    }

    func testPauseIntentIsNotResurrectedByLateReadyCallback() {
        var machine = loadedMachine()
        machine.itemStatusChanged(.readyToPlay, isPlayerPlaying: false)
        machine.intentPlay()
        machine.intentPause()
        XCTAssertEqual(machine.snapshot.state, .paused)
        XCTAssertFalse(machine.wantsToPlay)

        // A delayed ready KVO on the background queue must not flip a paused
        // session into STOPPED or PLAYING.
        let reassert = machine.itemStatusChanged(.readyToPlay, isPlayerPlaying: true)
        XCTAssertFalse(reassert)
        XCTAssertEqual(machine.snapshot.state, .paused)
    }

    func testExplicitStopIsStickyAgainstObservationNoise() {
        var machine = loadedMachine()
        machine.intentPlay()
        machine.intentStop()
        XCTAssertEqual(machine.snapshot.state, .stopped)
        XCTAssertEqual(machine.snapshot.position, 0)

        machine.timeControlChanged(.paused)
        XCTAssertEqual(machine.snapshot.state, .stopped,
                       "timeControl KVO must not resurrect an explicit Stop")
        let reassert = machine.itemStatusChanged(.readyToPlay, isPlayerPlaying: false)
        XCTAssertFalse(reassert)
        XCTAssertEqual(machine.snapshot.state, .stopped)
    }

    // MARK: timeControl mapping

    func testTimeControlPlayingAlwaysReportsPlayingWithMedia() {
        var machine = loadedMachine()
        machine.itemStatusChanged(.failed, isPlayerPlaying: false)
        XCTAssertEqual(machine.snapshot.state, .stopped)

        machine.timeControlChanged(.playing)
        XCTAssertEqual(machine.snapshot.state, .playing)
    }

    func testWaitingOnlyDowngradesPlaying() {
        var machine = loadedMachine()
        XCTAssertEqual(machine.snapshot.state, .transitioning)
        machine.timeControlChanged(.waitingToPlay)
        XCTAssertEqual(machine.snapshot.state, .transitioning)

        machine.itemStatusChanged(.readyToPlay, isPlayerPlaying: false)
        XCTAssertEqual(machine.snapshot.state, .stopped)
        machine.timeControlChanged(.waitingToPlay)
        XCTAssertEqual(machine.snapshot.state, .stopped,
                       "waiting must not touch states other than PLAYING")
    }

    func testObservationsWithoutMediaStayNoMedia() {
        var machine = CastPlaybackStateMachine()
        machine.timeControlChanged(.paused)
        XCTAssertEqual(machine.snapshot.state, .noMediaPresent)
        let reassert = machine.itemStatusChanged(.readyToPlay, isPlayerPlaying: false)
        XCTAssertFalse(reassert)
        XCTAssertEqual(machine.snapshot.state, .noMediaPresent)
    }

    // MARK: position / duration / volume

    func testPositionTicksOnlyWhilePlaying() {
        var machine = loadedMachine()
        machine.intentPlay()
        machine.tickPosition(12.5)
        XCTAssertEqual(machine.snapshot.position, 12.5, accuracy: 0.001)

        machine.intentPause()
        machine.tickPosition(20)
        XCTAssertEqual(machine.snapshot.position, 12.5, accuracy: 0.001,
                       "ticks while paused must be ignored")

        machine.tickPosition(.nan)
        XCTAssertEqual(machine.snapshot.position, 12.5, accuracy: 0.001)
    }

    func testSeekClampsNegativeValues() {
        var machine = loadedMachine()
        machine.seek(position: 42)
        XCTAssertEqual(machine.snapshot.position, 42, accuracy: 0.001)
        machine.seek(position: -8)
        XCTAssertEqual(machine.snapshot.position, 0, accuracy: 0.001)
    }

    func testDurationOnlyAcceptsFinitePositiveValues() {
        var machine = loadedMachine()
        machine.updateDuration(135.6)
        XCTAssertEqual(machine.snapshot.duration, 135.6, accuracy: 0.001)
        machine.updateDuration(0)
        XCTAssertEqual(machine.snapshot.duration, 135.6, accuracy: 0.001)
        machine.updateDuration(.nan)
        XCTAssertEqual(machine.snapshot.duration, 135.6, accuracy: 0.001)
    }

    func testVolumeIsClampedAndMuteTracked() {
        var machine = loadedMachine()
        machine.updateVolume(140)
        XCTAssertEqual(machine.snapshot.volume, 100)
        machine.updateVolume(-12)
        XCTAssertEqual(machine.snapshot.volume, 0)
        machine.updateVolume(41)
        XCTAssertEqual(machine.snapshot.volume, 41)
        XCTAssertFalse(machine.snapshot.muted)
        machine.updateMuted(true)
        XCTAssertTrue(machine.snapshot.muted)
    }

    // MARK: lifecycle

    func testReloadResetsIntentAndPositionForNextEpisode() {
        var machine = loadedMachine()
        machine.intentPlay()
        machine.tickPosition(60)

        let nextURL = URL(string: "http://127.0.0.1:18080/episode-2.mp4")!
        machine.load(url: nextURL)
        XCTAssertFalse(machine.wantsToPlay)
        XCTAssertEqual(machine.snapshot.state, .transitioning)
        XCTAssertEqual(machine.snapshot.position, 0)
        XCTAssertEqual(machine.snapshot.duration, 0)
        XCTAssertEqual(machine.snapshot.mediaURL, nextURL)
    }

    func testTeardownClearsMediaAndIntent() {
        var machine = loadedMachine()
        machine.intentPlay()
        machine.teardown()
        XCTAssertEqual(machine.snapshot.state, .noMediaPresent)
        XCTAssertNil(machine.snapshot.mediaURL)
        XCTAssertFalse(machine.wantsToPlay)
        XCTAssertEqual(machine.snapshot.position, 0)
    }
}
