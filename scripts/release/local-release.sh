#!/usr/bin/env bash
# Local rehearsal of the release pipeline, nothing published:
#   scripts/release/local-release.sh [--work DIR] [--universal] [--skip-app] [--update-test] [--port N]
#
# 1. generates a throwaway Ed25519 key (never the real one) in WORK/keys;
# 2. builds fondationd (host arch, or universal) with that public key embedded;
# 3. builds Fondation.app (Release) with fondationd in Contents/Helpers, signs it (ad hoc, or
#    MAC_SIGN_IDENTITY), packs a DMG (not notarized);
# 4. writes the signed fondationd manifest, the EdDSA-signed Sparkle appcast and SHA256SUMS;
# 5. serves WORK/dist on 127.0.0.1:PORT and runs `fondationd update --check` against it, and
#    against the file:// URL;
# 6. with --update-test: builds an older fondationd (VERSION-old), updates it from the local
#    server, checks that a tampered binary is refused, then rolls back.
#
# Build output goes to CARGO_TARGET_DIR (default target/local-release) so the throwaway key never
# lands in the regular target/ directory.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$ROOT/build/local-release"
UNIVERSAL=0 SKIP_APP=0 UPDATE_TEST=0 PORT="${LOCAL_RELEASE_PORT:-28480}"
while [ $# -gt 0 ]; do
  case "$1" in
    --work) WORK="$2"; shift 2 ;;
    --universal) UNIVERSAL=1; shift ;;
    --skip-app) SKIP_APP=1; shift ;;
    --update-test) UPDATE_TEST=1; shift ;;
    --port) PORT="$2"; shift 2 ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
case "$PORT" in 7433|3999|4021) echo "port $PORT is reserved" >&2; exit 2 ;; esac

cd "$ROOT"
VERSION="$(tr -d '[:space:]' < VERSION)"
# shellcheck source=scripts/release/version-lib.sh
. scripts/release/version-lib.sh
BUILD="$(build_number "$VERSION")"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/target/local-release}"
export FONDATION_GIT_COMMIT="${FONDATION_GIT_COMMIT:-$(git rev-parse --short=12 HEAD 2>/dev/null || echo local)}"
rm -rf "$WORK"
mkdir -p "$WORK/keys" "$WORK/dist" "$WORK/bin"
DIST="$WORK/dist"
step() { printf '\n==> %s\n' "$*"; }

step "release tool"
cargo build --release --quiet -p fondation-update --bin fondation-release
REL="$CARGO_TARGET_DIR/release/fondation-release"

step "throwaway signing key (test only)"
"$REL" keygen --out-dir "$WORK/keys" >/dev/null
FONDATION_UPDATE_PUBKEY="$(cat "$WORK/keys/update-public-key.txt")"
export FONDATION_UPDATE_PUBKEY
KEY_FILE="$WORK/keys/update-signing-key"
echo "public key $FONDATION_UPDATE_PUBKEY (private key in $KEY_FILE, not shown)"

step "fondationd $VERSION"
if [ "$UNIVERSAL" = 1 ]; then
  scripts/release/build-daemon.sh macos-universal "$WORK/bin"
  DAEMON_NAME=fondationd-macos-universal
else
  scripts/release/build-daemon.sh macos-host "$WORK/bin"
  DAEMON_NAME="fondationd-macos-$(uname -m | sed 's/arm64/aarch64/')"
fi
cp "$WORK/bin/$DAEMON_NAME" "$WORK/bin/$DAEMON_NAME.tar.gz" "$DIST/"

ARTIFACTS=()
if [ "$UNIVERSAL" = 1 ]; then
  ARTIFACTS+=(--artifact "aarch64-macos=$DIST/$DAEMON_NAME" --artifact "x86_64-macos=$DIST/$DAEMON_NAME")
else
  ARTIFACTS+=(--artifact "$(uname -m | sed 's/arm64/aarch64/')-macos=$DIST/$DAEMON_NAME")
fi

if [ "$SKIP_APP" = 0 ]; then
  step "Fondation.app (Release) with embedded fondationd"
  export FONDATION_APPCAST_URL="http://127.0.0.1:$PORT/appcast.xml"
  APP_ARCH=(--host-arch)
  [ "$UNIVERSAL" = 1 ] && APP_ARCH=()
  VITALS_HELPER="$(scripts/release/build-vitals-helper.sh ${APP_ARCH[@]+"${APP_ARCH[@]}"})"
  scripts/release/build-mac-app.sh --daemon "$WORK/bin/$DAEMON_NAME" --out "$WORK/app" \
    --vitals-helper "$VITALS_HELPER" \
    --derived-data "$WORK/DerivedData" ${APP_ARCH[@]+"${APP_ARCH[@]}"}
  step "sign app"
  scripts/release/sign-mac-app.sh "$WORK/app/Fondation.app"
  step "DMG (not notarized)"
  scripts/release/make-dmg.sh "$WORK/app/Fondation.app" "$DIST/Fondation-$VERSION.dmg"
  step "Sparkle appcast (EdDSA)"
  "$REL" appcast --key-file "$KEY_FILE" --version "$VERSION" --build "$BUILD" \
    --archive "$DIST/Fondation-$VERSION.dmg" --url "http://127.0.0.1:$PORT/Fondation-$VERSION.dmg" \
    --out "$DIST/appcast.xml"
fi

step "signed fondationd manifest"
"$REL" manifest --key-file "$KEY_FILE" --version "$VERSION" --channel stable "${ARTIFACTS[@]}" --out-dir "$DIST"
"$REL" verify-manifest --pubkey "$FONDATION_UPDATE_PUBKEY" --manifest "$DIST/fondationd-manifest.json"

step "SHA256SUMS"
(cd "$DIST" && shasum -a 256 -- * | grep -v ' SHA256SUMS$' > SHA256SUMS && shasum -a 256 -c SHA256SUMS)

step "serve $DIST on 127.0.0.1:$PORT"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$DIST" >"$WORK/http.log" 2>&1 &
HTTP_PID=$!
trap 'kill "$HTTP_PID" 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do curl -fsS "http://127.0.0.1:$PORT/SHA256SUMS" >/dev/null 2>&1 && break; sleep 0.1; done
BASE="http://127.0.0.1:$PORT"
NEW="$DIST/$DAEMON_NAME"

step "fondationd update --check (HTTP)"
"$NEW" update --check --manifest-url "$BASE/fondationd-manifest.json"
step "fondationd update --check (file://)"
"$NEW" update --check --manifest-url "file://$DIST/fondationd-manifest.json"

if [ "$UPDATE_TEST" = 1 ]; then
  step "update test: older fondationd ($VERSION-old)"
  FONDATION_BUILD_VERSION="$VERSION-old" cargo build --release --quiet -p fondationd
  mkdir -p "$WORK/install"
  OLD="$WORK/install/fondationd"
  cp "$CARGO_TARGET_DIR/release/fondationd" "$OLD"
  "$OLD" --version
  "$OLD" update --check --manifest-url "$BASE/fondationd-manifest.json"

  step "update test: tampered binary is refused"
  mkdir -p "$WORK/tampered"
  cp "$DIST"/fondationd-manifest.json* "$WORK/tampered/"
  { cat "$NEW"; printf 'tampered'; } > "$WORK/tampered/$DAEMON_NAME"
  if "$OLD" update --manifest-url "file://$WORK/tampered/fondationd-manifest.json"; then
    echo "FAIL: tampered binary was installed" >&2; exit 1
  fi
  "$OLD" --version

  step "update test: forged manifest is refused"
  sed 's/"version": "[^"]*"/"version": "99.0.0"/' "$DIST/fondationd-manifest.json" > "$WORK/tampered/fondationd-manifest.json"
  if "$OLD" update --manifest-url "file://$WORK/tampered/fondationd-manifest.json"; then
    echo "FAIL: forged manifest was accepted" >&2; exit 1
  fi

  step "update test: install from the local server"
  "$OLD" update --manifest-url "$BASE/fondationd-manifest.json"
  "$OLD" --version
  "$OLD" update --check --manifest-url "$BASE/fondationd-manifest.json"

  step "update test: rollback"
  "$OLD" update --rollback
  "$OLD" --version
fi

step "artifacts"
ls -l "$DIST"
echo
echo "Local release rehearsal OK ($VERSION, build $BUILD). Nothing was published."
