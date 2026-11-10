//
//  CastLanPermissionChannel.swift
//  Runner
//
//  Flutter glue for the Multicast Networking entitlement + Local Network
//  privacy permission. All decisions live in CastLanPermissionProbe.swift
//  (Flutter-free, covered by macOS host XCTests); this type only bridges
//  method calls and marshals every reply back onto the main queue, because
//  the NWConnection probe callbacks arrive on a private queue.
//

import Flutter

final class CastLanPermissionChannel: NSObject {
    static let name = "duanju/cast-lan-permission"

    private let controller: CastLanPermissionController

    init(controller: CastLanPermissionController = CastLanPermissionController()) {
        self.controller = controller
        super.init()
    }

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: name,
            binaryMessenger: registrar.messenger()
        )
        let instance = CastLanPermissionChannel()
        channel.setMethodCallHandler { call, result in
            instance.handle(call, result: result)
        }
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        controller.handle(
            method: call.method,
            reply: { payload in
                DispatchQueue.main.async { result(payload) }
            },
            unknownMethod: {
                DispatchQueue.main.async { result(FlutterMethodNotImplemented) }
            }
        )
    }
}
