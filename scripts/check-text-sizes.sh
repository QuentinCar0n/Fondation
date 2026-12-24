#!/usr/bin/env bash
# Fails when Swift code writes a text size that never grows: `.system(size: 13)`. A person who sets
# a larger text (Dynamic Type on the iPhone and iPad, Settings > Appearance > Text size on the Mac)
# would not get it. Use FondationKit's TextFont.swift instead:
#
#   .textFont(13, weight: .medium)   text, and symbols next to text
#   .glyphFont(13)                   a symbol or initials in a box of a fixed size
#   @TextSize var size = 13          a size used by a computation or an attributed string
#   .textFont(.style(.body))         a system text style, which stays at one size on the Mac
#
# It also refuses a system text style (`.font(.body)`) in the Mac pages listed in `styled` below. One
# line of TrendChart.swift passes: a chart axis label takes a Font, not a view modifier.
#
# Scans apple/Apps/*/{Sources,Shared,Widgets,NotificationContent} and FondationKit's sources. Comment
# lines are ignored. Each file of scripts/text-sizes-allowlist.txt may hold at most the number of
# uses it lists. A size computed from a box or from @TextSize is not a fixed size and passes.
#
#   scripts/check-text-sizes.sh                   # the whole tree
#   scripts/check-text-sizes.sh --tree DIR        # another copy of the tree (pre-commit mirror)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${1:-}" = "--tree" ]; then
  ROOT="$(cd "$2" && pwd)"
  shift 2
fi
ALLOW="$ROOT/scripts/text-sizes-allowlist.txt"
[ -f "$ALLOW" ] || ALLOW="$(cd "$(dirname "$0")" && pwd)/text-sizes-allowlist.txt"
cd "$ROOT"

# A number right after `size:`, or a choice between two numbers (`size: large ? 15 : 13`).
PATTERN='system\(size: *([0-9]|[A-Za-z_.]+( == [A-Za-z_.]+)? \? *[0-9])'

targets=()
for d in apple/Apps/*/Sources apple/Apps/*/Shared apple/Apps/*/Widgets apple/Apps/*/NotificationContent apple/Packages/FondationKit/Sources; do
  [ -d "$d" ] && targets+=("$d")
done

STYLE='\.font\((\.(largeTitle|title|title2|title3|headline|subheadline|body|callout|footnote|caption|caption2)([^A-Za-z0-9]|$)|\.system\(([a-zA-Z]+ \? )?\.)'
# The pages and windows of issue #21, where a system style was found on the Mac.
styled=(apple/Apps/FondationMac/Sources/{Bot*,WelcomeView,WelcomeConnectSection,WelcomeSetupChecklist}.swift
  apple/Packages/FondationKit/Sources/FondationKit/{Bot*,UsageLimitCard,NoticeInboxSheet}.swift
  apple/Packages/FondationKit/Sources/FondationKit/{DataVisuals,Health})
styles=$(grep -rnE --include='*.swift' "$STYLE" "${styled[@]}" /dev/null 2>/dev/null \
  | grep -vE 'TrendChart\.swift:[0-9]+: +\.font\(\.system\(\.caption2\)\.monospacedDigit\(\)\)$' \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true)
if [ -n "$styles" ]; then
  echo "check-text-sizes: these texts ignore the Text size setting of the Mac. Use .textFont(.style(.body))." >&2
  echo "$styles" >&2
  exit 1
fi

# path<TAB>count of non-comment lines with a fixed size
found=$(grep -rnE --include='*.swift' "$PATTERN" "${targets[@]}" /dev/null \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' \
  | cut -d: -f1 | sort | uniq -c | awk '{print $2 "\t" $1}' || true)

fail=0
while IFS=$'\t' read -r path count; do
  [ -n "$path" ] || continue
  allowed=$(awk -v p="$path" '$1 == p { print $2 }' "$ALLOW")
  if [ "$count" -gt "${allowed:-0}" ]; then
    echo "check-text-sizes: $path has $count fixed text sizes, ${allowed:-0} allowed. Use .textFont(...) or .glyphFont(...), so the text grows with the person's setting." >&2
    grep -nE "$PATTERN" "$path" | grep -vE '^[0-9]+:[[:space:]]*//' | sed "s|^|  $path:|" >&2
    fail=1
  fi
done <<< "$found"

[ "$fail" -eq 0 ] || exit 1
echo "check-text-sizes: ok ($(printf '%s\n' "$found" | grep -c . || true) allowlisted files)"
