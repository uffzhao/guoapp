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
    private let views = NSHashTable<CastTVPlatformView>.weakObjects()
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
        super.init()
    }

    // MARK: - platform view registry

    func addView(_ view: CastTVPlatformView) {
        views.add(view)
        view.attach(to: currentPlayer())
        view.update(running: receiver.isRunning, snapshot: receiver.snapshot)
    }

    func removeView(_ view: CastTVPlatformView) {
        view.attach(to: nil)
        views.remove(view)
    }

    private func currentPlayer() -> AVPlayer? {
        (receiver.activeEngine as? CastAVPlayerEngine)?.player
    }

    private func attachViews() {
        let player = currentPlayer()
        for view in views.allObjects { view.attach(to: player) }
    }

    private func detachViews() {
        for view in views.allObjects { view.attach(to: nil) }
    }

    // MARK: - status

    private func flushStatus() {
        let running = receiver.isRunning
        let snapshot = receiver.snapshot
        let payload = statusPayload(running: running, snapshot: snapshot)
        eventSink?(payload)
        for view in views.allObjects {
            view.update(running: running, snapshot: snapshot)
        }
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
                        self?.attachViews()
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
                    self?.detachViews()
                    self?.flushStatus()
                    result(true)
                }
            }
        case "isRunning":
            result(NSNumber(value: receiver.isRunning))
        default:
            result(FlutterMethodNotImplemented)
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
