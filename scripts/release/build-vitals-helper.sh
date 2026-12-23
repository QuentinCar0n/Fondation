#!/usr/bin/env bash
# Builds fondation-vitals (apple/Tools/FondationVitals), the program of the Vitals extension:
# Release, universal (arm64 + x86_64).
#   scripts/release/build-vitals-helper.sh [--host-arch]
# Prints the path of the binary on stdout (build logs go to stderr). Embed it in Fondation.app with
#   scripts/release/build-mac-app.sh --vitals-helper PATH
# (FONDATION_EMBED_VITALS_HELPER, see xcode-stamp-info.sh); sign-mac-app.sh then signs it. For a
# development daemon, copy it next to target/debug/fondationd.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ARCHS=(--arch arm64 --arch x86_64)
while [ $# -gt 0 ]; do
  case "$1" in
    --host-arch) ARCHS=(--arch "$(uname -m)"); shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
cd "$ROOT/apple/Tools/FondationVitals"
swift build -c release --product fondation-vitals "${ARCHS[@]}" >&2
BIN="$(swift build -c release --product fondation-vitals "${ARCHS[@]}" --show-bin-path)/fondation-vitals"
[ -x "$BIN" ] || { echo "build failed: $BIN missing" >&2; exit 1; }
echo "built $BIN ($(lipo -archs "$BIN"))" >&2
echo "$BIN"
