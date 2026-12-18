#!/usr/bin/env bash
# The minimum OS versions are written once per app (options.deploymentTarget in project.yml) and
# must agree with FondationKit's Package.swift, with the helpers shipped inside the Mac app, and
# with docs/release/support-matrix.md. A target-level override would let one target silently
# require a newer OS than the app. Exit 1 with the reason on a mismatch.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
fail=0
err() { echo "error: $*" >&2; fail=1; }

# "15.0" from `macOS: "15.0"` under options.deploymentTarget.
yml_target() { sed -n "s/^    $2: \"\\([0-9.]*\\)\"/\\1/p" "$1" | head -1; }
# "15" from `.macOS(.v15)`.
pkg_target() { sed -n "s/.*\\.$2(\\.v\\([0-9]*\\)).*/\\1/p" "$1" | head -1; }

MAC="$(yml_target apple/Apps/FondationMac/project.yml macOS)"
IOS="$(yml_target apple/Apps/FondationMobile/project.yml iOS)"
[ -n "$MAC" ] || err "apple/Apps/FondationMac/project.yml: no options.deploymentTarget macOS"
[ -n "$IOS" ] || err "apple/Apps/FondationMobile/project.yml: no options.deploymentTarget iOS"

KIT=apple/Packages/FondationKit/Package.swift
[ "$(pkg_target "$KIT" macOS).0" = "$MAC" ] || err "$KIT macOS ($(pkg_target "$KIT" macOS)) differs from the Mac app ($MAC)"
[ "$(pkg_target "$KIT" iOS).0" = "$IOS" ] || err "$KIT iOS ($(pkg_target "$KIT" iOS)) differs from the iOS app ($IOS)"

# Helpers run inside the Mac app: none may need a newer macOS than the app.
for pkg in apple/Tools/*/Package.swift; do
  v="$(pkg_target "$pkg" macOS)"
  [ -z "$v" ] && continue
  [ "$v" -le "${MAC%%.*}" ] || err "$pkg needs macOS $v, newer than the Mac app ($MAC)"
done

# No per-target override of the minimum.
if grep -nE 'MACOSX_DEPLOYMENT_TARGET|IPHONEOS_DEPLOYMENT_TARGET|^ {4,}deploymentTarget:' apple/Apps/*/project.yml; then
  err "a target overrides the deployment target; set it once in options.deploymentTarget"
fi

DOC=docs/release/support-matrix.md
grep -q "macOS $MAC" "$DOC" || err "$DOC does not state macOS $MAC"
grep -q "iOS $IOS" "$DOC" || err "$DOC does not state iOS $IOS"

[ "$fail" = 0 ] && echo "deployment targets: macOS $MAC, iOS $IOS (apps, FondationKit, helpers, $DOC)"
exit "$fail"
