#!/usr/bin/env bash
# Generates the Ed25519 update signing key pair locally.
#   scripts/release/gen-update-key.sh [--out-dir DIR] [--install-public]
# - private key: DIR/update-signing-key (mode 0600, never printed); DIR defaults to
#   .release-keys/ at the repository root, which git ignores.
# - public key: printed, and written to DIR/update-public-key.txt. With --install-public it is
#   also written to packaging/update-public-key.txt (committed; builds embed it).
# The same key signs fondationd manifests and the Sparkle appcast. Store the private key as the
# GitHub secret UPDATE_SIGNING_KEY and in a password manager; losing it means users must
# reinstall by hand, leaking it lets anyone sign updates.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/.release-keys"
INSTALL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir) OUT="$2"; shift 2 ;;
    --install-public) INSTALL=1; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
if [ -e "$OUT/update-signing-key" ]; then
  echo "refusing to overwrite $OUT/update-signing-key" >&2
  exit 1
fi
case "$OUT" in
  "$ROOT"/*)
    rel="${OUT#"$ROOT"/}"
    if ! git -C "$ROOT" check-ignore -q "$rel/update-signing-key" 2>/dev/null; then
      echo "refusing: $rel is inside the repository but not ignored by git" >&2
      exit 1
    fi ;;
esac
umask 077
cargo run --quiet --release --manifest-path "$ROOT/Cargo.toml" -p fondation-update --bin fondation-release -- \
  keygen --out-dir "$OUT" >/dev/null
PUB="$(cat "$OUT/update-public-key.txt")"
echo "Private key : $OUT/update-signing-key (not shown)"
echo "Public key  : $PUB"
if [ "$INSTALL" = 1 ]; then
  { grep '^#' "$ROOT/packaging/update-public-key.txt" 2>/dev/null || true; echo "$PUB"; } > "$ROOT/packaging/update-public-key.txt.tmp"
  mv "$ROOT/packaging/update-public-key.txt.tmp" "$ROOT/packaging/update-public-key.txt"
  echo "Wrote packaging/update-public-key.txt"
fi
echo "Next: gh secret set UPDATE_SIGNING_KEY < \"$OUT/update-signing-key\""
