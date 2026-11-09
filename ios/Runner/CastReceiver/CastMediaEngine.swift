//
//  CastMediaEngine.swift
//  Runner
//
//  The playback seam behind the virtual TV. The DLNA control layer talks to
//  this protocol only, so the AVPlayer backend can be swapped for a fake in
//  host-side verification without touching any UPnP code.
//

import Foundation

/// UPnP AVTransport transport states (wire values).
public enum CastTransportState: String, Equatable {
    case playing = "PLAYING"
    case paused = "PAUSED_PLAYBACK"
    case stopped = "STOPPED"
    case transitioning = "TRANSITIONING"
    case noMediaPresent = "NO_MEDIA_PRESENT"
}

/// Immutable playback snapshot, safe to read from any thread.
public struct CastMediaSnapshot: Equatable {
    public var mediaURL: URL?
    public var state: CastTransportState
    public var position: Double
    public var duration: Double
    public var volume: Int
    public var muted: Bool

    public init(mediaURL: URL? = nil,
                state: CastTransportState = .noMediaPresent,
                position: Double = 0,
                duration: Double = 0,
                volume: Int = 100,
                muted: Bool = false) {
        self.mediaURL = mediaURL
        self.state = state
        self.position = position
        self.duration = duration
        self.volume = volume
        self.muted = muted
    }
}

/// Drives the actual media playback for the virtual renderer.
/// All reads must be thread-safe; implementations marshal mutations to their
/// own serial execution context.
public protocol CastMediaEngine: AnyObject {
    /// Invoked (on an unspecified queue) after state/position/volume changes.
    var onStatusChange: (() -> Void)? { get set }

    var snapshot: CastMediaSnapshot { get }

    func load(url: URL, metadata: String?)
    func play()
    func pause()
    func stop()
    func seek(seconds: Double)
    func setVolume(_ value: Int)
    func setMuted(_ value: Bool)

    /// Releases the player, observers and any held media.
    func teardown()
}
