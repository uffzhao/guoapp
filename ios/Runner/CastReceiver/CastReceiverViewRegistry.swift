//
//  CastReceiverViewRegistry.swift
//  Runner
//
//  Flutter-independent late-binding registry for virtual TV surfaces.
//
//  The receiver runs headless while the user casts from the player page; the
//  PlatformView (and its AVPlayerLayer) is only created when the diagnostics
//  page is opened. A surface registered after playback started must therefore
//  receive the live AVPlayer and the current snapshot on its very first
//  callback. Keeping this logic outside CastReceiverBridge (which imports
//  Flutter) lets the late-binding and weak-retention guarantees run under
//  XCTest on macOS without a Flutter runtime.
//

import Foundation
import AVFoundation

/// A render surface that can be (re)bound to the receiver's player.
/// Conformed by the UIKit-backed TV screen in the app; fakes stand in for it
/// in host tests.
public protocol CastPlayerSurface: AnyObject {
    func castAttach(player: AVPlayer?)
    func castApply(running: Bool, snapshot: CastMediaSnapshot)
}

public final class CastReceiverViewRegistry<Surface: AnyObject & CastPlayerSurface> {

    /// Surfaces are held weakly: disposing a UiKitView must never leave an
    /// orphan view (or player retainer) behind.
    private let surfaces = NSHashTable<Surface>.weakObjects()

    private let playerProvider: () -> AVPlayer?
    private let statusProvider: () -> (Bool, CastMediaSnapshot)

    public init(playerProvider: @escaping () -> AVPlayer?,
                statusProvider: @escaping () -> (Bool, CastMediaSnapshot)) {
        self.playerProvider = playerProvider
        self.statusProvider = statusProvider
    }

    /// Number of currently retained surfaces (for tests/diagnostics).
    public var surfaceCount: Int {
        surfaces.allObjects.count
    }

    /// Late binding: immediately hand a newly mounted surface the live player
    /// and the latest transport snapshot so its first frame is accurate.
    public func add(_ surface: Surface) {
        surfaces.add(surface)
        surface.castAttach(player: playerProvider())
        let (running, snapshot) = statusProvider()
        surface.castApply(running: running, snapshot: snapshot)
    }

    /// Detach and forget a surface being disposed.
    public func remove(_ surface: Surface) {
        surface.castAttach(player: nil)
        surfaces.remove(surface)
    }

    /// Re-bind every surviving surface to the current player (used when a new
    /// engine starts and for the manual "rebind picture" recovery action).
    public func rebindAll() {
        let player = playerProvider()
        for surface in surfaces.allObjects {
            surface.castAttach(player: player)
        }
    }

    /// Detach all surviving surfaces (receiver stopped).
    public func detachAll() {
        for surface in surfaces.allObjects {
            surface.castAttach(player: nil)
        }
    }

    /// Push the latest snapshot to every surviving surface.
    public func flush() {
        let (running, snapshot) = statusProvider()
        for surface in surfaces.allObjects {
            surface.castApply(running: running, snapshot: snapshot)
        }
    }
}
