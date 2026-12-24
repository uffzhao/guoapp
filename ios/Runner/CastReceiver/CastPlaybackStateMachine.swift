//
//  CastPlaybackStateMachine.swift
//  Runner
//
//  Threading-free decision core for the virtual TV playback state.
//
//  The AVPlayer engine used to read/write `wantsToPlay` directly from KVO
//  closures that AVFoundation delivers on its own private queues, so a
//  readyToPlay callback could race the main-queue Play intent and wedge the
//  reported state in STOPPED while audio kept playing. All transport
//  decisions now live here, and the engine guarantees every method is called
//  on the main thread after hopping each KVO closure onto it.
//
//  The type deliberately depends on no AVFoundation symbols: the engine maps
//  AVPlayerItem.Status / AVPlayer.TimeControlStatus onto the edge enums below,
//  which makes every intent/observation ordering deterministic in host tests.
//

import Foundation

/// Edge mirror of `AVPlayerItem.Status` (only the cases the engine reacts to).
public enum CastItemStatus {
    case unknown
    case readyToPlay
    case failed
}

/// Edge mirror of `AVPlayer.TimeControlStatus`.
public enum CastTimeControlStatus {
    case paused
    case waitingToPlay
    case playing
}

public struct CastPlaybackStateMachine {
    /// Published transport snapshot (state/position/duration/volume/mute/URL).
    public private(set) var snapshot = CastMediaSnapshot()

    /// DLNA Play intent for the current item. Main-thread only.
    public private(set) var wantsToPlay = false

    public init() {}

    // MARK: explicit DLNA intents

    public mutating func load(url: URL) {
        wantsToPlay = false
        snapshot.mediaURL = url
        snapshot.state = .transitioning
        snapshot.position = 0
        snapshot.duration = 0
    }

    public mutating func intentPlay() {
        wantsToPlay = true
        if snapshot.mediaURL != nil {
            snapshot.state = .playing
        }
    }

    public mutating func intentPause() {
        wantsToPlay = false
        if snapshot.mediaURL != nil {
            snapshot.state = .paused
        }
    }

    public mutating func intentStop() {
        wantsToPlay = false
        snapshot.state = .stopped
        snapshot.position = 0
    }

    // MARK: AVPlayer observations

    /// Applies an item.status observation.
    ///
    /// - Returns: `true` when the engine must re-assert `AVPlayer.play()`
    ///   (a Play intent is live but the player has not started yet).
    @discardableResult
    public mutating func itemStatusChanged(_ status: CastItemStatus,
                                           isPlayerPlaying: Bool) -> Bool {
        guard snapshot.mediaURL != nil else { return false }
        switch status {
        case .readyToPlay:
            if wantsToPlay {
                snapshot.state = .playing
                return !isPlayerPlaying
            }
            // Loaded and ready without any Play intent: the UPnP-correct
            // resting state is STOPPED. Any other state (paused/stopped) is
            // preserved so late KVO noise cannot resurrect or wedge it.
            if snapshot.state == .transitioning {
                snapshot.state = .stopped
            }
            return false
        case .failed:
            // With a pending Play intent keep TRANSITIONING so a later
            // readyToPlay can (re)start instead of wedging in STOPPED.
            if wantsToPlay {
                snapshot.state = .transitioning
            } else {
                snapshot.state = .stopped
            }
            return false
        case .unknown:
            return false
        }
    }

    public mutating func timeControlChanged(_ status: CastTimeControlStatus) {
        guard snapshot.mediaURL != nil else {
            snapshot.state = .noMediaPresent
            return
        }
        switch status {
        case .playing:
            snapshot.state = .playing
        case .paused:
            // An explicit Stop keeps STOPPED; KVO must not resurrect it.
            if snapshot.state != .stopped {
                snapshot.state = .paused
            }
        case .waitingToPlay:
            // Only downgrade an actively playing session; waiting noise at
            // rest must not flip STOPPED/PAUSED into TRANSITIONING.
            if snapshot.state == .playing {
                snapshot.state = .transitioning
            }
        }
    }

    // MARK: snapshot fields

    public mutating func tickPosition(_ seconds: Double) {
        guard snapshot.state == .playing, seconds.isFinite, seconds >= 0 else {
            return
        }
        snapshot.position = seconds
    }

    public mutating func seek(position: Double) {
        snapshot.position = max(0, position)
    }

    public mutating func updateDuration(_ seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        snapshot.duration = seconds
    }

    public mutating func updateVolume(_ value: Int) {
        snapshot.volume = min(max(value, 0), 100)
    }

    public mutating func updateMuted(_ value: Bool) {
        snapshot.muted = value
    }

    public mutating func teardown() {
        wantsToPlay = false
        snapshot.mediaURL = nil
        snapshot.state = .noMediaPresent
        snapshot.position = 0
        snapshot.duration = 0
    }
}
