#!/usr/bin/env bash
#
# End-to-end DLNA discovery regression on the iOS Simulator.
#
# Starts the host-side mock MediaRenderer fixture
# (integration_test/fixtures/mock_dlna_renderer.py), runs the real production
# cast sheet through integration_test on a simulator, and tears the fixture
# down afterwards. The simulator shares the host loopback network, so the app
# discovers the fixture via 127.0.0.1:19001 without a physical TV.
#
# The script is headless-CI friendly: with no SIM_UDID and no booted
# simulator it selects an available iPhone under the newest installed iOS
# runtime and boots it via `simctl bootstatus`.
#
# Usage:
#   scripts/run_cast_discovery_sim_test.sh
#   SIM_UDID=<udid> scripts/run_cast_discovery_sim_test.sh
#   SIM_NAME='iPhone 17' scripts/run_cast_discovery_sim_test.sh
#   GUO_HOLD_SECONDS=20 scripts/run_cast_discovery_sim_test.sh   # screenshot time
#
# Configuration (same names as the Dart --dart-define keys):
#   GUO_MOCK_UDN GUO_MOCK_NAME GUO_EXPECT_CONTROL_PATH
#   GUO_SCAN_SECONDS GUO_WAIT_SECONDS GUO_HOLD_SECONDS GUO_REQUIRE_TARGET
#   MOCK_HTTP_PORT MOCK_LOOPBACK_PORT
#   CAST_SIM_LOG_DIR (default: <repo>/build/cast-sim)
#
# Any extra arguments are forwarded to `flutter test`.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FIXTURE="$REPO_ROOT/integration_test/fixtures/mock_dlna_renderer.py"
TEST_FILE="$REPO_ROOT/integration_test/cast_discovery_sim_test.dart"

PYTHON_BIN="${PYTHON:-python3}"

# Globals so the EXIT/signal trap can reach the fixture PID after main's
# locals have gone out of scope (set -u would otherwise trip on the trap).
MOCK_PID=""
MOCK_LOG=""
TEST_LOG=""

cleanup() {
  if [[ -n "${MOCK_PID:-}" ]] && kill -0 "$MOCK_PID" 2>/dev/null; then
    kill "$MOCK_PID" 2>/dev/null || true
    wait "$MOCK_PID" 2>/dev/null || true
  fi
  [[ -n "$MOCK_LOG" ]] && echo "mock renderer log: $MOCK_LOG"
  [[ -n "$TEST_LOG" ]] && echo "integration test log: $TEST_LOG"
}

on_signal() {
  cleanup
  exit 130
}

# Resolve flutter: explicit $FLUTTER, PATH, then the standard local checkout.
resolve_flutter() {
  if [[ -n "${FLUTTER:-}" ]]; then
    printf '%s' "$FLUTTER"
  elif command -v flutter >/dev/null 2>&1; then
    command -v flutter
  elif [[ -x "$HOME/flutter/bin/flutter" ]]; then
    printf '%s' "$HOME/flutter/bin/flutter"
  else
    echo "error: flutter not found; set FLUTTER=/path/to/flutter" >&2
    exit 1
  fi
}

# First booted iOS simulator UDID, or empty string.
booted_simulator_udid() {
  xcrun simctl list devices booted 2>/dev/null \
    | grep -oE '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' \
    | head -n1 || true
}

# Pick an available iPhone UDID under the newest installed iOS runtime.
# SIM_NAME, when set, is a case-sensitive substring filter on the device name.
pick_simulator_udid() {
  local name_filter="${SIM_NAME:-}"
  xcrun simctl list devices available -j 2>/dev/null \
    | SIM_NAME_FILTER="$name_filter" "$PYTHON_BIN" -c '
import json, os, sys

try:
    payload = json.load(sys.stdin)
except Exception:
    sys.exit(0)

runtimes = {r.get("identifier", ""): r for r in payload.get("runtimes", [])}
name_filter = os.environ.get("SIM_NAME_FILTER", "")
best = None  # (runtime_version_tuple, udid)

for runtime_id, devices in payload.get("devices", {}).items():
    runtime = runtimes.get(runtime_id, {})
    raw_version = str(runtime.get("version", "0"))
    try:
        version = tuple(int(part) for part in raw_version.split(".") if part.isdigit())
    except ValueError:
        version = (0,)
    for device in devices:
        if not device.get("isAvailable", False):
            continue
        name = device.get("name", "")
        if "iPhone" not in name:
            continue
        if name_filter and name_filter not in name:
            continue
        udid = device.get("udid", "")
        if not udid:
            continue
        candidate = (version, udid)
        if best is None or version > best[0]:
            best = candidate

if best is not None:
    print(best[1])
' || true
}

# Resolve a target simulator and make sure it is booted. Echoes the UDID.
resolve_simulator() {
  local udid="${SIM_UDID:-}"
  if [[ -z "$udid" ]]; then
    udid="$(booted_simulator_udid)"
  fi
  if [[ -z "$udid" ]]; then
    udid="$(pick_simulator_udid)"
  fi
  if [[ -z "$udid" ]]; then
    echo "error: no available iPhone simulator found." >&2
    echo "Install one with Xcode or: xcodebuild -downloadPlatform iOS" >&2
    exit 1
  fi
  # bootstatus boots (if needed) and waits until the simulator is ready.
  xcrun simctl bootstatus "$udid" -b >/dev/null 2>&1 || true
  printf '%s' "$udid"
}

main() {
  local flutter_bin
  flutter_bin="$(resolve_flutter)"
  local device_id
  device_id="$(resolve_simulator)"
  echo ">> target simulator: $device_id"

  # Keep fixture and test defaults identical to the Dart config class.
  local guo_mock_udn="${GUO_MOCK_UDN:-uuid:guo-mock-renderer-0001-5eeda1}"
  local guo_mock_name="${GUO_MOCK_NAME:-GuoMock TV (Sim)}"
  local guo_expect_control_path="${GUO_EXPECT_CONTROL_PATH:-/AVTransport/control}"
  local guo_scan_seconds="${GUO_SCAN_SECONDS:-6}"
  local guo_wait_seconds="${GUO_WAIT_SECONDS:-15}"
  local guo_hold_seconds="${GUO_HOLD_SECONDS:-0}"
  local guo_require_target="${GUO_REQUIRE_TARGET:-true}"
  local mock_http_port="${MOCK_HTTP_PORT:-18080}"
  local mock_loopback_port="${MOCK_LOOPBACK_PORT:-19001}"

  local log_dir="${CAST_SIM_LOG_DIR:-$REPO_ROOT/build/cast-sim}"
  mkdir -p "$log_dir"
  MOCK_LOG="$log_dir/mock-dlna.log"
  TEST_LOG="$log_dir/integration-test.log"
  : >"$MOCK_LOG"

  trap cleanup EXIT
  trap on_signal INT TERM

  echo ">> starting mock renderer (http=$mock_http_port loopback=$mock_loopback_port)"
  "$PYTHON_BIN" "$FIXTURE" \
    --udn "$guo_mock_udn" \
    --friendly-name "$guo_mock_name" \
    --http-port "$mock_http_port" \
    --loopback-port "$mock_loopback_port" \
    >"$MOCK_LOG" 2>&1 &
  MOCK_PID="$!"

  # Wait for the HTTP description endpoint (max ~10s).
  local ready=0
  for _ in $(seq 1 40); do
    if curl -fsS "http://127.0.0.1:${mock_http_port}/desc.xml" >/dev/null 2>&1; then
      ready=1
      break
    fi
    if ! kill -0 "$MOCK_PID" 2>/dev/null; then
      echo "error: mock renderer exited early; log follows:" >&2
      cat "$MOCK_LOG" >&2
      exit 1
    fi
    sleep 0.25
  done
  if [[ "$ready" -ne 1 ]]; then
    echo "error: mock renderer description endpoint did not become ready" >&2
    cat "$MOCK_LOG" >&2
    exit 1
  fi

  local dart_defines=(
    --dart-define=GUO_MOCK_UDN="$guo_mock_udn"
    --dart-define=GUO_MOCK_NAME="$guo_mock_name"
    --dart-define=GUO_EXPECT_CONTROL_PATH="$guo_expect_control_path"
    --dart-define=GUO_SCAN_SECONDS="$guo_scan_seconds"
    --dart-define=GUO_WAIT_SECONDS="$guo_wait_seconds"
    --dart-define=GUO_HOLD_SECONDS="$guo_hold_seconds"
    --dart-define=GUO_REQUIRE_TARGET="$guo_require_target"
  )

  echo ">> running integration test on simulator $device_id"
  cd "$REPO_ROOT"
  set +e
  "$flutter_bin" test "$TEST_FILE" \
    -d "$device_id" \
    "${dart_defines[@]}" \
    "$@" 2>&1 | tee "$TEST_LOG"
  local test_status="${PIPESTATUS[0]}"
  set -e

  if [[ "$test_status" -ne 0 ]]; then
    echo "error: integration test failed (exit $test_status); see $TEST_LOG" >&2
    exit "$test_status"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
