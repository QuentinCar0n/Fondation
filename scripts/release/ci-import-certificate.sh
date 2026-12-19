#!/usr/bin/env bash
# CI only: imports the Developer ID Application certificate into a temporary keychain.
#   APPLE_CERT_P12_BASE64, APPLE_CERT_PASSWORD -> exports MAC_SIGN_IDENTITY, MAC_SIGN_KEYCHAIN
# Appends both to $GITHUB_ENV when present. The keychain is deleted by ci-cleanup-keychain.
set -euo pipefail
: "${APPLE_CERT_P12_BASE64:?}" "${APPLE_CERT_PASSWORD:?}"
TMP="${RUNNER_TEMP:-$(mktemp -d)}"
KEYCHAIN="$TMP/fondation-signing.keychain-db"
KC_PASS="$(openssl rand -hex 24)"
P12="$TMP/cert.p12"
printf '%s' "$APPLE_CERT_P12_BASE64" | base64 --decode > "$P12"
security create-keychain -p "$KC_PASS" "$KEYCHAIN"
security set-keychain-settings -lut 21600 "$KEYCHAIN"
security unlock-keychain -p "$KC_PASS" "$KEYCHAIN"
security import "$P12" -k "$KEYCHAIN" -P "$APPLE_CERT_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security
security set-key-partition-list -S apple-tool:,apple: -s -k "$KC_PASS" "$KEYCHAIN" >/dev/null
# Keep the login keychain in the search list, add ours first.
EXISTING=()
while IFS= read -r kc; do EXISTING+=("$kc"); done < <(security list-keychains -d user | tr -d '" ' | sed '/^$/d')
security list-keychains -d user -s "$KEYCHAIN" "${EXISTING[@]}"
rm -f "$P12"
IDENTITY="$(security find-identity -v -p codesigning "$KEYCHAIN" | awk -F'"' '/Developer ID Application/{print $2; exit}')"
[ -n "$IDENTITY" ] || { echo "no Developer ID Application identity in the certificate" >&2; exit 1; }
echo "imported signing identity (${IDENTITY%% (*})"
if [ -n "${GITHUB_ENV:-}" ]; then
  { echo "MAC_SIGN_IDENTITY=$IDENTITY"; echo "MAC_SIGN_KEYCHAIN=$KEYCHAIN"; } >> "$GITHUB_ENV"
fi
