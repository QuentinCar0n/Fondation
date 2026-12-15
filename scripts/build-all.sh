#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "==> 1/5 Rust workspace tests"
cargo test --workspace

echo "==> 2/5 Release fondationd daemon"
cargo build --release -p fondationd

echo "==> 3/5 UniFFI FondationClientCore.xcframework (macOS + iOS + iOS Sim)"
bash "$ROOT/scripts/build-xcframework.sh"

echo "==> 4/5 FondationMac.app (macOS arm64) + embedded fondationd helper"
(
  cd "$ROOT/apple/Apps/FondationMac"
  xcodegen generate
  xcodebuild -project FondationMac.xcodeproj -scheme FondationMac -destination 'platform=macOS,arch=arm64' -configuration Debug build
  APP_DIR=$(xcodebuild -project FondationMac.xcodeproj -scheme FondationMac -destination 'platform=macOS,arch=arm64' -configuration Debug -showBuildSettings | awk -F' = ' '/TARGET_BUILD_DIR/{print $2; exit}')
  if [ -d "$APP_DIR/FondationMac.app" ]; then
    mkdir -p "$APP_DIR/FondationMac.app/Contents/Helpers"
    # rm first: an in-place copy over a binary that already ran gets killed as "Code Signature Invalid".
    rm -f "$APP_DIR/FondationMac.app/Contents/Helpers/fondationd"
    cp "$ROOT/target/release/fondationd" "$APP_DIR/FondationMac.app/Contents/Helpers/fondationd"
    echo "Embedded fondationd into $APP_DIR/FondationMac.app/Contents/Helpers/fondationd"
  fi
)

echo "==> 5/5 FondationMobile.app (iOS / iPadOS Simulator)"
(
  cd "$ROOT/apple/Apps/FondationMobile"
  xcodegen generate
  xcodebuild -project FondationMobile.xcodeproj -scheme FondationMobile -destination 'generic/platform=iOS Simulator' -configuration Debug build
)

echo "==> All Fondation targets built successfully!"
