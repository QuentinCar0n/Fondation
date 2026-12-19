#!/usr/bin/env bash
# Builds the dictation helper (apple/Tools/FondationSpeechHelper): `fondation-speech` plus
# whisper.framework, in apple/Tools/FondationSpeechHelper/.build/release. Embed it in the app with
# FONDATION_EMBED_SPEECH=<that dir> (see xcode-stamp-info.sh); fondationd finds it in Contents/Helpers.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT/apple/Tools/FondationSpeechHelper"
swift build -c release --arch arm64
echo "$ROOT/apple/Tools/FondationSpeechHelper/.build/release"
