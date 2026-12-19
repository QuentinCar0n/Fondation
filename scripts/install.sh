#!/bin/sh
# Fondation installer for the fondationd daemon and CLI (macOS and Linux).
#   curl -fsSL https://github.com/QuentinCar0n/fondation/releases/latest/download/install.sh | sh
#   curl -fsSL .../install.sh | sh -s -- --version v0.2.0 --dir /usr/local/bin
# Downloads the archive for this platform and SHA256SUMS from the same GitHub Release, verifies
# the checksum, then installs fondationd into ~/.local/bin (or --dir / FONDATION_INSTALL_DIR).
# While the repository is private, set GITHUB_TOKEN (read access) for the downloads.
set -eu

REPO="${FONDATION_REPO:-QuentinCar0n/fondation}"
VERSION="latest"
DIR="${FONDATION_INSTALL_DIR:-$HOME/.local/bin}"
BASE_URL="${FONDATION_DOWNLOAD_BASE:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --dir) DIR="$2"; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0" 2>/dev/null || true; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

case "$(uname -s)" in
  Darwin) ASSET="fondationd-macos-universal.tar.gz" ;;
  Linux)
    case "$(uname -m)" in
      x86_64|amd64) ASSET="fondationd-linux-x86_64.tar.gz" ;;
      aarch64|arm64) ASSET="fondationd-linux-aarch64.tar.gz" ;;
      *) die "unsupported architecture $(uname -m)" ;;
    esac ;;
  *) die "unsupported system $(uname -s)" ;;
esac

if [ -z "$BASE_URL" ]; then
  if [ "$VERSION" = "latest" ]; then
    BASE_URL="https://github.com/$REPO/releases/latest/download"
  else
    case "$VERSION" in v*) ;; *) VERSION="v$VERSION" ;; esac
    BASE_URL="https://github.com/$REPO/releases/download/$VERSION"
  fi
fi

if command -v sha256sum >/dev/null 2>&1; then SHA="sha256sum"
elif command -v shasum >/dev/null 2>&1; then SHA="shasum -a 256"
else die "need sha256sum or shasum"; fi

fetch() { # url output
  if command -v curl >/dev/null 2>&1; then
    if [ -n "${GITHUB_TOKEN:-}" ]; then
      curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" -o "$2" "$1"
    else
      curl -fsSL -o "$2" "$1"
    fi
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$2" "$1"
  else
    die "need curl or wget"
  fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT INT TERM

say "Downloading $ASSET ($VERSION)"
fetch "$BASE_URL/$ASSET" "$TMP/$ASSET" || die "download failed: $BASE_URL/$ASSET"
fetch "$BASE_URL/SHA256SUMS" "$TMP/SHA256SUMS" || die "download failed: $BASE_URL/SHA256SUMS"

EXPECTED="$(awk -v f="$ASSET" '$2 == f || $2 == "*"f {print $1}' "$TMP/SHA256SUMS")"
[ -n "$EXPECTED" ] || die "$ASSET is not listed in SHA256SUMS"
ACTUAL="$(cd "$TMP" && $SHA "$ASSET" | awk '{print $1}')"
[ "$EXPECTED" = "$ACTUAL" ] || die "checksum mismatch for $ASSET (expected $EXPECTED, got $ACTUAL)"
say "Checksum OK"

tar -xzf "$TMP/$ASSET" -C "$TMP"
mkdir -p "$DIR"
install -m 0755 "$TMP/fondationd" "$DIR/fondationd.new"
mv -f "$DIR/fondationd.new" "$DIR/fondationd"
if [ "$(uname -s)" = "Darwin" ]; then
  xattr -d com.apple.quarantine "$DIR/fondationd" 2>/dev/null || true
fi
say "Installed $("$DIR/fondationd" --version) to $DIR/fondationd"

case ":$PATH:" in
  *":$DIR:"*) ;;
  *) say "Add $DIR to your PATH, for example: echo 'export PATH=\"$DIR:\$PATH\"' >> ~/.profile" ;;
esac
say "Start the daemon: fondationd up    Update later: fondationd update"
