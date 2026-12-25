#!/usr/bin/env bash
# Signs Fondation.app inside out with the hardened runtime.
#   MAC_SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" scripts/release/sign-mac-app.sh APP
# Without MAC_SIGN_IDENTITY the app is signed ad hoc ("-"): it runs on this Mac but is not
# notarizable, and Gatekeeper blocks it on other Macs.
# Account capabilities (Sign in with Apple, associated domains) are restricted entitlements:
# they need a Developer ID provisioning profile for com.ultra.fondation.mac. Pass its path as
# MAC_PROVISIONING_PROFILE to embed it and sign with FondationAccount.entitlements. Without it
# the app is signed with Fondation.entitlements and those sign-in methods are unavailable.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="${1:?path to Fondation.app}"
ID="${MAC_SIGN_IDENTITY:--}"
ENT="$ROOT/apple/Apps/FondationMac/Fondation.entitlements"
HELPER_ENT="$ROOT/apple/Tools/FondationComputerHelper/Support/FondationComputerHelper.entitlements"
TEAM_ID="${APPLE_TEAM_ID:-M968YV4J8W}"
# Signing identifier of fondationd. It has no embedded Info.plist, so without --identifier
# codesign names it "fondationd-<hash>", a new value at every build. The computer helper only
# serves imessage_* to a peer with this identifier (DaemonPeerPolicy.daemonSigningId in
# apple/Tools/FondationComputerHelper/Sources/ComputerHelperCore/DaemonPeer.swift): keep both equal.
DAEMON_ID="com.ultra.fondation.fondationd"
if [ -n "${MAC_PROVISIONING_PROFILE:-}" ]; then
  cp "$MAC_PROVISIONING_PROFILE" "$APP/Contents/embedded.provisionprofile"
  ENT="$(mktemp -t fondation-ent).plist"
  trap 'rm -f "$ENT"' EXIT
  cp "$ROOT/apple/Apps/FondationMac/FondationAccount.entitlements" "$ENT"
  # Xcode expands $(AppIdentifierPrefix) (keychain-access-groups); codesign does not.
  sed -i '' "s/\$(AppIdentifierPrefix)/$TEAM_ID./g" "$ENT"
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $TEAM_ID.com.ultra.fondation.mac" \
    -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$ENT"
  echo "embedding provisioning profile: account capabilities on"
else
  rm -f "$APP/Contents/embedded.provisionprofile"
  echo "no MAC_PROVISIONING_PROFILE: account capabilities off (Sign in with Apple, associated domains)"
  # Without keychain-access-groups the app keeps Fondation Connect secrets in the login keychain
  # (AccountKeychain, legacy backend). An app signed with a profile (Xcode builds) keeps them in
  # the data protection keychain instead, which this build cannot read: switching one Mac from
  # one kind of build to the other signs its account out (Start over, then sign in again).
  if [ "$ID" != "-" ]; then
    echo "warning: no keychain-access-groups: Fondation Connect secrets saved by a profile-signed build (Xcode) are not readable by this app" >&2
  fi
fi
FLAGS=(--force --options runtime --sign "$ID")
[ "$ID" != "-" ] && FLAGS+=(--timestamp)
[ -n "${MAC_SIGN_KEYCHAIN:-}" ] && FLAGS+=(--keychain "$MAC_SIGN_KEYCHAIN")

sign() { codesign "${FLAGS[@]}" "$@"; }

SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$SPARKLE" ]; then
  B="$SPARKLE/Versions/B"
  # Order from the Sparkle documentation (sandboxing and code signing).
  [ -d "$B/XPCServices/Installer.xpc" ] && sign "$B/XPCServices/Installer.xpc"
  [ -d "$B/XPCServices/Downloader.xpc" ] && sign --preserve-metadata=entitlements "$B/XPCServices/Downloader.xpc"
  sign "$B/Autoupdate"
  sign "$B/Updater.app"
  sign "$SPARKLE"
fi
for f in "$APP"/Contents/Frameworks/*.framework "$APP"/Contents/Frameworks/*.dylib; do
  [ -e "$f" ] && [ "$f" != "$SPARKLE" ] && sign "$f"
done
sign --identifier "$DAEMON_ID" "$APP/Contents/Helpers/fondationd"
VITALS_HELPER="$APP/Contents/Helpers/fondation-vitals"
[ -f "$VITALS_HELPER" ] || { echo "fondation-vitals is missing in Contents/Helpers" >&2; exit 1; }
# A fixed identifier, for the same reason as fondationd. No entitlement: it only reads counters.
sign --identifier com.ultra.fondation.vitals "$VITALS_HELPER"
# Nested app before the outer one: its own identifier, entitlements and hardened runtime.
COMPUTER_HELPER="$APP/Contents/Helpers/FondationComputerHelper.app"
if [ -d "$COMPUTER_HELPER" ]; then
  sign --entitlements "$HELPER_ENT" "$COMPUTER_HELPER"
  # The bots' VMs (P4) run in the helper: Virtualization.framework needs this entitlement, true
  # (plutil key paths split on dots, hence the escapes).
  HELPER_SIGNED_ENT="$(mktemp)"
  codesign -d --entitlements - --xml "$COMPUTER_HELPER" > "$HELPER_SIGNED_ENT" 2>/dev/null || true
  if [ "$(plutil -extract 'com\.apple\.security\.virtualization' raw -o - "$HELPER_SIGNED_ENT" 2>/dev/null)" != "true" ]; then
    rm -f "$HELPER_SIGNED_ENT"
    echo "FondationComputerHelper.app lacks com.apple.security.virtualization = true" >&2
    exit 1
  fi
  rm -f "$HELPER_SIGNED_ENT"
fi
sign --entitlements "$ENT" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
# fondationd must carry DAEMON_ID and the helper's team, or the helper refuses its imessage_*
# requests (daemon_only).
sig_field() { codesign -dv "$1" 2>&1 | sed -n "s/^$2=//p"; }
GOT_ID="$(sig_field "$APP/Contents/Helpers/fondationd" Identifier)"
if [ "$GOT_ID" != "$DAEMON_ID" ]; then
  echo "fondationd is signed as '$GOT_ID', expected '$DAEMON_ID'" >&2
  exit 1
fi
if [ -d "$COMPUTER_HELPER" ]; then
  DAEMON_TEAM="$(sig_field "$APP/Contents/Helpers/fondationd" TeamIdentifier)"
  HELPER_TEAM="$(sig_field "$COMPUTER_HELPER" TeamIdentifier)"
  if [ "$DAEMON_TEAM" != "$HELPER_TEAM" ]; then
    echo "fondationd team '$DAEMON_TEAM' differs from the computer helper's '$HELPER_TEAM'" >&2
    exit 1
  fi
fi
echo "fondationd signing identifier: $GOT_ID"
if [ "$ID" = "-" ]; then
  echo "signed ad hoc (no MAC_SIGN_IDENTITY): not notarizable"
else
  echo "signed with Developer ID"
fi
