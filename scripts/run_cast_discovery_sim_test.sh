#!/usr/bin/env bash
#
# End-to-end DLNA discovery regression on the iOS Simulator.
#
# Starts the host-side mock MediaRenderer fixture
# (integration_test/fixtures/mock_dlna_renderer.py), runs the real production
# cast sheet through integration_test on a booted simulator, and tears the
# fixture down afterwards. The simulator shares the host loopback network, so
# the app discovers the fixture via 127.0.0.1:19001 without a physical TV.
#
# Usage:
#   scripts/run_cast_discovery_sim_test.sh
#   SIM_UDID=<udid> scripts/run_cast_discovery_sim_test.sh
#   GUO_HOLD_SECONDS=20 scripts/run_cast_discovery_sim_test.sh   # screenshot time
#
# Configuration (same names as the Dart --dart-define keys):
#   GUO_MOCK_UDN GUO_MOCK_NAME GUO_EXPECT_CONTROL_PATH
#   GUO_SCAN_SECONDS GUO_WAIT_SECONDS GUO_HOLD_SECONDS GUO_REQUIRE_TARGET
#   MOCK_HTTP_PORT MOCK_LOOPBACK_PORT
#
# Any extra arguments are forwarded to `flutter test`.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FIXTURE="$REPO_ROOT/integration_test/fixtures/mock_dlna_renderer.py"
TEST_FILE="$REPO_ROOT/integration_test/cast_discovery_sim_test.dart"

PYTHON_BIN="${PYTHON:-python3}"

# Resolve flutter: explicit $FLUTTER, PATH, then the standard local checkout.
FLUTTER_BIN="${FLUTTER:-}"
if [[ -z "$FLUTTER_BIN" ]]; then
  if command -v flutter >/dev/null 2>&1; then
    FLUTTER_BIN="flutter"
  elif [[ -x "$HOME/flutter/bin/flutter" ]]; then
    FLUTTER_BIN="$HOME/flutter/bin/flutter"
  else
    echo "error: flutter not found; set FLUTTER=/path/to/flutter" >&2
    exit 1
  fi
fi

# Target simulator: explicit SIM_UDID, else the first booted iOS simulator.
DEVICE_ID="${SIM_UDID:-}"
if [[ -z "$DEVICE_ID" ]]; then
  DEVICE_ID="$(xcrun simctl list devices booted 2>/dev/null \
    | grep -oE '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' \
    | head -n1 || true)"
fi
if [[ -z "$DEVICE_ID" ]]; then
  echo "error: no booted iOS simulator. Boot one with:" >&2
  echo "  xcrun simctl boot 'iPhone 17'   # or open Xcode > Window > Devices" >&2
  exit 1
fi

# Keep fixture and test defaults identical to the Dart config class.
GUO_MOCK_UDN="${GUO_MOCK_UDN:-uuid:guo-mock-renderer-0001-5eeda1}"
GUO_MOCK_NAME="${GUO_MOCK_NAME:-GuoMock TV (Sim)}"
GUO_EXPECT_CONTROL_PATH="${GUO_EXPECT_CONTROL_PATH:-/AVTransport/control}"
GUO_SCAN_SECONDS="${GUO_SCAN_SECONDS:-6}"
GUO_WAIT_SECONDS="${GUO_WAIT_SECONDS:-15}"
GUO_HOLD_SECONDS="${GUO_HOLD_SECONDS:-0}"
GUO_REQUIRE_TARGET="${GUO_REQUIRE_TARGET:-true}"
MOCK_HTTP_PORT="${MOCK_HTTP_PORT:-18080}"
MOCK_LOOPBACK_PORT="${MOCK_LOOPBACK_PORT:-19001}"

LOG_FILE="$(mktemp -t guo-mock-dlna.log)"
MOCK_PID=""
cleanup() {
  if [[ -n "$MOCK_PID" ]] && kill -0 "$MOCK_PID" 2>/dev/null; then
    kill "$MOCK_PID" 2>/dev/null || true
    wait "$MOCK_PID" 2>/dev/null || true
  fi
  echo "mock renderer log: $LOG_FILE"
}
trap cleanup EXIT INT TERM

echo ">> starting mock renderer (http=$MOCK_HTTP_PORT loopback=$MOCK_LOOPBACK_PORT)"
"$PYTHON_BIN" "$FIXTURE" \
  --udn "$GUO_MOCK_UDN" \
  --friendly-name "$GUO_MOCK_NAME" \
  --http-port "$MOCK_HTTP_PORT" \
  --loopback-port "$MOCK_LOOPBACK_PORT" \
  >"$LOG_FILE" 2>&1 &
MOCK_PID="$!"

# Wait for the HTTP description endpoint (max ~10s).
for _ in $(seq 1 40); do
  if curl -fsS "http://127.0.0.1:${MOCK_HTTP_PORT}/desc.xml" >/dev/null 2>&1; then
    break
  fi
  if ! kill -0 "$MOCK_PID" 2>/dev/null; then
    echo "error: mock renderer exited early; log follows:" >&2
    cat "$LOG_FILE" >&2
    exit 1
  fi
  sleep 0.25
done
if ! curl -fsS "http://127.0.0.1:${MOCK_HTTP_PORT}/desc.xml" >/dev/null 2>&1; then
  echo "error: mock renderer description endpoint did not become ready" >&2
  cat "$LOG_FILE" >&2
  exit 1
fi

DART_DEFINES=(
  --dart-define=GUO_MOCK_UDN="$GUO_MOCK_UDN"
  --dart-define=GUO_MOCK_NAME="$GUO_MOCK_NAME"
  --dart-define=GUO_EXPECT_CONTROL_PATH="$GUO_EXPECT_CONTROL_PATH"
  --dart-define=GUO_SCAN_SECONDS="$GUO_SCAN_SECONDS"
  --dart-define=GUO_WAIT_SECONDS="$GUO_WAIT_SECONDS"
  --dart-define=GUO_HOLD_SECONDS="$GUO_HOLD_SECONDS"
  --dart-define=GUO_REQUIRE_TARGET="$GUO_REQUIRE_TARGET"
)

echo ">> running integration test on simulator $DEVICE_ID"
cd "$REPO_ROOT"
"$FLUTTER_BIN" test "$TEST_FILE" \
  -d "$DEVICE_ID" \
  "${DART_DEFINES[@]}" \
  "$@"
