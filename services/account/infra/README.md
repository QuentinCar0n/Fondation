# Déploiement Azure du service de compte Fondation

Tout vit dans le groupe de ressources dédié `fondation-account` (westus3). Rien d'autre de l'abonnement n'est touché. Les secrets sont dans Key Vault et l'app les lit par identité managée : jamais dans ce repo, jamais en paramètre versionné.

## Ressources

| Ressource | Nom actuel | Rôle |
|---|---|---|
| Identité managée | `fondacct-id` | Lecture Key Vault, pull ACR |
| Key Vault | `fondacct-kv-6sjx2f` | `database-url`, `token-signing-key`, `acs-connection-string`, `github-client-secret` |
| Container Registry Basic | `fondacctacr6sjx2fyb` | Image `fondation-account:<version>` |
| Stockage | `fondacctst6sjx2fyb`, conteneur `updates` | Manifeste signé de mise à jour de fondationd et artefacts (lecture publique, clé partagée désactivée) |
| Communication Services Email | `fondacct-email`, `fondacct-acs-6sjx2f` | Liens magiques (`DoNotReply@<id>.azurecomm.net`) |
| Log Analytics | `fondacct-logs` | Logs JSON, plafond 0,1 Gio par jour |
| PostgreSQL Flexible B1ms | (bloqué, voir plus bas) | Base `account` |
| Container Apps | `fondation-account` (passe 2) | API, relais WebSocket, `apple-app-site-association` |

## Déploiement en deux passes

La passe 1 crée tout sauf l'app. La passe 2 ajoute l'environnement Container Apps et l'app, une fois la base et l'image prêtes.

```sh
RG=fondation-account
OID=$(az ad signed-in-user show --query id -o tsv)
PGPASS=$(openssl rand -base64 30 | tr -d '/+=' )   # reste dans le shell, jamais écrit dans le repo

# Passe 1
az deployment group create -g $RG -f services/account/infra/main.bicep \
  -p operatorObjectId=$OID postgresPassword=$PGPASS

# Secrets générés (une fois)
KV=$(az deployment group show -g $RG -n main --query properties.outputs.vaultName.value -o tsv)
openssl rand -base64 32 | tr -d '\n' > "$TMPDIR/k" && \
  az keyvault secret set --vault-name $KV -n token-signing-key --file "$TMPDIR/k" -o none; rm -f "$TMPDIR/k"

# Image
az acr build -r fondacctacr6sjx2fyb -t fondation-account:0.1.0 --build-arg VERSION=0.1.0 services/account

# Passe 2
az deployment group create -g $RG -f services/account/infra/main.bicep \
  -p operatorObjectId=$OID postgresPassword=$PGPASS deployApp=true imageTag=0.1.0 \
     mailAllowlist=<adresse de test> githubClientId=<client id> appleAppIds=<TEAMID>.com.ultra.fondation.mobile,<TEAMID>.com.ultra.fondation.mac
az deployment group show -g $RG -n main --query properties.outputs.publicUrl.value -o tsv
```

Après la passe 2, remplacer `AccountStore.builtInServiceURL` (FondationKit) par l'URL publique obtenue, puis recompiler les apps.

## Blocage actuel : PostgreSQL B1ms indisponible

Constaté le 13 décembre 2026 : toute la série B (Flexible B1ms et VM B1s, B1ms, B2ts_v2, B2als_v2) est `NotAvailableForSubscription` en westus3 et westus. westus2, southcentralus et eastus2 renvoient « Subscriptions are restricted from provisioning in this region ». Le quota (`standardBSFamily`, limite 32) n'est pas en cause : c'est une restriction d'offre sur l'abonnement.

Options :

1. Recommandée. Ouvrir une demande de support Azure « Service and subscription limits (quotas) », type « PostgreSQL Flexible Server », région westus3, SKU Burstable B1ms, et demander l'accès à la série B. Puis relancer la passe 1 et la passe 2. Coût : environ 17 USD par mois.
2. General Purpose D2ds_v5 (paramètres `pgSkuName=Standard_D2ds_v5 pgSkuTier=GeneralPurpose`) : disponible tout de suite, environ 130 USD par mois. Exige un accord explicite.
3. Postgres en container sur Container Apps avec un volume Azure Files : environ 16 USD par mois de plus, mais sans sauvegarde gérée ni haute disponibilité. Déconseillé pour des comptes réels.

## Coût réel estimé

Aujourd'hui (sans base ni app) : environ 5 à 6 USD par mois, presque tout pour ACR Basic. Cible avec B1ms et une réplique Container Apps continue : environ 22 à 30 USD par mois. Le détail est dans `docs/account/SPEC.md`, section 8.2.

## Étapes manuelles de Quentin

Ces étapes demandent une connexion à ses comptes. Les valeurs secrètes vont directement dans Key Vault, jamais dans un fichier.

### Apple (developer.apple.com)

1. Noter le Team ID (Membership details).
2. Identifiers > App IDs `com.ultra.fondation.mobile` et `com.ultra.fondation.mac` : cocher « Sign in with Apple » et « Associated Domains ».
3. Pas de Services ID ni de clé privée nécessaires : la connexion Apple passe par `ASAuthorization` natif, et le service vérifie le jeton d'identité contre l'audience `com.ultra.fondation.mobile,com.ultra.fondation.mac`. Un Services ID ne servira que pour une future connexion web.
4. Me donner le Team ID. Il sert à `appleAppIds` (passe 2) et aux entitlements des apps : `com.apple.developer.applesignin = [Default]` et `com.apple.developer.associated-domains = [webcredentials:<hôte public>, applinks:<hôte public>]`, où `<hôte public>` est l'hôte de `publicUrl` après la passe 2.

### GitHub (github.com/settings/developers > OAuth Apps > New)

- Application name : `Fondation`
- Homepage URL : `<publicUrl>`
- Authorization callback URL : `<publicUrl>/v1/auth/github/callback`
- Me donner le Client ID (paramètre `githubClientId`, non secret).
- Générer un Client secret et le mettre directement dans Key Vault :

```sh
az keyvault secret set --vault-name fondacct-kv-6sjx2f -n github-client-secret --value "<collé ici, jamais dans un fichier>" -o none
```

### Adresse de test pour les liens magiques

Donner l'adresse de test : elle devient `mailAllowlist`. Tant qu'elle n'est pas donnée, la liste vaut `pending@invalid.invalid` et aucun e-mail réel ne part.
