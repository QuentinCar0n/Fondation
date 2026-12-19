#!/usr/bin/env bash
# Rewrites version and sha256 of the Homebrew formula and cask from a release's SHA256SUMS.
#   scripts/release/update-homebrew.sh 0.2.0 path/to/SHA256SUMS
# Then copy packaging/homebrew/{Formula,Casks}/fondation.rb to the tap repository.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
V="${1:?version}"; V="${V#v}"
SUMS="${2:?SHA256SUMS file}"
sum() { awk -v f="$1" '$2 == f || $2 == "*"f {print $1}' "$SUMS"; }
F="$ROOT/packaging/homebrew/Formula/fondation.rb"
C="$ROOT/packaging/homebrew/Casks/fondation.rb"
python3 - "$F" "$C" "$V" "$(sum fondationd-macos-universal.tar.gz)" "$(sum fondationd-linux-x86_64.tar.gz)" \
  "$(sum fondationd-linux-aarch64.tar.gz)" "$(sum "Fondation-$V.dmg")" <<'PY'
import re, sys
f, c, v, mac, lx, la, dmg = sys.argv[1:]
def put(text, asset, digest):
    if not digest:
        return text
    pat = re.compile(r'(url "[^"]*' + re.escape(asset) + r'"\n\s*sha256 ")[0-9a-f]{64}(")')
    return pat.sub(lambda m: m.group(1) + digest + m.group(2), text)
s = open(f).read()
s = re.sub(r'version "[^"]*"', f'version "{v}"', s, count=1)
s = put(s, "fondationd-macos-universal.tar.gz", mac)
s = put(s, "fondationd-linux-x86_64.tar.gz", lx)
s = put(s, "fondationd-linux-aarch64.tar.gz", la)
open(f, "w").write(s)
s = open(c).read()
s = re.sub(r'version "[^"]*"', f'version "{v}"', s, count=1)
if dmg:
    s = re.sub(r'sha256 "[0-9a-f]{64}"', f'sha256 "{dmg}"', s, count=1)
open(c, "w").write(s)
PY
echo "updated $F and $C for $V"
