#!/usr/bin/env bash
# Checks that the core crates link no extension crate (perf-budgets.toml, [core]
# forbidden_crates). Core = fondation-runtime, fondation-store, fondation-orchestrator,
# fondation-protocol. fondationd and fondation-remote (the assembly) may link bundled
# extensions. Without --strict it reports and exits 0; with --strict (CI, since plan task
# 1.10) a forbidden crate in the core tree exits 1.
set -euo pipefail
cd "$(dirname "$0")/.."

strict=0
[ "${1:-}" = "--strict" ] && strict=1

# `forbidden_crates = ["a", "b"]` on one line under [core].
# A read loop, not mapfile: macOS ships bash 3.2.
forbidden=()
while IFS= read -r crate; do
  forbidden+=("$crate")
done < <(
  awk '/^\[/{core=($0=="[core]")} core && /^forbidden_crates/' perf-budgets.toml |
    grep -o '"[^"]*"' | tr -d '"'
)
if [ "${#forbidden[@]}" -eq 0 ]; then
  echo "check-core-deps: no [core] forbidden_crates in perf-budgets.toml" >&2
  exit 2
fi

status=0
for core in fondation-runtime fondation-store fondation-orchestrator fondation-protocol; do
  linked=$(cargo tree -p "$core" -e normal,build --prefix none --locked | awk '{print $1}' | sort -u)
  found=()
  for crate in "${forbidden[@]}"; do
    if grep -qx "$crate" <<<"$linked"; then
      found+=("$crate")
    fi
  done
  if [ "${#found[@]}" -gt 0 ]; then
    echo "check-core-deps: $core links extension crate(s): ${found[*]}"
    status=1
  fi
done

if [ "$status" -eq 0 ]; then
  echo "check-core-deps: the core links no extension crate."
  exit 0
fi
if [ "$strict" -eq 1 ]; then
  exit 1
fi
echo "check-core-deps: report only (pass --strict to fail)."
