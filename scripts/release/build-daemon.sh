#!/usr/bin/env bash
# Builds release fondationd binaries into an output directory.
#   scripts/release/build-daemon.sh macos-universal OUT_DIR   # arm64 + x86_64, lipo
#   scripts/release/build-daemon.sh macos-host OUT_DIR        # this Mac's architecture only
#   scripts/release/build-daemon.sh linux OUT_DIR             # this Linux machine's architecture
#   scripts/release/build-daemon.sh windows OUT_DIR           # x86_64-pc-windows-msvc (Git Bash)
# Produces OUT_DIR/fondationd-<platform> (raw binary used by self-update) and
# OUT_DIR/fondationd-<platform>.tar.gz (binary + LICENSE + NOTICE + README.md).
# windows produces only OUT_DIR/fondationd-x86_64-pc-windows-msvc.zip (fondationd.exe,
# fondationd-launcher.exe, LICENSE, NOTICE, README.md), which is also the self-update artifact.
# Honors FONDATION_UPDATE_PUBKEY, FONDATION_GIT_COMMIT, FONDATION_BUILD_VERSION, CARGO_TARGET_DIR.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
KIND="${1:?platform: macos-universal | macos-host | linux | windows}"
OUT="${2:?output directory}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/target}"
cd "$ROOT"

build() { cargo build --release --locked -p fondationd ${1:+--target "$1"}; }

case "$KIND" in
  macos-universal)
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
    build aarch64-apple-darwin
    build x86_64-apple-darwin
    NAME=fondationd-macos-universal
    lipo -create -output "$OUT/$NAME" \
      "$TARGET_DIR/aarch64-apple-darwin/release/fondationd" \
      "$TARGET_DIR/x86_64-apple-darwin/release/fondationd"
    lipo -info "$OUT/$NAME"
    ;;
  macos-host)
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
    build ""
    NAME="fondationd-macos-$(uname -m | sed 's/arm64/aarch64/')"
    cp "$TARGET_DIR/release/fondationd" "$OUT/$NAME"
    ;;
  linux)
    build ""
    NAME="fondationd-linux-$(uname -m | sed 's/arm64/aarch64/')"
    cp "$TARGET_DIR/release/fondationd" "$OUT/$NAME"
    ;;
  windows)
    # Static C runtime: a fresh Windows 10 may lack vcruntime140.dll. Only this build gets the
    # flag (with --target, build scripts and proc macros are left alone).
    TRIPLE=x86_64-pc-windows-msvc
    export RUSTFLAGS="${RUSTFLAGS:-} -C target-feature=+crt-static"
    cargo build --release --locked -p fondationd -p fondationd-launcher --target "$TRIPLE"
    REL="$TARGET_DIR/$TRIPLE/release"
    for exe in fondationd.exe fondationd-launcher.exe; do
      # The import table names its DLLs in plain ASCII: none may be the VC++ runtime.
      # A byte search, so it can only be too strict: the name may also be plain text.
      if grep -a -i -o -E '(vcruntime|msvcp)[0-9a-z_]*\.dll' "$REL/$exe" | sort -u | grep .; then
        echo "$exe: the name above was found in the file; it is an import of the VC++ runtime, or plain text in the binary (check with dumpbin /dependents)" >&2
        exit 1
      fi
    done
    "$REL/fondationd.exe" --version
    ZIP=fondationd-x86_64-pc-windows-msvc.zip
    STAGE="$(mktemp -d)"
    cp "$REL/fondationd.exe" "$REL/fondationd-launcher.exe" "$STAGE/"
    # The zip ships them like the tar.gz of the other systems: one missing stops the build.
    cp LICENSE NOTICE README.md "$STAGE/"
    rm -f "$OUT/$ZIP"
    # Windows' own bsdtar (zip is not on windows-latest): -a picks zip from the name. The
    # programs sit at the root of the archive, by their exact names.
    (cd "$STAGE" && /c/Windows/System32/tar.exe -a -c -f "$OUT/$ZIP" -- *)
    # What a user gets: the programs taken out of the zip run from another folder.
    CHECK="$(mktemp -d)"
    /c/Windows/System32/tar.exe -x -f "$OUT/$ZIP" -C "$CHECK"
    "$CHECK/fondationd.exe" --version
    for f in fondationd-launcher.exe LICENSE NOTICE README.md; do
      test -f "$CHECK/$f" || { echo "$f is missing from $ZIP" >&2; exit 1; }
    done
    rm -rf "$STAGE" "$CHECK"
    echo "built $OUT/$ZIP"
    exit 0
    ;;
  *) echo "unknown platform $KIND" >&2; exit 2 ;;
esac

chmod 755 "$OUT/$NAME"
"$OUT/$NAME" --version
STAGE="$(mktemp -d)"
cp "$OUT/$NAME" "$STAGE/fondationd"
cp LICENSE NOTICE README.md "$STAGE/" 2>/dev/null || true
tar -C "$STAGE" -czf "$OUT/$NAME.tar.gz" .
rm -rf "$STAGE"
echo "built $OUT/$NAME and $OUT/$NAME.tar.gz"
