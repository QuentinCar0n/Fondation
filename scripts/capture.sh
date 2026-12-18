#!/usr/bin/env bash
# One iOS screenshot in one command: builds the app (unless --no-build), starts a private
# fondationd on a throwaway data dir, launches the app on the simulator against it with the
# given launch arguments, and saves a PNG.
#
#   scripts/capture.sh <out.png> [--no-build] [--dark|--light] [-- <app launch args...>]
#
# Examples:
#   scripts/capture.sh docs/shots/home.png -- -FONDATION_OPEN_ON_LAUNCH new-chat
#   scripts/capture.sh /tmp/prs.png --no-build -- -FONDATION_TAB prs
#
# Environment:
#   SIM            simulator name (default "iPhone"); one per family, never created here
#   DISPLAY_INDEX  display for `simctl io screenshot` (default 0; "iPhone Duo" needs 1)
#   CAPTURE_DATA   daemon data dir to reuse (seeded projects); default: a new empty one
#   PORT           daemon port (default 7741)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(pwd)

out=${1:?usage: scripts/capture.sh <out.png> [--no-build] [--dark|--light] [-- args...]}
shift
build=1
appearance=dark
while [ $# -gt 0 ]; do
  case "$1" in
    --no-build) build=0 ;;
    --dark) appearance=dark ;;
    --light) appearance=light ;;
    --) shift; break ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done

SIM=${SIM:-iPhone}
DISPLAY_INDEX=${DISPLAY_INDEX:-0}
PORT=${PORT:-7741}
BUNDLE=com.ultra.fondation.mobile
DERIVED="$HOME/Library/Developer/Xcode/DerivedData/FondationMobile-capture"

udid=$(xcrun simctl list devices available | awk -v n="$SIM" -F '[()]' '$1 ~ "^ +"n" +$" { print $2; exit }')
[ -n "$udid" ] || { echo "simulator \"$SIM\" not found" >&2; exit 1; }
xcrun simctl boot "$udid" 2>/dev/null || true

if [ "$build" = 1 ]; then
  (cd apple/Apps/FondationMobile && xcodegen generate -q)
  xcodebuild -project apple/Apps/FondationMobile/FondationMobile.xcodeproj -scheme FondationMobile \
    -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$DERIVED" -quiet build
  xcrun simctl install "$udid" "$DERIVED/Build/Products/Debug-iphonesimulator/FondationMobile.app"
fi

daemon="$ROOT/target/debug/fondationd"
[ -x "$daemon" ] || cargo build -q -p fondationd
data=${CAPTURE_DATA:-$(mktemp -d "${TMPDIR:-/tmp}/fondation-capture.XXXXXX")}
"$daemon" --data-dir "$data" up --port "$PORT" >"$data/capture-daemon.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; xcrun simctl terminate "$udid" "$BUNDLE" 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do curl -sf -m 1 "http://127.0.0.1:$PORT/api/shell" >/dev/null && break; sleep 0.2; done

xcrun simctl ui "$udid" appearance "$appearance"
xcrun simctl terminate "$udid" "$BUNDLE" 2>/dev/null || true
# The app sends the throwaway daemon's API token: writes and sockets need it (SEC1).
xcrun simctl launch "$udid" "$BUNDLE" -FONDATION_DAEMON_URL "http://127.0.0.1:$PORT" \
  -FONDATION_DAEMON_TOKEN_FILE "$data/api-token" "$@" >/dev/null
sleep "${SETTLE:-6}"
mkdir -p "$(dirname "$out")"
xcrun simctl io "$udid" screenshot --display="$DISPLAY_INDEX" "$out" >/dev/null 2>&1
echo "$out"
