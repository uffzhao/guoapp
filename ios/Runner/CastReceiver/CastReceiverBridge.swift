//
//  CastReceiverBridge.swift
//  Runner
//
//  Flutter glue for the on-device virtual TV:
//  - registers the `duanju/cast-virtual-tv` platform view factory;
//  - exposes the `duanju/cast-receiver` MethodChannel (start/stop/isRunning);
//  - streams receiver status over `duanju/cast-receiver/events`.
//
//  The bridge is retained for the app lifetime by the registered factory and
//  channel handler blocks. Platform views register weakly, so disposing a
//  UiKitView (or stopping the receiver) never leaves orphan players.
//

import Flutter
import AVFoundation

final class CastReceiverBridge: NSObject {
    static let methodChannelName = "duanju/cast-receiver"
    static let eventChannelName = "duanju/cast-receiver/events"
    static let viewTypeId = "duanju/cast-virtual-tv"

    private let receiver: CastVirtualReceiver
    private let registry: CastReceiverViewRegistry<CastTVPlatformView>
    private var eventSink: FlutterEventSink?

    static func register(with registrar: FlutterPluginRegistrar,
                         receiver: CastVirtualReceiver = .shared) {
        let bridge = CastReceiverBridge(receiver: receiver)

        registrar.register(CastTVViewFactory(bridge: bridge), withId: viewTypeId)

        let methodChannel = FlutterMethodChannel(name: methodChannelName,
                                                 binaryMessenger: registrar.messenger())
        methodChannel.setMethodCallHandler { call, result in
            bridge.handle(call, result: result)
        }

        let eventChannel = FlutterEventChannel(name: eventChannelName,
                                               binaryMessenger: registrar.messenger())
        eventChannel.setStreamHandler(bridge)

        // Status changes already arrive on the main queue from the AV engine.
        receiver.onStatusChange = { [weak bridge] in
            DispatchQueue.main.async { bridge?.flushStatus() }
        }
    }

    private init(receiver: CastVirtualReceiver) {
        self.receiver = receiver
        self.registry = CastReceiverViewRegistry(
            playerProvider: { [weak receiver] in
                (receiver?.activeEngine as? CastAVPlayerEngine)?.player
            },
            statusProvider: { [weak receiver] in
                guard let receiver else { return (false, CastMediaSnapshot()) }
                return (receiver.isRunning, receiver.snapshot)
            }
        )
        super.init()
    }

    // MARK: - platform view registry

    func addView(_ view: CastTVPlatformView) {
        // Late binding: a view mounted after headless playback started gets
        // the live player and current PLAYING snapshot immediately.
        registry.add(view)
    }

    func removeView(_ view: CastTVPlatformView) {
        registry.remove(view)
    }

    // MARK: - status

    private func flushStatus() {
        let running = receiver.isRunning
        let snapshot = receiver.snapshot
        let payload = statusPayload(running: running, snapshot: snapshot)
        eventSink?(payload)
        registry.flush()
    }

    private func statusPayload(running: Bool,
                               snapshot: CastMediaSnapshot) -> [String: Any] {
        return [
            "running": running,
            "state": snapshot.state.rawValue,
            "position": snapshot.position,
            "duration": snapshot.duration,
            "volume": snapshot.volume,
            "muted": snapshot.muted,
            "mediaUrl": snapshot.mediaURL?.absoluteString as Any? ?? NSNull(),
        ]
    }

    // MARK: - method channel

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "start":
            receiver.start { [weak self] outcome in
                DispatchQueue.main.async {
                    switch outcome {
                    case .success:
                        self?.registry.rebindAll()
                        self?.flushStatus()
                        result(true)
                    case .failure(let error):
                        result(FlutterError(code: "CAST_START_FAILED",
                                            message: "\(error)",
                                            details: nil))
                    }
                }
            }
        case "stop":
            receiver.stop { [weak self] in
                DispatchQueue.main.async {
                    self?.registry.detachAll()
                    self?.flushStatus()
                    result(true)
                }
            }
        case "isRunning":
            result(NSNumber(value: receiver.isRunning))
        case "playbackHealth":
            result(playbackHealthPayload())
        case "rebindViews":
            registry.rebindAll()
            flushStatus()
            result(true)
        case "playUrl":
            handlePlayUrl(call, result: result)
        case "transportPause":
            receiver.pausePlayback { [weak self] outcome in
                self?.completeTransport(outcome, result: result)
            }
        case "transportResume":
            receiver.resumePlayback { [weak self] outcome in
                self?.completeTransport(outcome, result: result)
            }
        case "transportStop":
            receiver.stopPlayback { [weak self] outcome in
                self?.completeTransport(outcome, result: result)
            }
        case "transportSeek":
            handleTransportSeek(call, result: result)
        case "transportSetVolume":
            handleTransportSetVolume(call, result: result)
        case "analyzeMedia":
            handleAnalyzeMedia(call, result: result)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    /// Maps receiver transport outcomes onto stable channel error codes.
    private func completeTransport(_ outcome: Result<Void, Error>,
                                   result: @escaping FlutterResult) {
        DispatchQueue.main.async {
            switch outcome {
            case .success:
                result(true)
            case .failure(let error as CastVirtualReceiver.Lifecycle):
                switch error {
                case .invalidArgument:
                    result(FlutterError(code: "CAST_INVALID_ARGUMENT",
                                        message: "播控参数超出有效范围",
                                        details: nil))
                case .notRunning:
                    result(FlutterError(code: "CAST_RECEIVER_NOT_RUNNING",
                                        message: "虚拟电视未运行，请先启用接收器",
                                        details: nil))
                case .invalidURL, .alreadyStarting, .bindFailed:
                    result(FlutterError(code: "CAST_RECEIVER_NOT_RUNNING",
                                        message: "\(error)",
                                        details: nil))
                }
            case .failure(let error):
                result(FlutterError(code: "CAST_RECEIVER_NOT_RUNNING",
                                    message: "\(error)",
                                    details: nil))
            }
        }
    }

    private func handleTransportSeek(_ call: FlutterMethodCall,
                                     result: @escaping FlutterResult) {
        guard let arguments = call.arguments as? [String: Any],
              let seconds = arguments["seconds"] as? NSNumber else {
            result(FlutterError(code: "CAST_INVALID_ARGUMENT",
                                message: "缺少跳转位置参数",
                                details: nil))
            return
        }
        receiver.seekPlayback(seconds: seconds.doubleValue) { [weak self] outcome in
            self?.completeTransport(outcome, result: result)
        }
    }

    private func handleTransportSetVolume(_ call: FlutterMethodCall,
                                          result: @escaping FlutterResult) {
        guard let arguments = call.arguments as? [String: Any],
              let volume = arguments["volume"] as? NSNumber else {
            result(FlutterError(code: "CAST_INVALID_ARGUMENT",
                                message: "缺少音量参数",
                                details: nil))
            return
        }
        receiver.setPlaybackVolume(volume.intValue) { [weak self] outcome in
            self?.completeTransport(outcome, result: result)
        }
    }

    /// Reads codec/profile/level/resolution/frame-rate/bitrate parameters for
    /// an arbitrary http(s) URL so the debug page can verify media without a
    /// host-side ffprobe.
    private func handleAnalyzeMedia(_ call: FlutterMethodCall,
                                    result: @escaping FlutterResult) {
        guard let arguments = call.arguments as? [String: Any],
              let url = arguments["url"] as? String, !url.isEmpty else {
            result(FlutterError(code: "CAST_INVALID_URL",
                                message: "缺少媒体地址参数",
                                details: nil))
            return
        }
        CastMediaProbe.analyze(url: url) { outcome in
            // CastMediaProbe already delivers on the main thread.
            switch outcome {
            case .success(let info):
                result(info.wire)
            case .failure(let error as CastMediaProbe.ProbeError):
                switch error {
                case .invalidURL:
                    result(FlutterError(code: "CAST_INVALID_URL",
                                        message: "仅支持 http/https 媒体地址",
                                        details: nil))
                case .loadFailed(let reason):
                    result(FlutterError(code: "CAST_MEDIA_ANALYZE_FAILED",
                                        message: "媒体分析失败：\(reason)",
                                        details: nil))
                }
            case .failure(let error):
                result(FlutterError(code: "CAST_MEDIA_ANALYZE_FAILED",
                                    message: "媒体分析失败：\(error)",
                                    details: nil))
            }
        }
    }

    /// Standalone URL playback for the debug page. The receiver validates the
    /// URL and lifecycle state; failures map to stable channel error codes
    /// that the Dart side translates into Chinese user-facing messages.
    private func handlePlayUrl(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let arguments = call.arguments as? [String: Any],
              let url = arguments["url"] as? String else {
            result(FlutterError(code: "CAST_INVALID_URL",
                                message: "缺少播放地址参数",
                                details: nil))
            return
        }
        receiver.play(url: url) { outcome in
            DispatchQueue.main.async {
                switch outcome {
                case .success:
                    result(true)
                case .failure(let error as CastVirtualReceiver.Lifecycle):
                    switch error {
                    case .invalidURL:
                        result(FlutterError(code: "CAST_INVALID_URL",
                                            message: "仅支持 http/https 播放地址",
                                            details: nil))
                    case .notRunning:
                        result(FlutterError(code: "CAST_RECEIVER_NOT_RUNNING",
                                            message: "虚拟电视未运行，请先启用接收器",
                                            details: nil))
                    case .invalidArgument:
                        result(FlutterError(code: "CAST_INVALID_ARGUMENT",
                                            message: "播控参数超出有效范围",
                                            details: nil))
                    case .alreadyStarting, .bindFailed:
                        result(FlutterError(code: "CAST_RECEIVER_NOT_RUNNING",
                                            message: "\(error)",
                                            details: nil))
                    }
                case .failure(let error):
                    result(FlutterError(code: "CAST_RECEIVER_NOT_RUNNING",
                                        message: "\(error)",
                                        details: nil))
                }
            }
        }
    }

    // MARK: - playback health

    /// Snapshot of the receiver, its AV engine and every attached view layer,
    /// returned to Dart for the debug-page "播放自检" card. All AVFoundation
    /// reads are marshalled onto the main thread (KVO contract).
    private func playbackHealthPayload() -> [String: Any] {
        let running = receiver.isRunning
        let snapshot = receiver.snapshot
        let engine = receiver.activeEngine as? CastAVPlayerEngine
        let layer = registry.layerHealthSummary()

        var payload: [String: Any] = [
            "running": running,
            "state": snapshot.state.rawValue,
            "position": snapshot.position,
            "duration": snapshot.duration,
            "viewCount": layer.viewCount,
            "readyForDisplayCount": layer.readyCount,
            "layerWidth": layer.width,
            "layerHeight": layer.height,
        ]

        guard let engine else {
            payload["engineMounted"] = false
            return payload
        }
        let player = engine.player
        payload["engineMounted"] = true
        payload["hasCurrentItem"] = player.currentItem != nil
        if let item = player.currentItem {
            payload["itemStatus"] = itemStatusString(item.status)
        } else {
            payload["itemStatus"] = "none"
        }
        payload["timeControlStatus"] = timeControlString(player.timeControlStatus)
        payload["rate"] = player.rate
        return payload
    }

    private func itemStatusString(_ status: AVPlayerItem.Status) -> String {
        switch status {
        case .unknown: return "unknown"
        case .readyToPlay: return "readyToPlay"
        case .failed: return "failed"
        @unknown default: return "unknown"
        }
    }

    private func timeControlString(_ status: AVPlayer.TimeControlStatus) -> String {
        switch status {
        case .paused: return "paused"
        case .waitingToPlayAtSpecifiedRate: return "waiting"
        case .playing: return "playing"
        @unknown default: return "paused"
        }
    }
}

extension CastReceiverBridge: FlutterStreamHandler {
    func onListen(withArguments arguments: Any?,
                  eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = events
        events(statusPayload(running: receiver.isRunning, snapshot: receiver.snapshot))
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        self.eventSink = nil
        return nil
    }
}
