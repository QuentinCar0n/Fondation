#!/usr/bin/env bash
# Compose tests on the emulator, as a phone then as a tablet, and their screenshots.
#   shots.sh <folder of the pictures> [test class or class#method ...]
# Only one agent at a time may use the emulator: the script waits for ~/sdd/emulator.lock.
set -euo pipefail
out=${1:?usage: shots.sh <folder> [class ...]}
shift
classes=${*:-app.fondation.android.ui.ShellTest app.fondation.android.ui.LinksTest app.fondation.android.gallery.GalleryShots}
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SDK="${ANDROID_HOME:-$HOME/Android/Sdk}"
adb="$SDK/platform-tools/adb -s emulator-${FONDATION_EMULATOR_PORT:-5554}"
apk="$repo/android/app/build/outputs/apk"
mkdir -p "$out" "$HOME/sdd"
exec 9>"$HOME/sdd/emulator.lock"
flock 9
# The emulator must not keep the lock after this script.
trap '"$repo/scripts/android/emulator.sh" stop 9>&-' EXIT
"$repo/scripts/android/emulator.sh" start 9>&-
$adb install -r -g -t "$apk/debug/app-debug.apk" >/dev/null
$adb install -r -g -t "$apk/androidTest/debug/app-debug-androidTest.apk" >/dev/null
# The first minute after a boot is busy with the system's own work: tests that wait for the focus
# of a window would run out of time.
$adb shell cmd package compile -m speed -f app.fondation.android >/dev/null
sleep 45
$adb shell am broadcast -a android.intent.action.CLOSE_SYSTEM_DIALOGS >/dev/null
status=0
run() {
  $adb shell wm size "$2"
  $adb shell wm density "$3"
  sleep 3
  local log="$out/$1.log"
  $adb logcat -c
  $adb shell am instrument -w -e class "$(echo "$classes" | tr ' ' ',')" \
    app.fondation.android.test/androidx.test.runner.AndroidJUnitRunner | tee "$log"
  grep -q '^OK (' "$log" || { status=1; $adb logcat -d -t 2000 >"$out/$1.logcat"; }
}
run phone 1080x2340 420
run tablet 2560x1600 320
$adb pull /sdcard/Android/data/app.fondation.android/files/shots/. "$out" >/dev/null
exit $status
