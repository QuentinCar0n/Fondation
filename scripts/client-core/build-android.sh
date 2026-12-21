#!/usr/bin/env bash
# Builds libfondation_client_core.so for arm64-v8a and x86_64 into the :core-bindings jniLibs
# directory, then generates the Kotlin bindings next to it.
#   build-android.sh [debug|release]   (default debug)
# Needs cargo-ndk and the Android NDK (ANDROID_NDK_HOME), and the two Rust Android targets.
set -euo pipefail

profile=${1:-debug}
case "$profile" in debug | release) ;; *)
  echo "usage: $0 [debug|release]" >&2
  exit 2
  ;;
esac

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo"

flags=()
[ "$profile" = release ] && flags+=(--release)
cargo ndk -t arm64-v8a -t x86_64 -o android/core-bindings/src/main/jniLibs \
  build --locked -p fondation-client-core ${flags[@]+"${flags[@]}"}

# The host library (not the Android ones) is what the bindings are read from.
PROFILE=$profile scripts/client-core/gen-bindings.sh kotlin android/core-bindings/src/main/kotlin
