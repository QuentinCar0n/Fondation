#!/usr/bin/env bash
# Minimal headless emulator control: emulator.sh start|stop|status
set -euo pipefail
SDK="${ANDROID_HOME:-$HOME/Android/Sdk}"
AVD="fondation-api34-x86_64"
IMAGE="system-images;android-34;google_apis;x86_64"
ADB="$SDK/platform-tools/adb"

case "${1:-}" in
start)
  if ! "$SDK/emulator/emulator" -list-avds | grep -qx "$AVD"; then
    echo no | "$SDK/cmdline-tools/latest/bin/avdmanager" create avd -n "$AVD" -k "$IMAGE" -d pixel_6 --force
  fi
  nohup "$SDK/emulator/emulator" -avd "$AVD" -no-window -no-audio -no-snapshot -no-boot-anim \
    -gpu swiftshader_indirect >/tmp/fondation-emulator.log 2>&1 &
  "$ADB" wait-for-device
  until [ "$("$ADB" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ]; do sleep 2; done
  echo "emulator ready"
  ;;
stop)
  "$ADB" emu kill || true
  ;;
status)
  "$ADB" devices
  ;;
*)
  echo "usage: $0 start|stop|status" >&2
  exit 2
  ;;
esac
