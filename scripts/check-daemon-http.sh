#!/usr/bin/env bash
# Fails when Swift code calls URLSession.shared outside scripts/daemon-http-allowlist.txt (audit
# ARC3). Requests to a Fondation daemon must go through DaemonClient.shared (FondationHTTP) or the
# store's daemonData(for:), so they carry the daemon's token (API token on this Mac, client token
# of a paired device), the shared timeout and the 401 retry. URLSession.shared sends none of it,
# and the daemon refuses a request without a token, loopback included (audit SEC1).
#
# Scans apple/Apps/*/{Sources,Shared,Widgets} and apple/Packages/FondationKit/Sources. Comment
# lines are ignored. Each allowlisted file may hold at most the number of uses it lists.
#
#   scripts/check-daemon-http.sh                   # the whole tree
#   scripts/check-daemon-http.sh --tree DIR        # another copy of the tree (pre-commit mirror)
#   scripts/check-daemon-http.sh [--tree DIR] F... # only these files (paths from the root)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${1:-}" = "--tree" ]; then
  ROOT="$(cd "$2" && pwd)"
  shift 2
fi
ALLOW="$ROOT/scripts/daemon-http-allowlist.txt"
[ -f "$ALLOW" ] || ALLOW="$(cd "$(dirname "$0")" && pwd)/daemon-http-allowlist.txt"
cd "$ROOT"

targets=()
if [ "$#" -gt 0 ]; then
  for f in "$@"; do
    case "$f" in
      apple/Apps/*/Sources/*.swift | apple/Apps/*/Shared/*.swift | apple/Apps/*/Widgets/*.swift | apple/Packages/FondationKit/Sources/*.swift)
        [ -f "$f" ] && targets+=("$f") ;;
    esac
  done
  if [ "${#targets[@]}" -eq 0 ]; then
    echo "check-daemon-http: ok (no Swift file in scope)"
    exit 0
  fi
else
  for d in apple/Apps/*/Sources apple/Apps/*/Shared apple/Apps/*/Widgets apple/Packages/FondationKit/Sources; do
    [ -d "$d" ] && targets+=("$d")
  done
fi

# path<TAB>count of non-comment lines that use URLSession.shared
found=$(grep -rn --include='*.swift' 'URLSession\.shared' "${targets[@]}" /dev/null \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' \
  | cut -d: -f1 | sort | uniq -c | awk '{print $2 "\t" $1}' || true)

fail=0
while IFS=$'\t' read -r path count; do
  [ -n "$path" ] || continue
  allowed=$(awk -v p="$path" '$1 == p { print $2 }' "$ALLOW")
  if [ -z "$allowed" ]; then
    echo "check-daemon-http: $path uses URLSession.shared ($count). Use DaemonClient.shared for the daemon, or list the external host in scripts/daemon-http-allowlist.txt." >&2
    grep -n 'URLSession\.shared' "$path" | grep -vE '^[0-9]+:[[:space:]]*//' | sed "s|^|  $path:|" >&2
    fail=1
  elif [ "$count" -gt "$allowed" ]; then
    echo "check-daemon-http: $path uses URLSession.shared $count times, the allowlist allows $allowed." >&2
    fail=1
  fi
done <<< "$found"

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "check-daemon-http: ok ($(printf '%s\n' "$found" | grep -c . || true) allowlisted files)"
