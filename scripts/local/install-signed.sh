#!/bin/bash
# Local signed install of Fondation on this Mac and on the connected iPad.
# Runs in a user Terminal so xcodebuild can use the Xcode account for provisioning.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TEAM=M968YV4J8W
IPAD="${IPAD_UDID:-00008112-001079E422E8A01E}"
# FALLBACK=1: sign with cached wildcard profiles, without Sign in with Apple / Associated Domains.
MAC_ENT=(); IOS_ENT=()
if [ "${FALLBACK:-0}" = 1 ]; then MAC_ENT=(CODE_SIGN_ENTITLEMENTS=Fondation.entitlements); IOS_ENT=(CODE_SIGN_ENTITLEMENTS="$ROOT/scripts/local/ios-min.entitlements"); fi
DD="${TMPDIR:-/tmp}/fondation-install-dd"
LOG="${FONDATION_INSTALL_LOG:-$ROOT/.install-signed.log}"
exec > >(tee "$LOG") 2>&1
echo "== start $(date)"

cd "$ROOT/apple/Apps/FondationMac" && xcodegen generate -q
cd "$ROOT/apple/Apps/FondationMobile" && xcodegen generate -q

echo "== Mac build (Release, Apple Development, automatic)"
cd "$ROOT/apple/Apps/FondationMac" || exit 1
xcodebuild -project FondationMac.xcodeproj -scheme FondationMac -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$DD/mac" -allowProvisioningUpdates \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=$TEAM "${MAC_ENT[@]}" build 2>&1 \
  | grep -E 'error:|warning: .*provision|BUILD (SUCCEEDED|FAILED)'
MAC_STATUS=${PIPESTATUS[0]}

echo "== iOS build for iPad (Release, automatic)"
cd "$ROOT/apple/Apps/FondationMobile" || exit 1
xcodebuild -project FondationMobile.xcodeproj -scheme FondationMobile -configuration Release \
  -destination "id=$IPAD" -derivedDataPath "$DD/ios" -allowProvisioningUpdates \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=$TEAM "${IOS_ENT[@]}" build 2>&1 \
  | grep -E 'error:|BUILD (SUCCEEDED|FAILED)'
IOS_STATUS=${PIPESTATUS[0]}

echo "== mac_status=$MAC_STATUS ios_status=$IOS_STATUS"
echo "== done $(date)"
