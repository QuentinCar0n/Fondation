#!/usr/bin/env bash
# Sets the product version everywhere from one value.
#   scripts/release/bump-version.sh 0.2.0          # or 0.3.0-beta.1
# Writes VERSION, [workspace.package] version in Cargo.toml (and Cargo.lock), MARKETING_VERSION and
# CURRENT_PROJECT_VERSION of both Apple apps, and opens the CHANGELOG section. Nothing is
# committed or tagged: the script prints the git commands to run.
set -euo pipefail
# shellcheck source=scripts/release/version-lib.sh
. "$(dirname "$0")/version-lib.sh"
ROOT="$(repo_root)"
cd "$ROOT"

NEW="${1:-}"
NEW="${NEW#v}"
if [[ ! "$NEW" =~ $SEMVER_RE ]]; then
  echo "usage: $0 X.Y.Z[-prerelease]" >&2
  exit 2
fi
OLD="$(tr -d '[:space:]' < VERSION)"
MKT="$(marketing_version "$NEW")"
BUILD="$(build_number "$NEW")"
IFS=. read -r _ MI PA <<<"$MKT"
if [ "$MI" -ge 100 ] || [ "$PA" -ge 100 ]; then
  echo "minor and patch must stay below 100 (build number scheme)" >&2
  exit 2
fi

printf '%s\n' "$NEW" > VERSION

# Cargo workspace version (only inside [workspace.package]).
awk -v v="$NEW" '
  /^\[workspace.package\]/{s=1; print; next}
  /^\[/{s=0}
  s && /^version *=/{print "version = \"" v "\""; next}
  {print}' Cargo.toml > Cargo.toml.tmp && mv Cargo.toml.tmp Cargo.toml
cargo update --workspace --offline >/dev/null 2>&1 || cargo metadata --format-version 1 >/dev/null

for yml in "${APPLE_PROJECTS[@]}"; do
  sed -i.bak -E \
    -e "s/^([[:space:]]*MARKETING_VERSION:).*/\1 \"$MKT\"/" \
    -e "s/^([[:space:]]*CURRENT_PROJECT_VERSION:).*/\1 \"$BUILD\"/" "$yml"
  rm -f "$yml.bak"
done

# CHANGELOG: "## [Unreleased]" becomes the new version, a fresh Unreleased section on top.
if [ -f CHANGELOG.md ] && ! grep -q "^## \[$NEW\]" CHANGELOG.md; then
  TODAY="$(date -u +%Y-%m-%d)"
  awk -v v="$NEW" -v d="$TODAY" '
    !done && /^## \[Unreleased\]/ {print; print ""; print "## [" v "] - " d; done=1; next}
    {print}' CHANGELOG.md > CHANGELOG.md.tmp && mv CHANGELOG.md.tmp CHANGELOG.md
fi

"$ROOT/scripts/release/check-version.sh" >/dev/null
"$ROOT/scripts/check-release-notes.sh" || true # warns until the What's New notes have an edition for $NEW
echo "Version $OLD -> $NEW (Apple $MKT build $BUILD)."
echo "Next:"
echo "  edit CHANGELOG.md (section [$NEW])"
echo "  add the What's New edition for $NEW (apple/Packages/FondationKit/Sources/FondationKit/WhatsNew/release-notes.json)"
echo "  git add VERSION Cargo.toml Cargo.lock CHANGELOG.md ${APPLE_PROJECTS[*]}"
echo "  git commit -m \"Release v$NEW\""
echo "  git tag -a v$NEW -m \"Fondation v$NEW\" && git push origin v$NEW"
