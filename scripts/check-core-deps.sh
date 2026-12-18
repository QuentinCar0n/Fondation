#!/usr/bin/env bash
# Lists the extension crates that fondationd still links (perf-budgets.toml, [core]).
# Phase 0: informative, always exits 0. Phase 1 makes it blocking (pass --strict).
# Bots, GitHub and the other frontier features are not listed: they ship with the app.
set -euo pipefail
cd "$(dirname "$0")/.."

strict=0
[ "${1:-}" = "--strict" ] && strict=1

# `extension_crates = ["a", "b"]` on one line under [core].
# A read loop, not mapfile: macOS ships bash 3.2.
extensions=()
while IFS= read -r crate; do
  extensions+=("$crate")
done < <(
  awk '/^\[/{core=($0=="[core]")} core && /^extension_crates/' perf-budgets.toml |
    grep -o '"[^"]*"' | tr -d '"'
)
if [ "${#extensions[@]}" -eq 0 ]; then
  echo "check-core-deps: no [core] extension_crates in perf-budgets.toml" >&2
  exit 2
fi

linked=$(cargo tree -p fondationd -e normal --prefix none --locked | awk '{print $1}' | sort -u)
found=()
for crate in "${extensions[@]}"; do
  if grep -qx "$crate" <<<"$linked"; then
    found+=("$crate")
  fi
done

if [ "${#found[@]}" -eq 0 ]; then
  echo "check-core-deps: fondationd links no extension crate."
  exit 0
fi
echo "check-core-deps: fondationd still links ${#found[@]} extension crate(s): ${found[*]}"
if [ "$strict" -eq 1 ]; then
  exit 1
fi
echo "check-core-deps: informative in phase 0 (docs/superpowers/plans/2026-12-17-phase-0-garde-fous.md)."
