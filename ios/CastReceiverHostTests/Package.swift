// swift-tools-version:5.9
import PackageDescription

// Host-side (macOS) XCTest home for the iOS virtual-TV receiver core.
//
// This package is committed, but its CastReceiverCore target sources are not:
// scripts/run_cast_receiver_host_tests.sh copies the exact production files
// from ios/Runner/CastReceiver into the gitignored Sources/ directory before
// every `swift test`, so the tests always run against the shipping code.
// Only Flutter/UIKit-free production sources are eligible (AVFoundation and
// Network frameworks exist on macOS); CastReceiverBridge/CastTVPlatformView
// stay excluded because they import Flutter/UIKit.
let package = Package(
    name: "CastReceiverHostTests",
    platforms: [
        .macOS(.v12),
    ],
    targets: [
        .target(
            name: "CastReceiverCore",
            path: "Sources/CastReceiverCore"
        ),
        .testTarget(
            name: "CastReceiverCoreTests",
            dependencies: ["CastReceiverCore"],
            path: "Tests/CastReceiverCoreTests"
        ),
    ]
)
