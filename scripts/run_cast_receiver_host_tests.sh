#!/usr/bin/env bash
#
# Host-side XCTest runner for the iOS virtual-TV receiver core.
#
# Stages the exact production Swift sources from ios/Runner/CastReceiver into
# the gitignored SwiftPM package at ios/CastReceiverHostTests/Sources and runs
# `swift test` on macOS. Only Flutter/UIKit-free sources are eligible; the
# AVFoundation/Network frameworks used by the receiver exist on macOS.
#
# Usage: scripts/run_cast_receiver_host_tests.sh [extra swift test args]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PKG_DIR="$REPO_ROOT/ios/CastReceiverHostTests"
PROD_DIR="$REPO_ROOT/ios/Runner/CastReceiver"
CORE_DIR="$PKG_DIR/Sources/CastReceiverCore"

# Keep this list in sync with ios/Runner/CastReceiver: every file here must
# compile without Flutter/UIKit (iOS-only blocks are wrapped in #if os(iOS)).
PRODUCTION_FILES=(
  CastDLNAProtocol
  CastMediaEngine
  CastMediaProbe
  CastPlaybackStateMachine
  CastAVPlayerEngine
  CastSsdpResponder
  CastDLNAHttpServer
  CastVirtualReceiver
  CastReceiverViewRegistry
  CastLanPermissionProbe
)

rm -rf "$CORE_DIR"
mkdir -p "$CORE_DIR"
for name in "${PRODUCTION_FILES[@]}"; do
  cp "$PROD_DIR/$name.swift" "$CORE_DIR/$name.swift"
done

cd "$PKG_DIR"
exec swift test "$@"
