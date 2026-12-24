#!/usr/bin/env bash
# Speed of the thread of the Android app on the emulator: a release build, compiled ahead of time,
# with the release core. The figures are the lines "ThreadSpeed" of the log.
#   speed.sh <file for the figures>
# Only one agent at a time may use the emulator: the script waits for ~/sdd/emulator.lock.
set -euo pipefail
out=${1:?usage: speed.sh <file>}
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SDK="${ANDROID_HOME:-$HOME/Android/Sdk}"
adb="$SDK/platform-tools/adb -s emulator-${FONDATION_EMULATOR_PORT:-5554}"
lib=android/core-bindings/src/main/jniLibs/x86_64/libfondation_client_core.so
cd "$repo"
release=$(mktemp -d)
kept=$(mktemp)
cargo ndk -t x86_64 -o "$release" build --locked --release -p fondation-client-core
cp "$lib" "$kept"
trap 'cp "$kept" "$lib"; rm -rf "$release" "$kept"' EXIT
cp "$release/x86_64/$(basename "$lib")" "$lib"
(cd android && ./gradlew -Pspeed :app:assembleRelease :app:assembleReleaseAndroidTest -q --max-workers=3)
apk=android/app/build/outputs/apk
exec 9>"$HOME/sdd/emulator.lock"
flock 9
trap 'scripts/android/emulator.sh stop 9>&-; cp "$kept" "$lib"; rm -rf "$release" "$kept"' EXIT
scripts/android/emulator.sh start 9>&-
$adb uninstall app.fondation.android >/dev/null 2>&1 || true
$adb install -r -g -t "$apk/release/app-release.apk" >/dev/null
$adb install -r -g -t "$apk/androidTest/release/app-release-androidTest.apk" >/dev/null
$adb shell cmd package compile -m speed -f app.fondation.android >/dev/null
sleep 45
$adb logcat -c
$adb shell am instrument -w -e class app.fondation.android.ui.ThreadSpeedTest \
  app.fondation.android.test/androidx.test.runner.AndroidJUnitRunner
$adb logcat -d -s ThreadSpeed:I | grep "ThreadSpeed" | tee "$out"
$adb uninstall app.fondation.android >/dev/null 2>&1 || true
