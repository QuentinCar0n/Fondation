# Déploiement Azure du service de compte Fondation

Tout vit dans le groupe de ressources dédié `fondation-account` (westus3). Rien d'autre de l'abonnement n'est touché. Les secrets sont dans Key Vault et l'app les lit par identité managée : jamais dans ce repo, jamais en paramètre versionné.

## Ressources

URL publique : `https://fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io` (domaine par défaut Container Apps, aucun domaine acheté). C'est `AccountStore.builtInServiceURL` dans FondationKit.

| Ressource | Nom actuel | Rôle |
|---|---|---|
| Identité managée | `fondacct-id` | Lecture Key Vault, pull ACR |
| Key Vault | `fondacct-kv-6sjx2f` | `database-url`, `token-signing-key`, `acs-connection-string`, `github-client-secret` (vaut `not-configured`), `mail-test-key` |
| Container Registry Basic | `fondacctacr6sjx2fyb` | Image `fondation-account:<version>` (en ligne : `0.1.8`, révision 0000008 du 2026-12-19) |
| Stockage | `fondacctst6sjx2fyb`, conteneur `updates` | Manifeste signé de mise à jour de fondationd et artefacts (lecture publique, clé partagée désactivée) |
| Communication Services Email | `fondacct-email`, `fondacct-acs-6sjx2f` | Liens magiques (`DoNotReply@<id>.azurecomm.net`) |
| Log Analytics | `fondacct-logs` | Logs JSON, plafond 0,1 Gio par jour |
| PostgreSQL Flexible B1ms | `fondacct-pg-6sjx2f`, **centralus**, zone 2 | Base `account`, Postgres 17, 32 Gio, sauvegardes gérées 7 jours, extension `CITEXT` autorisée |
| Container Apps | `fondacct-env`, app `fondation-account` (westus3) | API, relais WebSocket, `apple-app-site-association`, 0,25 vCPU, 0,5 Gio, exactement 1 réplique |

La base est en centralus parce que la série B est refusée à cet abonnement en westus3 et westus (`NotAvailableForSubscription`), et que westus2, southcentralus et eastus2 refusent tout. centralus accepte B1ms (vérifié le 13 décembre 2026). Latence app (westus3) vers base (centralus) : environ 40 ms par aller-retour, acceptable pour l'API de compte. Le relais ne touche pas la base pour transporter les octets.

## Déploiement

Une seule commande crée ou met à jour tout (la passe 1 historique correspond à `deployApp=false`).

```sh
RG=fondation-account
OID=$(az ad signed-in-user show --query id -o tsv)
P=$(openssl rand -base64 36 | tr -d '/+=\n')   # reste dans le shell, jamais écrit
az acr build -r fondacctacr6sjx2fyb -t fondation-account:<version> --build-arg VERSION=<version> services/account
az deployment group create -g $RG -n main -f services/account/infra/main.bicep \
  -p operatorObjectId=$OID postgresPassword="$P" deployApp=true imageTag=<version>
unset P
```

Chaque déploiement fait tourner le mot de passe Postgres et réécrit `database-url` en même temps. La nouvelle révision lit le nouveau secret ; si seule la base a changé, redémarrer la révision : `az containerapp revision restart -g $RG -n fondation-account --revision <nom>`.

Valeurs par défaut du Bicep : `pgLocation=centralus`, `pgZone=2`, `appleAppIds=M968YV4J8W.com.ultra.fondation.mobile,M968YV4J8W.com.ultra.fondation.mac`, `mailAllowlist=pending@invalid.invalid`, `mailTestDomain=fondation-test.invalid`.

Photo de profil (0.1.4) : table `account_avatars` dans la même base (migration `0003_avatar.sql`), trois rendus JPEG 512, 128 et 64 px réencodés par le service, sans ressource Azure en plus.

Lier Sign in with Apple et plan (0.1.5) : migration `0004_plan.sql` (colonne `accounts.plan`, `Ultra` pour tous les comptes, renvoyée par `GET /v1/account`). Lier Apple à un compte garde l'adresse de la première autorisation ; une connexion ou un nouveau lien qui prouve une adresse remplit seulement une identité qui n'en a pas. Déployé sans repasser par le Bicep (pas de rotation du mot de passe Postgres) : `az acr build ... -t fondation-account:0.1.5` puis `az containerapp update -g fondation-account -n fondation-account --image fondacctacr6sjx2fyb.azurecr.io/fondation-account:0.1.5 --set-env-vars APP_VERSION=0.1.5`. Au prochain déploiement Bicep, passer `imageTag=0.1.5` ou plus.

Push vers le mobile (0.1.6) : migration `0005_push.sql` (additive : colonne `devices.push_updated_at`, index sur `push_token`, table `live_activity_tokens`). Déployé sans repasser par le Bicep, comme 0.1.5. Le push reste éteint tant que la clé APNs manque. Pour l'allumer : créer la clé (developer.apple.com > Certificates, IDs & Profiles > Keys > +, cocher Apple Push Notifications service, télécharger `AuthKey_<KEY_ID>.p8`), puis `services/account/infra/set-apns-key.sh <KEY_ID> ~/Downloads/AuthKey_<KEY_ID>.p8` (Key Vault `apns-key-p8`, secret de l'app par identité managée, variables `APNS_*`, nouvelle révision). Au prochain déploiement Bicep, passer `apnsKeyId=<KEY_ID>`.

Push vers Android (FCM) : migration `0007_push_platform.sql` (colonne `devices.push_platform`, additive). Le push Android reste éteint tant que le compte de service Firebase manque (`push_configured` reste vrai si APNs est configuré : seuls les appareils FCM sont sautés). Pour l'allumer :

1. Console Firebase du projet de l'app Android > Paramètres du projet > Comptes de service > Générer une nouvelle clé privée. Le fichier JSON contient `project_id`, `client_email` et `private_key` ; le compte doit avoir le rôle Firebase Cloud Messaging API Admin (le compte `firebase-adminsdk` créé par Firebase l'a déjà), et l'API Firebase Cloud Messaging (V1) doit être activée sur le projet Google Cloud.
2. Le mettre directement dans Key Vault, sous le nom `fcm-service-account` (le JSON entier comme valeur), puis supprimer le fichier :
   `az keyvault secret set --vault-name fondacct-kv-6sjx2f -n fcm-service-account --file ~/Downloads/<projet>-firebase-adminsdk-<id>.json -o none && rm ~/Downloads/<projet>-firebase-adminsdk-<id>.json`
3. Redéployer avec `fcmEnabled=true` ajouté à la commande de déploiement ci-dessus. Le Bicep référence le secret `fcm-service-account` dans l'app (identité managée) et pose la variable `FCM_SERVICE_ACCOUNT_JSON=secretref:fcm-service-account`, la seule que le service lit pour FCM (le projet, l'adresse du compte et l'URL du jeton OAuth2 viennent du JSON). Sans repasser par le Bicep : `az containerapp secret set -g fondation-account -n fondation-account --secrets "fcm-service-account=keyvaultref:<vaultUri>secrets/fcm-service-account,identityref:<id de fondacct-id>"` puis `az containerapp update -g fondation-account -n fondation-account --set-env-vars FCM_SERVICE_ACCOUNT_JSON=secretref:fcm-service-account`, et passer `fcmEnabled=true` au prochain déploiement Bicep pour que le réglage reste.
4. Vérifier : le log de démarrage montre `fcm_ready` avec le `project` (un JSON invalide donne `fcm_service_account_invalid`), et `fondation_account_push_sends_total{platform="fcm",...}` compte les envois sur `/metrics`. Un jeton refusé avec `UNREGISTERED` est supprimé (`fcm_token_removed`) ; tout autre refus est seulement journalisé (`fcm_send_refused`).

Nom de l'appareil (0.1.7) : route `POST /v1/devices/name` (l'appareil appelant corrige son propre nom, sans migration). Déployé sans repasser par le Bicep, comme 0.1.5.

Rapports de plantage (0.1.8) : route publique `POST /diagnostics` (lots de 25 rapports au plus, 4 Mio, limite par IP en mémoire), migration `0006_diagnostics.sql` (table `diagnostic_reports`, sans compte, appareil ni IP, purgée après 30 jours). Aucune variable ni aucun secret en plus. Déployable sans repasser par le Bicep, comme 0.1.5. Lecture : `scripts/diagnostics/fetch-recent`, voir `docs/release/crash-reports.md`.

Les migrations s'appliquent au démarrage de l'app (`migrations_applied` dans le log `service_starting`). Sonde de vie et de disponibilité : `GET /healthz` (ping de la base).

## Mode test explicite des e-mails

Tant qu'aucune adresse réelle n'est validée, `MAIL_ALLOWLIST` vaut `pending@invalid.invalid` : aucun e-mail réel ne part. Pour prouver l'inscription par code sans envoyer d'e-mail, les adresses `@fondation-test.invalid` (domaine qui ne peut exister) ne passent jamais par ACS : le message est gardé en mémoire et se relit avec `GET /v1/test/mailbox?email=<adresse>` et l'en-tête `Authorization: Bearer <mail-test-key>` (secret Key Vault). Toute autre adresse reçoit 400 sur cette route, et la route répond 404 si le mode est coupé.

Preuve de bout en bout (inscription, enrôlement de fondationd, approbation de l'iPhone, tunnel scellé, projets visibles) :

```sh
export FONDATION_E2E_MAIL_TEST_KEY=$(az keyvault secret show --vault-name fondacct-kv-6sjx2f -n mail-test-key --query value -o tsv)
FONDATION_E2E_ACCOUNT_URL=<publicUrl> FONDATION_E2E_DAEMON_URL=http://127.0.0.1:<port fondationd> \
FONDATION_E2E_DAEMON_TOKEN=$(cat <data dir fondationd>/api-token) \
FONDATION_E2E_EMAIL_DOMAIN=fondation-test.invalid FONDATION_E2E_PROJECT=<nom de projet> \
  swift test --package-path apple/Packages/FondationKit --filter AccountRelayE2ETests
unset FONDATION_E2E_MAIL_TEST_KEY
```

Couper le mode test : redéployer avec `mailTestDomain=''`.

## Coût mensuel estimé (prix publics, 13 décembre 2026)

| Poste | Calcul | USD par mois |
|---|---|---|
| PostgreSQL B1ms centralus | 0,0192 USD/h x 730 h | 14,0 |
| Stockage Postgres 32 Gio | environ 0,115 USD/Gio | 3,7 |
| Sauvegardes Postgres | gratuites jusqu'à la taille provisionnée | 0 |
| ACR Basic | 0,1666 USD/jour | 5,1 |
| Container Apps 0,25 vCPU, 0,5 Gio, 1 réplique continue | après la gratuité mensuelle (180 000 vCPU-s, 360 000 Gio-s) : mémoire 2,9 ; vCPU 1,4 au tarif inactif, 11,4 au tarif actif | 4,3 à 14,3 |
| Key Vault, stockage, Log Analytics (plafond 0,1 Gio/jour), ACS sans envoi | | moins de 1 |
| **Total** | | **environ 27 (réplique surtout inactive) ; plafond théorique 37** |

Une réplique est facturée au tarif inactif quand elle consomme moins de 0,01 vCPU et moins de 1 000 octets/s : c'est le cas d'un relais au repos. Pour rester sûrement sous 30 USD si le trafic monte, la première économie est de passer l'app à `minReplicas: 0` une fois le relais tolérant au réveil (aujourd'hui il garde les sockets en mémoire : exactement une réplique).

## Étapes manuelles du mainteneur

Ces étapes demandent une connexion à ses comptes. Les valeurs secrètes vont directement dans Key Vault, jamais dans un fichier.

### Apple : signer une fois depuis Xcode connecté

Déjà fait dans le repo : Team ID `M968YV4J8W` (équipe personnelle) dans les deux `project.yml`, entitlements Sign in with Apple et Associated Domains (`webcredentials:` et `applinks:` sur l'hôte public) dans `apple/Apps/FondationMobile/Fondation.entitlements` et `apple/Apps/FondationMac/FondationAccount.entitlements`, et le service sert `/.well-known/apple-app-site-association` pour ces deux App IDs. Ne jamais utiliser l'autre équipe du trousseau.

Reste une étape : l'enregistrement des capacités sur les App IDs se fait au premier build signé avec la session Xcode du mainteneur. Depuis un agent, `xcodebuild` répond « No Accounts » (la session Xcode n'est lisible que dans sa session graphique), et les profils en cache sont des wildcards sans ces capacités. Dans un Terminal du mainteneur, Xcode connecté :

```sh
cd apple/Apps/FondationMac && xcodegen generate && xcodebuild -project FondationMac.xcodeproj -scheme FondationMac \
  -configuration Debug -destination 'platform=macOS,arch=arm64' -allowProvisioningUpdates \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=M968YV4J8W build
cd ../FondationMobile && xcodegen generate && xcodebuild -project FondationMobile.xcodeproj -scheme FondationMobile \
  -configuration Debug -destination 'generic/platform=iOS' -allowProvisioningUpdates \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=M968YV4J8W build
```

Pour la release Mac signée Developer ID, ces capacités exigent un profil de provisionnement Developer ID pour `com.ultra.fondation.mac` (developer.apple.com > Profiles > Developer ID). `scripts/release/sign-mac-app.sh` l'embarque si `MAC_PROVISIONING_PROFILE=<chemin>` est fourni ; sans lui, l'app est signée avec `Fondation.entitlements` et Sign in with Apple et les passkeys liés au domaine restent indisponibles sur Mac (e-mail et relais fonctionnent).

### GitHub : 4 étapes (navigateur du mainteneur)

Tant que ces étapes ne sont pas faites, GitHub est désactivé proprement : `GET /v1/auth/providers` renvoie `"github": false`, les apps masquent les boutons GitHub, et `/v1/auth/github/start` répond 503 `not_configured`.

1. github.com/settings/developers > OAuth Apps > New OAuth App. Application name `Fondation`, Homepage URL `https://fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io`, Authorization callback URL `https://fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io/v1/auth/github/callback`. Register application.
2. Generate a new client secret, puis le mettre directement dans Key Vault sans fichier :
   `az keyvault secret set --vault-name fondacct-kv-6sjx2f -n github-client-secret --value "<collé ici>" -o none`
3. Redéployer avec le Client ID (public) : ajouter `githubClientId=<Client ID>` à la commande de déploiement ci-dessus.
4. Vérifier : `curl -s <publicUrl>/v1/auth/providers` renvoie `"github": true`, et le log `service_starting` montre `github_configured: true`. Les boutons GitHub réapparaissent dans les apps.

### Adresse de test pour les liens magiques

Donner l'adresse de test : elle devient `mailAllowlist` (paramètre de déploiement). Tant qu'elle n'est pas donnée, la liste vaut `pending@invalid.invalid` et aucun e-mail réel ne part ; le mode test ci-dessus suffit pour les preuves.
