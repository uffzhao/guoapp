//
//  CastAVPlayerEngine.swift
//  Runner
//
//  AVFoundation backend for the virtual TV. Plays the cleartext MP4 served by
//  the Go loopback proxy (the URL delivered via SetAVTransportURI), honouring
//  HTTP Range requests through AVPlayer's standard resource loader.
//
//  Threading contract: every CastPlaybackStateMachine mutation and every
//  AVPlayer control call runs on the main thread. AVFoundation delivers KVO
//  callbacks on its private queues, so each observation closure only maps the
//  payload and hops onto main before touching engine state. The published
//  snapshot remains readable from any thread through an NSLock.
//

import Foundation
import AVFoundation

#if os(iOS)
import UIKit
#endif

public final class CastAVPlayerEngine: CastMediaEngine {
    public var onStatusChange: (() -> Void)?

    /// Exposed so the PlatformView can attach an AVPlayerLayer.
    public let player = AVPlayer()

    private let lock = NSLock()
    private var published = CastMediaSnapshot()

    /// Main-thread-only decision state (see CastPlaybackStateMachine).
    private var machine = CastPlaybackStateMachine()

    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var itemStatusObserver: NSKeyValueObservation?
    private var durationObserver: NSKeyValueObservation?
    private var tornDown = false

    public init() {
        player.actionAtItemEnd = .pause
        let interval = CMTime(value: 1, timescale: 2)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            self?.publish { $0.tickPosition(CMTimeGetSeconds(time)) }
        }
        // Only observe timeControlStatus: it fully reflects play/pause/waiting
        // and changes whenever rate transitions between 0 and 1. A separate
        // rate observer is redundant and, worse, can read a stale
        // timeControlStatus (e.g. .paused right after play()) and clobber the
        // PLAYING state set by intentPlay() — the exact "sound plays but UI
        // says stopped" defect.
        statusObserver = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            DispatchQueue.main.async { self?.handleTimeControl(status) }
        }
    }

    // MARK: snapshot

    public var snapshot: CastMediaSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return published
    }

    /// Runs a state-machine mutation on the main thread, publishes the
    /// resulting snapshot and notifies UI consumers.
    private func publish(_ mutate: (inout CastPlaybackStateMachine) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        mutate(&machine)
        let snapshot = machine.snapshot
        lock.lock()
        published = snapshot
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.onStatusChange?() }
    }

    private func handleTimeControl(_ status: AVPlayer.TimeControlStatus) {
        let mapped: CastTimeControlStatus
        switch status {
        case .playing:
            mapped = .playing
        case .paused:
            mapped = .paused
        case .waitingToPlayAtSpecifiedRate:
            mapped = .waitingToPlay
        @unknown default:
            return
        }
        publish { $0.timeControlChanged(mapped) }
    }

    // MARK: CastMediaEngine

    public func load(url: URL, metadata: String?) {
        let item = AVPlayerItem(url: url)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.itemStatusObserver?.invalidate()
            self.durationObserver?.invalidate()
            // KVO closures hop to main: the machine is never touched from
            // AVFoundation's private observation queues.
            self.itemStatusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                let status = item.status
                DispatchQueue.main.async { self?.handleItemStatus(status) }
            }
            self.durationObserver = item.observe(\.duration, options: [.initial, .new]) { [weak self] item, _ in
                let seconds = CMTimeGetSeconds(item.duration)
                DispatchQueue.main.async { self?.publish { $0.updateDuration(seconds) } }
            }
            self.player.replaceCurrentItem(with: item)
            #if os(iOS)
            self.configureAudioSession()
            #endif
            self.publish { $0.load(url: url) }
        }
    }

    private func handleItemStatus(_ status: AVPlayerItem.Status) {
        let mapped: CastItemStatus
        switch status {
        case .unknown:
            mapped = .unknown
        case .readyToPlay:
            mapped = .readyToPlay
        case .failed:
            mapped = .failed
        @unknown default:
            return
        }
        var reassertPlay = false
        publish { machine in
            reassertPlay = machine.itemStatusChanged(
                mapped,
                isPlayerPlaying: self.player.timeControlStatus == .playing
            )
        }
        if reassertPlay {
            player.play()
        }
    }

    public func play() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            #if os(iOS)
            self.configureAudioSession()
            #endif
            self.publish { $0.intentPlay() }
            self.player.play()
        }
    }

    public func pause() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.player.pause()
            self.publish { $0.intentPause() }
        }
    }

    public func stop() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.player.pause()
            self.player.seek(to: .zero)
            self.publish { $0.intentStop() }
        }
    }

    public func seek(seconds: Double) {
        let clamped = max(0, seconds)
        let time = CMTime(seconds: clamped, preferredTimescale: 1000)
        DispatchQueue.main.async { [weak self] in
            self?.player.seek(to: time, toleranceBefore: .positiveInfinity, toleranceAfter: .positiveInfinity)
            self?.publish { $0.seek(position: clamped) }
        }
    }

    public func setVolume(_ value: Int) {
        let clamped = min(max(value, 0), 100)
        DispatchQueue.main.async { [weak self] in
            self?.player.volume = Float(clamped) / 100.0
            self?.publish { $0.updateVolume(clamped) }
        }
    }

    public func setMuted(_ value: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.player.isMuted = value
            self?.publish { $0.updateMuted(value) }
        }
    }

    public func teardown() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.tornDown else { return }
            self.tornDown = true
            if let token = self.timeObserver { self.player.removeTimeObserver(token) }
            self.timeObserver = nil
            self.statusObserver?.invalidate()
            self.itemStatusObserver?.invalidate()
            self.durationObserver?.invalidate()
            self.player.pause()
            self.player.replaceCurrentItem(with: nil)
            self.publish { $0.teardown() }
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
