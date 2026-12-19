#!/usr/bin/env bash
# Fails when Cargo.toml or an Apple project disagrees with VERSION.
#   scripts/release/check-version.sh [--tag vX.Y.Z]
set -euo pipefail
# shellcheck source=scripts/release/version-lib.sh
. "$(dirname "$0")/version-lib.sh"
ROOT="$(repo_root)"
cd "$ROOT"

V="$(tr -d '[:space:]' < VERSION)"
fail=0
[[ "$V" =~ $SEMVER_RE ]] || { echo "VERSION '$V' is not semver"; fail=1; }
C="$(cargo_version "$ROOT")"
[ "$C" = "$V" ] || { echo "Cargo.toml workspace.package.version is '$C', VERSION is '$V'"; fail=1; }
for yml in "${APPLE_PROJECTS[@]}"; do
  m="$(yml_value "$yml" MARKETING_VERSION)"
  b="$(yml_value "$yml" CURRENT_PROJECT_VERSION)"
  [ "$m" = "$(marketing_version "$V")" ] || { echo "$yml MARKETING_VERSION is '$m'"; fail=1; }
  [ "$b" = "$(build_number "$V")" ] || { echo "$yml CURRENT_PROJECT_VERSION is '$b', expected $(build_number "$V")"; fail=1; }
done
if [ "${1:-}" = "--tag" ]; then
  T="${2#refs/tags/}"
  [ "${T#v}" = "$V" ] || { echo "tag '$T' does not match VERSION '$V'"; fail=1; }
fi
[ "$fail" = 0 ] && echo "version $V consistent (Apple $(marketing_version "$V") build $(build_number "$V"))"
exit "$fail"
