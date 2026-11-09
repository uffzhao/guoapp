//
//  CastAVPlayerEngine.swift
//  Runner
//
//  AVFoundation backend for the virtual TV. Plays the cleartext MP4 served by
//  the Go loopback proxy (the URL delivered via SetAVTransportURI), honouring
//  HTTP Range requests through AVPlayer's standard resource loader.
//

import Foundation
import AVFoundation

#if os(iOS)
import UIKit
#endif

public final class CastAVPlayerEngine: CastMediaEngine {
    public var onStatusChange: (() -> Void)?

    /// Exposed so the Task 4 PlatformView can attach an AVPlayerLayer.
    public let player = AVPlayer()

    private let lock = NSLock()
    private var current = CastMediaSnapshot()
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var itemStatusObserver: NSKeyValueObservation?
    private var durationObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var tornDown = false
    /// DLNA Play intent for the current item. AVPlayer may surface a
    /// transient `.failed` before `.readyToPlay`; once playable again we
    /// must re-assert play instead of wedging in STOPPED.
    private var wantsToPlay = false

    public init() {
        player.actionAtItemEnd = .pause
        let interval = CMTime(value: 1, timescale: 2)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            let seconds = CMTimeGetSeconds(time)
            self.update { snapshot in
                if snapshot.state == .playing, seconds.isFinite, seconds >= 0 {
                    snapshot.position = seconds
                }
            }
        }
        statusObserver = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            self?.sync(to: player.timeControlStatus)
        }
        rateObserver = player.observe(\.rate, options: [.new]) { [weak self] player, _ in
            self?.sync(to: player.timeControlStatus, rate: player.rate)
        }
    }

    // MARK: snapshot

    public var snapshot: CastMediaSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    private func update(_ mutate: (inout CastMediaSnapshot) -> Void) {
        lock.lock()
        mutate(&current)
        let snapshot = current
        lock.unlock()
        if snapshot.state == .playing || snapshot.state == .paused {
            // Position changes are frequent; coalesce onto main for UI consumers.
        }
        DispatchQueue.main.async { [weak self] in self?.onStatusChange?() }
    }

    private func sync(to status: AVPlayer.TimeControlStatus, rate: Float? = nil) {
        update { snapshot in
            guard snapshot.mediaURL != nil else {
                snapshot.state = .noMediaPresent
                return
            }
            switch status {
            case .playing:
                snapshot.state = .playing
            case .paused:
                // Distinguish an explicit Stop from a Pause using rate + position:
                // Stop keeps the declared STOPPED state set in stop(); KVO must
                // not resurrect it to PAUSED_PLAYBACK.
                if snapshot.state != .stopped {
                    snapshot.state = .paused
                }
            case .waitingToPlayAtSpecifiedRate:
                if snapshot.state == .playing { snapshot.state = .transitioning }
            @unknown default:
                break
            }
            _ = rate
        }
    }

    // MARK: CastMediaEngine

    public func load(url: URL, metadata: String?) {
        let item = AVPlayerItem(url: url)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.itemStatusObserver?.invalidate()
            self.durationObserver?.invalidate()
            self.itemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                self?.handleItemStatus(item.status)
            }
            self.durationObserver = item.observe(\.duration, options: [.initial, .new]) { [weak self] item, _ in
                let seconds = CMTimeGetSeconds(item.duration)
                self?.update { snapshot in
                    if seconds.isFinite, seconds > 0 { snapshot.duration = seconds }
                }
            }
            self.player.replaceCurrentItem(with: item)
            #if os(iOS)
            self.configureAudioSession()
            #endif
            self.update { snapshot in
                snapshot.mediaURL = url
                snapshot.state = .transitioning
                snapshot.position = 0
                snapshot.duration = 0
            }
            self.wantsToPlay = false
        }
    }

    private func handleItemStatus(_ status: AVPlayerItem.Status) {
        switch status {
        case .readyToPlay:
            // Re-assert an in-flight Play if the item flickered failed→ready
            // or Play arrived before the item was ready.
            if wantsToPlay && player.timeControlStatus != .playing {
                player.play()
            }
            update { snapshot in
                if self.wantsToPlay {
                    snapshot.state = .playing
                } else if snapshot.state == .transitioning {
                    snapshot.state = .stopped
                }
            }
        case .failed:
            update { snapshot in
                // With a pending Play intent keep TRANSITIONING so a later
                // readyToPlay can (re)start instead of wedging in STOPPED.
                snapshot.state = self.wantsToPlay ? .transitioning : .stopped
            }
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    public func play() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            #if os(iOS)
            self.configureAudioSession()
            #endif
            self.wantsToPlay = true
            self.player.play()
            self.update { snapshot in
                if snapshot.mediaURL != nil { snapshot.state = .playing }
            }
        }
    }

    public func pause() {
        DispatchQueue.main.async { [weak self] in
            self?.player.pause()
            self?.wantsToPlay = false
            self?.update { snapshot in
                if snapshot.mediaURL != nil { snapshot.state = .paused }
            }
        }
    }

    public func stop() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.wantsToPlay = false
            self.player.pause()
            self.player.seek(to: .zero)
            self.update { snapshot in
                snapshot.state = .stopped
                snapshot.position = 0
            }
        }
    }

    public func seek(seconds: Double) {
        let clamped = max(0, seconds)
        let time = CMTime(seconds: clamped, preferredTimescale: 1000)
        DispatchQueue.main.async { [weak self] in
            self?.player.seek(to: time, toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity)
            self?.update { snapshot in
                snapshot.position = clamped
                if snapshot.state == .stopped { /* stay stopped until Play */ }
            }
        }
    }

    public func setVolume(_ value: Int) {
        let clamped = min(max(value, 0), 100)
        DispatchQueue.main.async { [weak self] in
            self?.player.volume = Float(clamped) / 100.0
            self?.update { snapshot in snapshot.volume = clamped }
        }
    }

    public func setMuted(_ value: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.player.isMuted = value
            self?.update { snapshot in snapshot.muted = value }
        }
    }

    public func teardown() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.tornDown else { return }
            self.tornDown = true
            self.wantsToPlay = false
            if let token = self.timeObserver { self.player.removeTimeObserver(token) }
            self.timeObserver = nil
            self.statusObserver?.invalidate()
            self.itemStatusObserver?.invalidate()
            self.durationObserver?.invalidate()
            self.rateObserver?.invalidate()
            self.player.pause()
            self.player.replaceCurrentItem(with: nil)
            self.update { snapshot in
                snapshot.mediaURL = nil
                snapshot.state = .noMediaPresent
                snapshot.position = 0
                snapshot.duration = 0
            }
        }
    }

    #if os(iOS)
    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }
    #endif
}
