#!/usr/bin/env bash
# Headless Android emulator for the UI tests on fondev-linux.
#   emulator.sh start   creates the AVD if needed, boots it, waits for boot_completed
#   emulator.sh stop    kills the emulator started by this script and waits for it to exit
#   emulator.sh status  adb devices and whether our emulator process is alive
# Needs KVM (/dev/kvm, user in group kvm). Without it the emulator would run unaccelerated and
# take tens of minutes to boot: the script refuses (spec risk: Firebase Test Lab or an ARM image).
set -euo pipefail
SDK="${ANDROID_HOME:-$HOME/Android/Sdk}"
AVD="${FONDATION_AVD:-fondation-api34-x86_64}"
IMAGE="${FONDATION_AVD_IMAGE:-system-images;android-34;google_apis;x86_64}"
ADB="$SDK/platform-tools/adb"
EMULATOR="$SDK/emulator/emulator"
PORT="${FONDATION_EMULATOR_PORT:-5554}"
SERIAL="emulator-$PORT"
LOG="${FONDATION_EMULATOR_LOG:-/tmp/fondation-emulator.log}"
PIDFILE="/tmp/fondation-emulator-$PORT.pid"
BOOT_TIMEOUT_S="${FONDATION_EMULATOR_BOOT_TIMEOUT:-300}"

running() { [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; }

case "${1:-}" in
start)
  if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    echo "emulator.sh: /dev/kvm is missing or not usable by $(id -un); no accelerated emulator" >&2
    exit 3
  fi
  if running; then
    echo "emulator already running ($SERIAL)"
    exit 0
  fi
  if ! "$EMULATOR" -list-avds | grep -qx "$AVD"; then
    if [ ! -d "$SDK/system-images/$(echo "$IMAGE" | cut -d';' -f2- | tr ';' '/')" ]; then
      yes | "$SDK/cmdline-tools/latest/bin/sdkmanager" "$IMAGE" >/dev/null
    fi
    echo no | "$SDK/cmdline-tools/latest/bin/avdmanager" create avd -n "$AVD" -k "$IMAGE" -d pixel_6 --force
  fi
  "$ADB" start-server >/dev/null
  # ANGLE over SwiftShader: with swiftshader_indirect the emulator itself stops while the keyboard
  # closes over some screens.
  nohup "$EMULATOR" -avd "$AVD" -port "$PORT" -no-window -no-audio -no-snapshot -no-boot-anim \
    -accel on -gpu "${FONDATION_EMULATOR_GPU:-swangle_indirect}" -wipe-data >"$LOG" 2>&1 &
  echo $! >"$PIDFILE"
  deadline=$((SECONDS + BOOT_TIMEOUT_S))
  until [ "$("$ADB" -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ]; do
    if ! running; then
      echo "emulator.sh: the emulator exited during boot, see $LOG" >&2
      exit 1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "emulator.sh: no boot after ${BOOT_TIMEOUT_S}s, see $LOG" >&2
      exit 1
    fi
    sleep 2
  done
  # Animations off: the UI tests wait on content, not on transitions.
  for s in window_animation_scale transition_animation_scale animator_duration_scale; do
    "$ADB" -s "$SERIAL" shell settings put global "$s" 0
  done
  # On a busy machine a system app may stop answering: its dialog would cover the app under test.
  "$ADB" -s "$SERIAL" shell settings put global hide_error_dialogs 1
  "$ADB" -s "$SERIAL" shell input keyevent 82 >/dev/null 2>&1 || true
  echo "emulator ready ($SERIAL)"
  ;;
stop)
  "$ADB" -s "$SERIAL" emu kill >/dev/null 2>&1 || true
  if [ -f "$PIDFILE" ]; then
    pid=$(cat "$PIDFILE")
    for _ in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
    if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid" 2>/dev/null || true; fi
    rm -f "$PIDFILE"
  fi
  echo "emulator stopped ($SERIAL)"
  ;;
status)
  "$ADB" devices
  if running; then echo "running ($SERIAL, pid $(cat "$PIDFILE"))"; else echo "not running"; fi
  ;;
*)
  echo "usage: $0 start|stop|status" >&2
  exit 2
  ;;
esac
