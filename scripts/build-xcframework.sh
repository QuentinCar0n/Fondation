#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

export IPHONEOS_DEPLOYMENT_TARGET=18.0
export MACOSX_DEPLOYMENT_TARGET=15.0

echo "==> Building fondation-client-core for macOS arm64 & iOS Simulator arm64"
cargo build --release -p fondation-client-core --target aarch64-apple-darwin
cargo build --release -p fondation-client-core --target aarch64-apple-ios-sim
cargo build --release -p fondation-client-core --target aarch64-apple-ios

echo "==> Packaging FondationClientCore.xcframework"
OUT="$ROOT/apple/Packages/FondationClientCoreFFI"
mkdir -p "$OUT/Headers"
rm -rf "$OUT/FondationClientCore.xcframework"

cat > "$OUT/Headers/module.modulemap" <<'EOF'
module FondationClientCoreFFI {
    header "fondation_client_coreFFI.h"
    export *
}
EOF
touch "$OUT/Headers/fondation_client_coreFFI.h"

xcodebuild -create-xcframework \
  -library "$ROOT/target/aarch64-apple-darwin/release/libfondation_client_core.a" -headers "$OUT/Headers" \
  -library "$ROOT/target/aarch64-apple-ios/release/libfondation_client_core.a" -headers "$OUT/Headers" \
  -library "$ROOT/target/aarch64-apple-ios-sim/release/libfondation_client_core.a" -headers "$OUT/Headers" \
  -output "$OUT/FondationClientCore.xcframework"

echo "==> Done: $OUT/FondationClientCore.xcframework"
