#!/usr/bin/env bash
# A/B bench of the Mac timeline (design/perf/chat-perf-2026-12-15.md), on a throwaway daemon.
#
#   scripts/perf/mac_timeline_ab.sh <built Fondation.app> <work dir> <port> <mode>...
#
# Modes: appkit (FONDATION_TIMELINE=appkit, AppKit timeline), swiftui (default: SwiftUI with the tail window),
# legacy (FONDATION_PERF_LEGACY=1). Each mode runs ChatPerfProbe once, in the order given, and writes
# <work dir>/<mode>-<n>.json. The app is copied once as com.ultra.fondation.mac.timeline (ad-hoc signed,
# no entitlements) and runs with a throwaway home (CFFIXED_USER_HOME): it never touches the real app or its
# data. Its defaults live in the com.ultra.fondation.mac.timeline domain (cfprefsd ignores the throwaway
# home), cleared before each run so a run never restores the previous run's thread or scroll position. The daemon is started here on <port> with a temporary data dir and seeded with
# scripts/perf/seed_long_thread.py, then stopped at the end. Ports 7433, 3999, 4021, 50338, 50340 are refused.
set -euo pipefail

APP_SRC="$1"; WORK="$2"; PORT="$3"; shift 3
case "$PORT" in 7433|3999|4021|50338|50340) echo "refused port $PORT" >&2; exit 2;; esac
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DAEMON="${FONDATIOND:-$ROOT/target/release/fondationd}"
mkdir -p "$WORK"

APP="$WORK/Fondation-timeline.app"
if [ ! -d "$APP" ]; then
  cp -R "$APP_SRC" "$APP"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.ultra.fondation.mac.timeline" "$APP/Contents/Info.plist"
  codesign --force --deep --sign - "$APP" >/dev/null 2>&1
fi

DAEMON_PID=""
cleanup() { if [ -n "$DAEMON_PID" ]; then kill "$DAEMON_PID" 2>/dev/null || true; wait "$DAEMON_PID" 2>/dev/null || true; fi; }
trap cleanup EXIT

if curl -s -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then echo "port $PORT already in use" >&2; exit 2; fi
if pgrep -f "^[^ ]*Fondation-timeline[.]app/Contents/MacOS" >/dev/null; then echo "a bench app is already running" >&2; exit 2; fi
if [ ! -f "$WORK/seeded" ]; then rm -rf "$WORK/data"; fi
mkdir -p "$WORK/data" "$WORK/daemon-home"
HOME="$WORK/daemon-home" FONDATION_REPLAY_STREAM_CHARS=6 FONDATION_REPLAY_STREAM_DELAY_MS=4 \
  "$DAEMON" --data-dir "$WORK/data" up --port "$PORT" >"$WORK/daemon.log" 2>&1 &
DAEMON_PID=$!
for _ in $(seq 1 100); do curl -sf "http://127.0.0.1:$PORT/api/shell" >/dev/null 2>&1 && break; sleep 0.2; done
if [ ! -f "$WORK/seeded" ]; then
  python3 "$ROOT/scripts/perf/seed_long_thread.py" --port "$PORT" >"$WORK/seed.json"
  touch "$WORK/seeded"
fi

n=0
for mode in "$@"; do
  n=$((n + 1))
  extra=()
  case "$mode" in
    appkit) extra=(FONDATION_TIMELINE=appkit) ;;
    swiftui) ;;
    legacy) extra=(FONDATION_PERF_LEGACY=1) ;;
    *) echo "unknown mode $mode" >&2; exit 2 ;;
  esac
  rm -rf "$WORK/app-home"; mkdir -p "$WORK/app-home"
  defaults delete com.ultra.fondation.mac.timeline >/dev/null 2>&1 || true
  out="$WORK/$mode-$n.json"
  env CFFIXED_USER_HOME="$WORK/app-home" HOME="$WORK/app-home" FONDATION_ALLOW_TEST_HOOKS=1 \
    FONDATION_DAEMON_URL="http://127.0.0.1:$PORT" FONDATION_PERF_PROBE="$out" FONDATION_PERF_EXIT=1 \
    ${extra[@]+"${extra[@]}"} "$APP/Contents/MacOS/$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$APP/Contents/Info.plist")" >"$WORK/$mode-$n.log" 2>&1 || true
  echo "$mode -> $out"
done
