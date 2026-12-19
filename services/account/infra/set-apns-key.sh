#!/usr/bin/env bash
# Turns push to mobile on for the live account service.
#
#   services/account/infra/set-apns-key.sh <KEY_ID> <path/to/AuthKey_KEY_ID.p8>
#
# 1. Stores the .p8 in Key Vault as `apns-key-p8` (never in the repo, never on the command line).
# 2. Points the container app secret `apns-key-p8` at that vault secret (managed identity).
# 3. Sets APNS_KEY_ID, APNS_TEAM_ID, APNS_TOPIC and APNS_KEY_P8 on the app: a new revision starts
#    and logs `apns_ready`. `fondationd connect status` then shows "Mobile push : on".
#
# Next Bicep deployment: pass `apnsKeyId=<KEY_ID>` so the setting stays.
set -euo pipefail

KEY_ID=${1:?usage: set-apns-key.sh <KEY_ID> <AuthKey_KEY_ID.p8>}
P8=${2:?usage: set-apns-key.sh <KEY_ID> <AuthKey_KEY_ID.p8>}
RG=${RG:-fondation-account}
APP=${APP:-fondation-account}
TEAM_ID=${APNS_TEAM_ID:-M968YV4J8W}
TOPIC=${APNS_TOPIC:-com.ultra.fondation.mobile}

[[ "$KEY_ID" =~ ^[A-Z0-9]{10}$ ]] || { echo "KEY_ID must be the 10-character key id from developer.apple.com" >&2; exit 2; }
grep -q "BEGIN PRIVATE KEY" "$P8" || { echo "$P8 is not a .p8 key" >&2; exit 2; }

VAULT=$(az keyvault list -g "$RG" --query "[0].name" -o tsv)
VAULT_URI=$(az keyvault show -n "$VAULT" --query properties.vaultUri -o tsv)
IDENTITY=$(az identity list -g "$RG" --query "[0].id" -o tsv)

az keyvault secret set --vault-name "$VAULT" -n apns-key-p8 --file "$P8" -o none
az containerapp secret set -g "$RG" -n "$APP" -o none \
  --secrets "apns-key-p8=keyvaultref:${VAULT_URI}secrets/apns-key-p8,identityref:${IDENTITY}"
az containerapp update -g "$RG" -n "$APP" -o none \
  --set-env-vars "APNS_KEY_ID=$KEY_ID" "APNS_TEAM_ID=$TEAM_ID" "APNS_TOPIC=$TOPIC" "APNS_KEY_P8=secretref:apns-key-p8"

URL=https://$(az containerapp show -g "$RG" -n "$APP" --query properties.configuration.ingress.fqdn -o tsv)
for _ in $(seq 1 30); do
  curl -fsS "$URL/healthz" >/dev/null 2>&1 && break
  sleep 4
done
echo "Push to mobile configured on $URL (key $KEY_ID). Check: az containerapp logs show -g $RG -n $APP --tail 50 | grep apns_"
