#!/usr/bin/env bash
# Source files stay under LIMIT lines. Files already over it are listed in
# scripts/file-size-baseline.txt with their size: they may shrink, never grow.
# After splitting a big file, run with --update to lower the baseline.
# --tree DIR measures a copy of the tracked files (the pre-commit hook passes its mirror of the
# index, so unstaged edits of other sessions do not count).
set -euo pipefail
cd "$(dirname "$0")/.."
LIMIT=1500
BASELINE=$PWD/scripts/file-size-baseline.txt
TREE=
if [ "${1:-}" = "--tree" ]; then
  TREE=$2
  shift 2
fi

current() {
  if [ -n "$TREE" ]; then
    (cd "$TREE" && find . \( -name '*.rs' -o -name '*.swift' \) -type f -print0 | xargs -0 wc -l)
  else
    git ls-files -z -- '*.rs' '*.swift' | xargs -0 wc -l
  fi | awk -v l="$LIMIT" '$2 != "total" && $1 > l { sub(/^\.\//, "", $2); print $2, $1 }' | sort
}

if [ "${1:-}" = "--update" ]; then
  current > "$BASELINE"
  echo "Baseline updated: $(wc -l < "$BASELINE" | tr -d ' ') files over $LIMIT lines."
  exit 0
fi

fail=0
while read -r path lines; do
  allowed=$(awk -v p="$path" '$1 == p { print $2 }' "$BASELINE")
  if [ -z "$allowed" ]; then
    echo "error: $path has $lines lines (limit $LIMIT). Split it."
    fail=1
  elif [ "$lines" -gt "$allowed" ]; then
    echo "error: $path grew to $lines lines (baseline $allowed). Move code out instead."
    fail=1
  fi
done < <(current)
exit "$fail"
