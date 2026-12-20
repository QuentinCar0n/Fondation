#!/usr/bin/env bash
# Fails when Swift code draws a raw prominent button (`.buttonStyle(.borderedProminent)` or
# `.buttonStyle(.glassProminent)`) outside scripts/accent-buttons-allowlist.txt. A raw prominent
# button fills with the accent and lets the system pick a white label, which is below WCAG AA on
# the light accents (dark-mode indigo #8EA5FD: 2.3:1, the Claude coral). Use the shared style
# instead: fAccentProminentButton() (label on FStyle.onAccent), or fProminentButton(fill:) for a
# fixed non-accent colour (label picked by contrast).
#
# Scans apple/Apps/*/{Sources,Shared,Widgets} and apple/Packages/FondationKit/Sources. Comment
# lines are ignored. Each allowlisted file may hold at most the number of uses it lists.
#
#   scripts/check-accent-buttons.sh                   # the whole tree
#   scripts/check-accent-buttons.sh --tree DIR        # another copy of the tree (pre-commit mirror)
#   scripts/check-accent-buttons.sh [--tree DIR] F... # only these files (paths from the root)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${1:-}" = "--tree" ]; then
  ROOT="$(cd "$2" && pwd)"
  shift 2
fi
ALLOW="$ROOT/scripts/accent-buttons-allowlist.txt"
[ -f "$ALLOW" ] || ALLOW="$(cd "$(dirname "$0")" && pwd)/accent-buttons-allowlist.txt"
cd "$ROOT"

PATTERN='buttonStyle\(\.(borderedProminent|glassProminent)\)'

targets=()
if [ "$#" -gt 0 ]; then
  for f in "$@"; do
    case "$f" in
      apple/Apps/*/Sources/*.swift | apple/Apps/*/Shared/*.swift | apple/Apps/*/Widgets/*.swift | apple/Packages/FondationKit/Sources/*.swift)
        [ -f "$f" ] && targets+=("$f") ;;
    esac
  done
  if [ "${#targets[@]}" -eq 0 ]; then
    echo "check-accent-buttons: ok (no Swift file in scope)"
    exit 0
  fi
else
  for d in apple/Apps/*/Sources apple/Apps/*/Shared apple/Apps/*/Widgets apple/Packages/FondationKit/Sources; do
    [ -d "$d" ] && targets+=("$d")
  done
fi

# path<TAB>count of non-comment lines with a raw prominent button style
found=$(grep -rnE --include='*.swift' "$PATTERN" "${targets[@]}" /dev/null \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' \
  | cut -d: -f1 | sort | uniq -c | awk '{print $2 "\t" $1}' || true)

fail=0
while IFS=$'\t' read -r path count; do
  [ -n "$path" ] || continue
  allowed=$(awk -v p="$path" '$1 == p { print $2 }' "$ALLOW")
  if [ -z "$allowed" ]; then
    echo "check-accent-buttons: $path draws a raw prominent button ($count). Use fAccentProminentButton() or fProminentButton(fill:), so the label stays readable on the fill." >&2
    grep -nE "$PATTERN" "$path" | grep -vE '^[0-9]+:[[:space:]]*//' | sed "s|^|  $path:|" >&2
    fail=1
  elif [ "$count" -gt "$allowed" ]; then
    echo "check-accent-buttons: $path draws $count raw prominent buttons, the allowlist allows $allowed." >&2
    fail=1
  fi
done <<< "$found"

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "check-accent-buttons: ok ($(printf '%s\n' "$found" | grep -c . || true) allowlisted files)"
