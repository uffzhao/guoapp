//
//  CastReceiverViewRegistryTests.swift
//  CastReceiverCoreTests
//
//  Late-binding regression for the headless-cast scenario: the receiver plays
//  without any UI, and the virtual TV PlatformView is only created when the
//  user re-enters the diagnostics page. The registry must hand a freshly
//  created surface the live AVPlayer and the current PLAYING snapshot on its
//  very first callback, and must not retain disposed surfaces.
//

import XCTest
import AVFoundation
@testable import CastReceiverCore

private final class FakeSurface: CastPlayerSurface {
    private(set) var attachedPlayers: [AVPlayer?] = []
    private(set) var appliedStatuses: [(running: Bool, state: CastTransportState)] = []
    var healthReady: Bool = true
    var healthWidth: Double = 100
    var healthHeight: Double = 60

    var currentPlayer: AVPlayer? { attachedPlayers.last ?? nil }

    func castAttach(player: AVPlayer?) {
        attachedPlayers.append(player)
    }

    func castApply(running: Bool, snapshot: CastMediaSnapshot) {
        appliedStatuses.append((running, snapshot.state))
    }

    func castLayerHealth() -> (ready: Bool, width: Double, height: Double) {
        (healthReady, healthWidth, healthHeight)
    }
}

final class CastReceiverViewRegistryTests: XCTestCase {

    private func makeRegistry(
        player: AVPlayer? = AVPlayer(),
        running: Bool = true,
        state: CastTransportState = .playing
    ) -> (CastReceiverViewRegistry<FakeSurface>, AVPlayer) {
        let player = player ?? AVPlayer()
        let snapshot = CastMediaSnapshot(
            mediaURL: URL(string: "http://127.0.0.1:18080/episode.mp4"),
            state: state,
            position: 12,
            duration: 120,
            volume: 41,
            muted: false
        )
        let registry = CastReceiverViewRegistry<FakeSurface>(
            playerProvider: { player },
            statusProvider: { (running, snapshot) }
        )
        return (registry, player)
    }

    func testLateBoundSurfaceReceivesLivePlayerAndPlayingSnapshotImmediately() {
        let (registry, player) = makeRegistry()
        let surface = FakeSurface()

        XCTAssertEqual(registry.surfaceCount, 0)
        registry.add(surface)

        XCTAssertEqual(registry.surfaceCount, 1)
        XCTAssertEqual(surface.attachedPlayers.count, 1)
        XCTAssertTrue(surface.attachedPlayers[0] === player)
        XCTAssertEqual(surface.appliedStatuses.count, 1)
        XCTAssertEqual(surface.appliedStatuses[0].running, true)
        XCTAssertEqual(surface.appliedStatuses[0].state, .playing,
                       "A view mounted after playback started must show PLAYING on its first frame")
    }

    func testRemoveDetachesPlayerAndStopsReceivingUpdates() {
        let (registry, _) = makeRegistry()
        let surface = FakeSurface()
        registry.add(surface)

        registry.remove(surface)

        XCTAssertEqual(registry.surfaceCount, 0)
        XCTAssertEqual(surface.attachedPlayers.last ?? nil, nil)
        registry.flush()
        registry.rebindAll()
        XCTAssertEqual(surface.appliedStatuses.count, 1, "removed surfaces must be forgotten")
    }

    func testDisposedSurfacesLeaveNoResidueInWeakTable() {
        let (registry, _) = makeRegistry()
        autoreleasepool {
            let transient = FakeSurface()
            registry.add(transient)
            XCTAssertEqual(registry.surfaceCount, 1)
        }
        XCTAssertEqual(registry.surfaceCount, 0,
                       "The registry must weakly hold surfaces so disposed PlatformViews are reclaimed")
        registry.flush()
        registry.rebindAll()
    }

    func testRebindAllPushesCurrentPlayerToEverySurvivingSurface() {
        let firstPlayer = AVPlayer()
        let secondPlayer = AVPlayer()
        var currentPlayer: AVPlayer? = firstPlayer
        let registry: CastReceiverViewRegistry<FakeSurface> = CastReceiverViewRegistry(
            playerProvider: { currentPlayer },
            statusProvider: { (true, CastMediaSnapshot(state: .playing)) }
        )
        let surfaceA = FakeSurface()
        let surfaceB = FakeSurface()
        registry.add(surfaceA)
        registry.add(surfaceB)

        currentPlayer = secondPlayer
        registry.rebindAll()

        for surface in [surfaceA, surfaceB] {
            XCTAssertTrue(surface.attachedPlayers.last ?? nil === secondPlayer)
        }
        XCTAssertTrue(surfaceA.attachedPlayers.first ?? nil === firstPlayer)
    }

    func testFlushBroadcastsLatestStatusToAllSurfaces() {
        let (registry, _) = makeRegistry(state: .paused)
        let surfaceA = FakeSurface()
        let surfaceB = FakeSurface()
        registry.add(surfaceA)
        registry.add(surfaceB)

        registry.flush()

        for surface in [surfaceA, surfaceB] {
            XCTAssertEqual(surface.appliedStatuses.last?.state, .paused)
            XCTAssertEqual(surface.appliedStatuses.last?.running, true)
        }
    }

    func testDetachAllNilsEverySurfacePlayer() {
        let (registry, _) = makeRegistry()
        let surfaceA = FakeSurface()
        let surfaceB = FakeSurface()
        registry.add(surfaceA)
        registry.add(surfaceB)

        registry.detachAll()

        XCTAssertEqual(surfaceA.attachedPlayers.last ?? nil, nil)
        XCTAssertEqual(surfaceB.attachedPlayers.last ?? nil, nil)
        XCTAssertEqual(registry.surfaceCount, 2, "detach only unbinds players; surfaces stay registered")
    }
}
