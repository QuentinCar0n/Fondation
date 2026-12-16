# Fondation Connect : compte, relais et approbation des appareils

Statut : spécification de travail, 13 décembre 2026. Ce document décrit l'équivalent Fondation de T3 Connect : compte et profil, relais cloud pour joindre ses machines hors du réseau local, approbation des nouveaux appareils et demandes d'hôte (machines qui demandent à rejoindre le compte).

Décisions de Quentin, non rediscutées ici :
- périmètre : équivalent complet de T3 Connect ;
- hébergement : Azure, service Go en container, Postgres ;
- connexion : Sign in with Apple, passkeys, GitHub, e-mail par lien magique.

Nom produit retenu : « Fondation Connect » pour le service, « Fondation Account » pour la ligne de réglages (T3 : « T3 Connect » et « T3 Account »).

## 1. Ce que fait T3 Connect

Sources lues (lecture seule) : app iOS T3 (`t3mobile-src/repo/apps/mobile`), bundle desktop T3 (`t3js/ConnectionsSettings-CCOevFFL.js`, `app.asar`). Les chemins ci-dessous sont relatifs à `apps/mobile/src` sauf mention contraire.

### 1.1 Écrans iOS

| Écran T3 | Source | Contenu |
|---|---|---|
| Réglages, ligne « T3 Account » | `features/settings/SettingsRouteScreen.tsx:112-142` | Section « Connections ». Valeur : `Checking`, `Sign in`, l'e-mail principal ou `Signed in`. Ouvre SettingsAuth. |
| SettingsAuth / SettingsWaitlist | `features/settings/SettingsAuthRouteScreen.tsx`, `Stack.tsx:455-464` | Déconnecté : vue de connexion Clerk. Connecté : profil Clerk avec une page ajoutée « T3 Connect » (icône globe). |
| T3ConnectProfilePage | `features/cloud/T3ConnectProfilePage.tsx` | 1) HostRequestsSection ; 2) « Registered servers » avec `Linked <date>` · `Managed tunnel` ou `Activity publishing only`, menu `Actions for <env>` > `Deregister` ; vide : `No servers registered` / `Link a server from its local Settings to reach it through T3 Connect.` ; erreur : `Could not load T3 Connect environments` + `Copy trace ID` ; pied : `Connections on this device are managed in Settings.` Confirmation `Deregister server?`, échec `Could not deregister server` + `Trace ID:` + `OK`. |
| HostRequestsSection | `features/cloud/HostRequestsSection.tsx` | « Machines waiting to join ». Par demande : nom, `Reported: <platform> <arch>, T3 Code <version>`, `Seen from <lieu>`, `Requested <date>`, code `XXXX-XXXX` en monospace, `Add it only if the machine shows this code.` ; boutons `Reject` et `Add machine` ; clé non conforme : `This request's key does not match. Reject it.` ; erreurs `Could not add machine`, `Could not reject machine`, `Try again in a moment.`, bouton `Retry`. |
| ConnectOnboarding | `features/cloud/ConnectOnboardingRouteScreen.tsx` | Feuille « Set up T3 Connect » : liste des environnements du compte, `Refresh environments`, `Sign in to your T3 account to set up T3 Connect.`, interrupteur Traces et sa note, `Don't show this again`. Présentée 600 ms après une connexion. |
| Welcome | `features/connection/WelcomeRouteScreen.tsx` | `Welcome to T3 Code`, `Sign in once to connect to all your computers.`, `Sign in to T3 Connect`, `Connect locally instead`. |
| CloudEnvironmentRows | `features/connection/CloudEnvironmentRows.tsx`, `features/cloud/cloudEnvironmentPresentation.ts:46-78` | Section « T3 Connect » dans Environments : `Available · Relay online`, `Relay is offline.`, `Available · Checking relay status...`, `Loading linked cloud environments.`, `No additional linked cloud environments.` |
| Retrait local | `state/use-remote-environment-registry.ts:31-35` | `Remove from this device?`, `Forget <name> and its cached threads on this device.` + note selon l'état du compte, boutons `Cancel`, `Open T3 Account`, `Remove`. |
| Approbation d'appareil | `features/connection/ConnectDeviceApprovalCoordinator.tsx`, `connectDeviceApproval.ts:37-40` | Alerte `Approve this device?` : `<device> wants to connect to <env> through T3 Connect. It shows code <code>. Approve it only if that code matches.`, boutons `Deny` / `Approve`. Sans approbation obligatoire : `New device signed in to <env>`. Côté appareil en attente : `Approve this device on <host>. It shows code <code>.` |

### 1.2 Écrans desktop (Réglages > Connections)

Chaînes du bundle `ConnectionsSettings-CCOevFFL.js` : `T3 Connect`, `Enable T3 Connect`, `Sign in to make this environment available to your other devices through T3 Connect.`, `This environment is available to your other devices through T3 Connect.`, `Relay online`, `Relay offline`, `Checking relay status…`, `Require approval for new T3 Connect devices`, `Devices that sign in to your T3 Connect account wait until someone already connected here approves them.`, `T3 Connect devices`, `Waiting for approval`, `Approve`, `Could not approve the device`, `Could not deny the device`, `Could not revoke the device`, `No device has connected through T3 Connect yet.`, `This device`, `The device has to be approved here before it can connect again.`, `Approval for new devices is off, so a revoked device signed in to your T3 Connect account can connect again on its own.`, `Manage tunnels`, `Get more tunnels`, `Publish agent activity to mobile clients`, `Hold webhook requests while this environment is offline`. Premier lancement : boutons `Sign in with GitHub / Google / email / passkey`.

### 1.3 Flux T3

1. Connexion : entièrement Clerk (Apple, Google, e-mail ; domaine associé `webcredentials:clerk.t3.codes` pour les passkeys). Jeton Clerk JWT lu avec un gabarit, échangé contre un jeton relais DPoP (`POST /v1/client/dpop-token`).
2. Liste des machines : `GET /v1/environments` (Bearer Clerk), puis `POST /v1/environments/:id/status` par machine.
3. Connexion à une machine : `POST /v1/environments/:id/connect` rend un point d'accès tunnel Cloudflare et une accréditation courte ; l'app échange cette accréditation contre un jeton d'accès sur l'hôte (`/oauth/token`, token exchange), prend un ticket WebSocket et ouvre `wss://<hôte>/ws`.
4. Demandes d'hôte : `t3 connect --for <email>` crée une demande (`POST /v1/host-requests`) ; les appareils du compte la voient (`GET /v1/client/host-requests`, toutes les 10 s), recalculent le code à partir de la clé de l'hôte, puis `approve` avec l'empreinte de la clé vue ou `reject`. Statuts `pending | approved | linked | rejected | cancelled | expired`.
5. Approbation d'appareil : réglage hôte `requireConnectDeviceApproval` ; flux RPC `subscribeAuthAccess` ; approbation `POST /api/auth/connect-devices/approve`, révocation `.../revoke`.
6. Désenregistrement : `DELETE /v1/client/environment-links/:id`.

### 1.4 Ce que T3 ne fait pas, et que Fondation fera

T3 n'a aucun chiffrement de bout en bout : la sécurité repose sur TLS jusqu'au tunnel Cloudflare, Clerk et des preuves DPoP P-256. Le tunnel voit le trafic en clair après TLS. Fondation place au contraire tout le trafic appareil-démon dans un canal Noise : le relais ne voit que du chiffré. C'est le seul écart volontaire de fond, et il ne change rien à l'écran.

### 1.5 « Get help from <org> » (IOS-0701) : politique gérée, pas T3 Connect

Vérifié dans les sources T3 (`packages/contracts/src/managedPolicy.ts`, `packages/shared/src/managedPolicyFile.ts`, `SettingsEnvironmentDetailRouteScreen.tsx`) : l'« organisation » n'est pas une notion du compte T3 Connect. C'est un fichier de politique posé par un administrateur sur la machine (macOS : `/Library/Application Support/T3Code/policy.json`). Le serveur le lit et en expose un résumé `managedPolicy` : `organization`, `supportUrl`, `lockedSettings` et des `limits` (`connect: false` coupe Connect et délie la machine, clients, tunnel d'aperçu, mode et flux de mises à jour, fournisseurs). L'écran de l'environnement affiche « Get help from ${organization} », qui ouvre `supportUrl`.

Équivalent Fondation, porté par le démon et non par le service de compte : fichier `/Library/Application Support/Fondation/policy.json` (même schéma), lu par fondationd au démarrage et exposé dans `GET /api/server/config` sous `managedPolicy`. `limits.connect = false` empêche `cloud_relay` de démarrer et force `enabled = false`. Le service de compte n'a donc pas de table d'organisation : une organisation qui veut ses propres règles déploie ce fichier par MDM. Statut : spécifié ici, à construire dans le démon (hors de ce lot).

## 2. Architecture Fondation

```
 iPhone / Mac (Fondation)                Azure                          Machine (fondationd)
 ┌──────────────────────┐    HTTPS     ┌──────────────────────────┐    WSS sortant   ┌──────────────────┐
 │ Compte (OAuth, clés) ├─────────────►│ services/account (Go)    │◄─────────────────┤ cloud_relay.rs   │
 │ Proxy local 127.0.0.1│    WSS       │  API compte  /v1/...     │                  │ Noise répondeur  │
 │ Noise initiateur     ├─────────────►│  Relais WS  /v1/relay/*  ├─────────────────►│ proxy vers son   │
 └──────────────────────┘ (chiffré)    │ Postgres (comptes, clés  │  trames opaques  │ API locale       │
                                       │ publiques, audit)        │                  └──────────────────┘
                                       └──────────────────────────┘
```

### 2.1 Service de compte (`services/account`)

Un seul binaire Go (`cmd/account`), un seul container. Il porte l'API de compte et le relais WebSocket : un seul déploiement, un seul certificat, un seul coût fixe.

- `internal/config` : configuration par variables d'environnement (secrets fournis par Key Vault).
- `internal/db` : pool pgx et migrations SQL embarquées, appliquées au démarrage sous verrou consultatif.
- `internal/certs` : énoncés signés partagés avec Rust et Swift (octets identiques dans les trois langages, vecteurs de test communs).
- `internal/auth` : lien magique, Sign in with Apple, GitHub OAuth, passkeys (WebAuthn).
- `internal/tokens` : jetons d'accès JWT EdDSA (10 min) et jetons de rafraîchissement opaques tournants (30 jours).
- `internal/relay` : appariement des connexions appareil et hôte, trames opaques.
- `internal/api` : routes HTTP, limites de débit, journal d'audit.
- `internal/logging` : copie du paquet canonique Soma (zerolog), jamais modifiée à la main.

### 2.2 Relais WebSocket

- L'hôte (fondationd) ouvre `GET /v1/relay/host` en sortie, le garde ouvert et se reconnecte : 250 ms après une session stable (plus de 30 s en ligne), sinon délai exponentiel avec gigue plafonné à 15 s. Connexion et connexion au compte bornées à 10 s chacune ; ping toutes les 15 s ; socket considérée morte après 50 s sans rien recevoir ; reconnexion immédiate au réveil du Mac (tic du minuteur en retard).
- Un appareil ouvre `GET /v1/relay/connect?host=<host_id>`.
- Authentification des deux côtés par défi : le relais envoie un nonce aléatoire de 32 octets, le client répond avec son jeton (jeton d'accès pour l'appareil, jeton d'hôte pour la machine) et une signature Ed25519 du nonce par sa clé (preuve de possession, nonce à usage unique).
- Le relais attribue un identifiant de canal de 16 octets à chaque appareil connecté et l'annonce à l'hôte par un message de contrôle texte `{"type":"open","channel":"…","device":"dev_…"}`.
- Ensuite toutes les trames sont binaires : côté hôte `[canal 16 octets][message Noise]`, côté appareil `[message Noise]`. Le relais ne fait que recopier.
- Le relais refuse un appareil si l'hôte n'appartient pas au même compte, est hors ligne, révoqué, ou si l'appareil n'est pas approuvé.
- Limites : 64 Kio par trame, 32 canaux par hôte, 8 connexions par appareil, débit par connexion (seau à jetons : appareil 8 Mio/s, rafale 32 Mio ; hôte 32 Mio/s, rafale 128 Mio, car il porte tous ses appareils), délai d'inactivité 90 s avec ping toutes les 30 s (un ping client prolonge aussi le délai).
- Écriture vers un appareil par une file dédiée (1024 trames) : un téléphone lent ne bloque jamais la socket de l'hôte ni les autres appareils ; file pleine, l'appareil est déconnecté et sa session mux reprend sur la socket suivante sans perte.
- Arrêt du service (nouvelle révision) : chaque socket reçoit une fermeture 1001 « going away » pour que hôtes et appareils se reconnectent aussitôt.
- Santé : `GET /livez` (processus et relais, sans base : sonde de vie), `GET /healthz` (base + compteurs du relais : sonde de disponibilité), `GET /metrics` (format Prometheus, agrégats uniquement).
- Aucune journalisation du contenu : seulement des compteurs (octets, trames, durée) par connexion.

### 2.3 Rôle du démon fondationd

Nouveau module `crates/fondation-remote/src/cloud_relay.rs` (routes locales `/api/cloud/*`) :
- clé Noise X25519 de l'hôte, générée au premier usage et stockée en `0600` dans le répertoire de données ; la clé Ed25519 d'identité existante (`HostIdentity`) sert aux signatures ;
- réglage « Make this environment available through Fondation Connect » (`cloud_relay_enabled`, désactivé par défaut) ;
- enregistrement de la machine comme hôte : demande d'hôte (`POST /v1/hosts/requests`) adressée à un e-mail (parité `t3 connect --for <email>`), ou enrôlement direct par le Mac du même utilisateur (appel local qui transmet en plus la racine de confiance du compte) ;
- connexion sortante au relais, réponse Noise, puis proxy de chaque flux vers sa propre API locale (`127.0.0.1:<port>`) : HTTP, SSE et WebSocket passent tels quels, sans que le reste du démon ne sache qu'il est joint par le relais ;
- vérification locale des certificats d'appareils (chaîne jusqu'à la racine épinglée), liste de révocation tirée du compte toutes les 60 s et poussée par le relais ;
- approbation locale optionnelle (« Require approval for new devices ») : réutilise `device_approval.rs` et le toast Mac existant.

### 2.3.1 Multiplexeur reprenable (mux v2)

Dans le canal Noise, chaque trame en clair vaut `[type u8][flux u32 BE][données]` : OPEN 1, DATA 2, CLOSE 3, CONTROL 4, ACK 5. En v1, un flux vivait dans un canal : toute coupure (Wi-Fi vers LTE, redéploiement du relais, app suspendue) tuait les requêtes en vol, la WebSocket d'événements, le terminal et l'aperçu du navigateur.

Mux v2 (`cloud_mux.rs`, `RelayMux.swift`) place une session au-dessus du canal :
- négociation dans la charge du message Noise 1 : `{"client":…,"mux":2,"resume":"<id>","rx":<n>}` ; le démon répond dans le message 2 `{"status":"ok","mux":2,"session":"<id>","resumed":true|false,"rx":<n>,"direct":{…}}`. Un démon sans v2 ne renvoie pas `mux` : l'appareil reste en v1 ;
- chaque trame fiable reçoit un numéro implicite et reste en mémoire jusqu'à l'ACK (u64 cumulatif, envoyé toutes les 32 trames ou 150 ms) ; fenêtre de 8 Mio non acquittés, au-delà les lecteurs de flux attendent ;
- reprise : chaque côté annonce ce qu'il a reçu, l'autre jette ce qui est acquis et renvoie le reste dans l'ordre. Aucune perte, aucun doublon ; les flux TCP au-dessus ne voient rien ;
- une session détachée attend son appareil 120 s (même appareil seulement), puis ses flux se ferment. Démon redémarré : `resumed:false`, l'appareil ferme ses flux locaux et l'app se reconnecte.

### 2.3.2 Chemin direct sur le réseau local (« Allow LAN connections »)

Parité T3 `serverExposureMode: network-accessible`, activé par défaut (`cloud.json`, `direct`), réglable dans Réglages > Fondation Connect sur le Mac (`POST /api/cloud/direct`). Le démon écoute en TCP sur le port HTTP + 2 (`cloud_direct.rs`), seulement une fois la machine liée et le relais activé. Trames `[longueur u32 BE][octets]` ; le client envoie `{"v":1,"device":"dev_…"}`, puis exactement la même poignée de main Noise_IK et le même mux v2 que par le relais (même vérification de certificat, même clé Noise). Une trame vide est un keepalive renvoyé en écho. Les adresses (LAN privées, puis tailnet 100.64/10) sont annoncées dans le message 2 ; l'appareil les essaie d'abord (1,5 s au plus, LAN seulement sur Wi-Fi ou Ethernet, tailnet seulement avec un VPN actif), puis passe au relais. La session passe librement d'un chemin à l'autre.

### 2.3.3 Rester joignable et lancement à distance

Parité T3 (son serveur tourne comme service de démarrage, `KeepAlive`). Réglages > Fondation Connect > « Keep reachable when Fondation is closed » installe l'agent utilisateur `~/Library/LaunchAgents/com.ultra.fondation.daemon.plist` : le démon embarqué de l'app, même répertoire de données, même port, `RunAtLoad`, `KeepAlive`, `ThrottleInterval` 5 s, `ProcessType` Interactive. L'app adopte ce démon au lancement (identité vérifiée) et ne le tue plus en quittant. Routes (par le même canal Noise, donc appareils approuvés seulement) : `GET /api/host/app` (`app_running`, `keep_reachable`, `launched_by`) et `POST /api/host/app/open` (`open -b com.ultra.fondation.mac`). Sur iOS, une machine qui ne répond pas affiche « Start Fondation on <Mac> », une machine joignable dont l'app est fermée affiche « Open Fondation on <Mac> », avec la progression (joindre le Mac, ouvrir l'app, attendre qu'elle tourne).

### 2.4 Apps Mac et iOS

Code partagé dans FondationKit (nouveaux fichiers `Account*.swift`) :
- `AccountCrypto.swift` : clés d'appareil (X25519 + Ed25519, CryptoKit), stockage trousseau, certificats, codes d'approbation ;
- `AccountNoise.swift` : Noise_IK_25519_ChaChaPoly_SHA256, initiateur (CryptoKit seulement) ;
- `AccountRelayTunnel.swift` : WebSocket relais, multiplexage de flux, proxy local `127.0.0.1:<port aléatoire>` (Network.framework) que le `FondationStoreViewModel` existant utilise comme URL de base ; aucune autre partie de l'app ne change ;
- `AccountAPI.swift` et `AccountStore.swift` : client du service, état observable (session, profil, machines, appareils, demandes d'hôte), rafraîchissement des jetons.

Mac (`apple/Apps/FondationMac/Sources/Account*.swift`) : page de réglages « Fondation Connect » dans « Connections » (compte, méthodes de connexion liées, cette machine sur le relais, appareils Fondation Connect avec Approve / Deny / Revoke, machines en attente, serveurs enregistrés). iOS (`apple/Apps/FondationMobile/Sources/MobileAccount*.swift`) : ligne « Fondation Account » dans Réglages, écran de connexion, page profil équivalente à T3ConnectProfilePage, section Machines waiting to join, alerte d'approbation, environnements du compte dans Environments.

### 2.5 Fonctions Connect ajoutées le 14 décembre 2026

**Webhooks tenus hors ligne.** Chaque machine reçoit une base publique `POST /v1/hooks/<host_id>/<jeton>` (`<jeton>` = jeton webhook de la tâche planifiée, `whk_…`). Le relais scelle aussitôt la requête (méthode, chemin, query, en-têtes utiles, corps en base64) pour la clé Noise X25519 de la machine : boîte scellée `Noise_N_25519_AESGCM_SHA256`, prologue `fondation-webhook/1\n<host_id>`, message de poignée de main de 48 octets puis tranches de transport d'au plus 60 000 octets préfixées de leur longueur (u32 BE). Le relais ne garde jamais le clair : il stocke le scellé dans `webhook_queue`. Si la machine est en ligne, il pousse `{"type":"webhook","id":N,"sealed":"<b64url>","created_ms":…}` sur le WebSocket hôte et attend `{"type":"webhook_ack","id":N,"status":…}` jusqu'à 8 s : réponse `200 {status:"delivered", result}`. Sinon `202 {status:"queued", id, expires_at, online}`. À la reconnexion (`ready`), une pompe par machine rejoue la file dans l'ordre des id, un message à la fois, et supprime chaque entrée sur accusé. Le démon ouvre la boîte (`cloud_webhooks.rs`), la livre à sa route locale `/api/hooks/<jeton>` (en-tête `x-fondation-connect-webhook: <id>`) puis accuse réception ; un registre `cloud_webhooks.json` garde les id vus 25 h et rend chaque id au plus une fois (pas de doublon si l'accusé se perd). La signature HMAC configurée sur la tâche (`x-hub-signature-256` par défaut) est vérifiée par le démon sur le corps d'origine, inchangé. Limites : 24 h (`WEBHOOK_TTL_SECONDS`), 256 Kio par requête (`WEBHOOK_MAX_BODY`, `413 too_large`), 500 en attente par machine (`WEBHOOK_MAX_QUEUED`, `429 queue_full`), 120 requêtes par minute et par machine (`429 rate_limited`), `404 unknown_environment` pour une machine absente ou révoquée.

**Liaison par code (CLI).** `fondationd connect link` demande `POST /v1/hosts/link` (preuve de possession `host-link`) et affiche le code d'approbation des clés de la machine (`XXXX-XXXX`, 10 min). Un appareil approuvé le tape dans Settings > Fondation Connect > Link a machine (Mac) ou Fondation Account > Link a machine (iOS) : `GET /v1/host-links/{code}` rend les clés, l'app vérifie que leur hachage redonne le code, signe le certificat d'hôte et appelle `POST /v1/host-links/{code}/approve`. `fondationd connect status` lit `/api/cloud/status` du démon et dit l'état et l'étape suivante ; `fondationd connect unlink` appelle `DELETE /v1/hosts/me` (jeton d'hôte) puis oublie la liaison locale (`--local` : oubli local seul, la place reste prise).

**Places de machines.** `MAX_HOSTS_PER_ACCOUNT` (10 par défaut). Enrôlement, approbation de demande ou de code au-delà : `409 host_limit`. `GET /v1/hosts` rend `host_limit` et `hosts_used`. Désenregistrer (`DELETE /v1/hosts/{id}` ou `DELETE /v1/hosts/me`) révoque le jeton d'hôte, vide sa file de webhooks, envoie `{"type":"host_removed"}` puis ferme le WebSocket hôte et toutes les sessions d'appareils ; le démon passe à `revoked` aussitôt.

**Notifications push vers le mobile (0.1.6).** Parité T3 Connect : un tour fini, échoué ou en attente d'approbation ou de réponse arrive sur l'iPhone même app fermée ou loin du Mac.

- L'app iOS demande son jeton APNs et l'enregistre comme appareil connecté du compte (`POST /v1/devices/push-token {token, sandbox}`) ; `sandbox` vient du profil de l'app (`aps-environment`). Un jeton qui change remplace l'ancien ; un jeton vu sur une autre ligne d'appareil y est retiré. Déconnexion (`POST /v1/auth/logout`), révocation de l'appareil et `DELETE /v1/devices/push-token` l'effacent ; un appareil sans session vivante ne reçoit plus rien.
- Une Live Activity en cours enregistre son propre jeton par fil (`POST /v1/devices/activity-token {thread_id, token, sandbox}`, 12 h au plus).
- Le démon (`mobile_push.rs`) suit les états des fils comme `NoticeThreadWatcher`, se tait tant qu'une app est au premier plan (présence `notice_presence.rs` : Mac au premier plan et actif, ou téléphone ouvert), lit les préférences que chaque téléphone a enregistrées auprès de lui (`notifications.devices.<id>` : événements, « Only when a thread needs you », projets et fils en sourdine, heures calmes, « Show thread titles », identifiant d'appareil du compte), puis demande `POST /v1/hosts/me/push` avec son jeton d'hôte. Le texte est générique (« Turn finished in <projet> ») sauf si ce téléphone a choisi d'afficher les titres ; jamais de contenu de conversation ni de message d'erreur.
- Le service envoie par APNs (HTTP/2, jeton ES256 de la clé .p8, renouvelé toutes les 50 min) : passerelle sandbox ou production selon le jeton, `apns-collapse-id` = clé de notice (`finished:<fil>`), `thread-id` = fil, catégorie avec actions (Approve, Deny, Reply). `410 Unregistered` ou `BadDeviceToken` sur les deux passerelles : jeton supprimé ; un jeton qui ne marche que sur l'autre passerelle y bascule. Les Live Activities reçoivent `apns-push-type: liveactivity` (mise à jour « Needs your answer », « Working », fin « Finished » ou « Failed »).
- Le téléphone en arrière-plan laisse ces alertes au push (`NoticePreferences.remoteCategories`) quand le démon annonce `remote_push` dans sa présence : pas de double notification.
- Éteint tant que `APNS_KEY_ID`, `APNS_TEAM_ID` et `APNS_KEY_P8` (le .p8, PEM ou PEM en base64 ; `APNS_PRIVATE_KEY` reste lu) ne sont pas fournis ; `APNS_TOPIC` vaut `com.ultra.fondation.mobile` par défaut. Sans clé : `503 push_not_configured`, `push_configured: false`, et les apps notifient en local tant qu'elles sont connectées. Mise en route : `services/account/infra/set-apns-key.sh <KEY_ID> <AuthKey.p8>`.

## 3. Sécurité

### 3.1 Modèle de menace

On veut que le vol complet du cloud (base, relais, clés du service) ne donne accès à aucune machine ni à aucun fil. Le cloud reste un point de déni de service et voit des métadonnées (qui se connecte à quoi, quand, combien d'octets).

### 3.2 Clés

| Clé | Type | Où |
|---|---|---|
| Clé Noise d'appareil | X25519 | Trousseau (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, non synchronisée iCloud). La Secure Enclave ne gère que P-256 : elle protège en option une clé d'enveloppe qui chiffre ces clés au repos (étape 2, voir 3.9). |
| Clé de signature d'appareil | Ed25519 | Trousseau, mêmes attributs |
| Clé Noise d'hôte | X25519 | Fichier `0600` dans le répertoire de données du démon |
| Clé d'identité d'hôte | Ed25519 | `HostIdentity` existante, fichier `0600` |
| Clé de signature des jetons | Ed25519 | Key Vault (secret), deux clés actives pendant une rotation (`kid`) |

Les clés privées d'appareil et d'hôte ne quittent jamais leur machine. Le cloud ne stocke que les clés publiques.

### 3.3 Certificats et racine de confiance

- Identifiants dérivés des clés : `dev_<24 hex de SHA-256(clé de signature)>`, `host_<…>`.
- Certificat d'appareil : texte canonique `fondation-device-cert/1` (id, clé Noise, clé de signature, émetteur) signé en Ed25519 par l'émetteur.
- Le premier appareil d'un compte signe son propre certificat : c'est la racine du compte. Empreinte de racine : 16 hex de SHA-256(clé de signature racine), affichée dans le profil.
- Tout autre appareil n'est valide que si un appareil déjà approuvé a signé son certificat (chaîne vérifiée jusqu'à la racine par le serveur, par le démon et par les apps).
- Certificat d'hôte : `fondation-host-cert/1`, signé par l'appareil qui ajoute la machine.
- Le démon épingle la racine localement : par l'appel local du Mac (canal de confiance), ou par l'option `--root <empreinte>` d'une demande d'hôte. Sans cette option, la racine reçue à l'approbation est épinglée à la première utilisation (même niveau que T3) et affichée pour comparaison.
- Un cloud compromis peut fabriquer un faux appareil dans sa base, mais pas un certificat signé par un appareil approuvé : le démon refuse la poignée de main Noise de ce faux appareil.

### 3.4 Approbation d'un nouvel appareil

1. Le nouvel appareil se connecte (n'importe quelle méthode) et envoie ses deux clés publiques et une preuve de possession. Le compte existe déjà : l'appareil reste `pending`, avec une session limitée à la lecture de son propre statut.
2. Il affiche le code `XXXX-XXXX` dérivé de ses clés (premiers 40 bits de SHA-256, base32 Crockford, même format que T3).
3. Un appareil approuvé voit la demande (Mac : « Fondation Connect devices », iOS : profil), recalcule le code à partir des clés reçues et ne propose `Approve` que si le calcul local correspond à ce que montre la liste ; la personne compare avec l'écran du nouvel appareil.
4. `Approve` signe le certificat du nouvel appareil ; le serveur vérifie la signature avant de passer l'appareil à `approved`. Un cloud qui substitue une clé change le code : la personne voit la différence.
5. Option côté machine (parité T3 « Require approval for new devices ») : même approuvé sur le compte, un appareil attend encore l'accord d'un appareil déjà connecté à cette machine (toast Mac existant, alerte iOS `Approve this device?`).

### 3.5 Révocation et rotation

- Révocation d'appareil : signée par un appareil approuvé (`fondation-revoke/1`), elle révoque ses sessions, ferme ses connexions relais et est poussée aux hôtes en ligne. Les hôtes tirent aussi la liste toutes les 60 s. Un démon accepte toute révocation venue du cloud (elle ne peut que retirer des droits).
- Désenregistrement d'un hôte (`Deregister`) : l'hôte passe `revoked`, le relais le déconnecte, son jeton d'hôte est invalidé.
- Rotation des clés d'appareil ou d'hôte : nouveau certificat signé par l'ancienne clé de signature puis approuvé comme un nouvel appareil sans saisie de code (même titulaire prouvé).
- Rotation de la clé de jetons : nouvelle clé avec un nouveau `kid`, l'ancienne reste acceptée 15 minutes (durée max d'un jeton d'accès), puis retirée.

### 3.6 Sessions

- Jeton d'accès : JWT EdDSA, 10 minutes, `sub` = compte, `did` = appareil, `sid` = session, `st` = statut d'appareil.
- Jeton de rafraîchissement : 32 octets aléatoires, seul son SHA-256 est stocké, 30 jours, tourné à chaque usage. Réutilisation d'un jeton déjà tourné : toute la famille de sessions est révoquée et l'événement est journalisé (détection de vol).
- Côté apps : jetons dans le trousseau, rafraîchissement 60 s avant l'expiration.

### 3.7 Rejeu

- Noise : clés éphémères par poignée de main, compteurs de nonces stricts en transport ; une trame rejouée échoue au déchiffrement et ferme le canal.
- Défi relais : nonce de 32 octets par connexion, signé avec le contexte `fondation-pop/1` ; jamais réutilisable.
- Lien magique, code e-mail, état OAuth, code de connexion GitHub, défi WebAuthn : usage unique (`used_at` mis à jour dans la même requête que la vérification), durée courte, seul le hachage est stocké.
- Passkeys : compteur de signatures vérifié, défi lié à la session.
- Sign in with Apple : `nonce` (SHA-256 du nonce brut de l'app) vérifié, `exp`, `iss`, `aud`.

### 3.8 Limites de débit et audit

- Seau à jetons par adresse IP et par compte : `POST /v1/auth/email/start` 5 par heure et par adresse e-mail, 20 par heure et par IP ; vérifications de code 5 essais par défi ; autres routes d'authentification 30 par minute et par IP ; API authentifiée 300 par minute et par compte.
- Journal d'audit en base (`audit_log`) : connexion, liaison ou retrait d'une méthode, approbation, refus, révocation, demande d'hôte, ajout ou désenregistrement de machine, réutilisation d'un jeton de rafraîchissement. Jamais de secret ni de contenu.
- Logs du service : zerolog JSON (événements en snake_case, `request_id`, `user_id` = id de compte, jamais d'e-mail, de jeton ou de clé privée).

### 3.9 Aucune donnée de fil dans le cloud

Le cloud stocke : comptes, identités de connexion, clés publiques, certificats, sessions (hachées), machines, audit. Il ne stocke ni ne journalise aucun contenu de fil, de prompt, de fichier ou de terminal : ces données ne traversent le relais que chiffrées par Noise, de bout en bout.

Étape 2 (hors première version) : clé d'enveloppe P-256 en Secure Enclave, notifications push chiffrées de bout en bout (équivalent des Live Activities T3), réponses de webhooks mises en attente chiffrées.

## 4. Connexions

Toutes les méthodes aboutissent au même résultat : un compte, un appareil (clés publiques), une session. Une identité (`provider`, `subject`) n'appartient qu'à un compte. Aucune fusion automatique par adresse e-mail : lier une méthode se fait connecté (`Link another method`), et une identité déjà prise ailleurs rend `409`.

- **Lien magique e-mail** : `POST /v1/auth/email/start {email}` rend toujours `202` (aucune fuite d'existence de compte). Le message contient un lien `https://<domaine>/auth/email?token=…` (universal link vers l'app) et un code à 8 chiffres pour saisir sur un autre appareil. Jeton de 32 octets, code limité à 5 essais, 15 minutes, usage unique. En local, les messages sont écrits en `.eml` dans un dossier (jamais envoyés). En production : Azure Communication Services Email (SMTP).
- **Sign in with Apple** : l'app obtient un `identityToken` (AuthenticationServices) avec `nonce = SHA-256(nonce brut)`. Le serveur vérifie la signature RS256 avec les clés JWKS d'Apple (cache 1 h, rechargement sur `kid` inconnu), `iss = https://appleid.apple.com`, `aud` dans la liste des bundle ids, `exp`, `nonce`. Sujet = `sub`.
- **Passkeys (WebAuthn)** : bibliothèque `go-webauthn`. RP ID = domaine du service, domaine associé `webcredentials:<domaine>` dans les deux apps et `apple-app-site-association` servi par le service. Connexion par identifiants découvrables (sans nom d'utilisateur). Enregistrement d'une passkey seulement connecté.
- **GitHub OAuth** : `ASWebAuthenticationSession` ouvre `GET /v1/auth/github/start` (état aléatoire et PKCE S256 stockés hachés), GitHub rappelle `/v1/auth/github/callback`, le serveur échange le code, lit `/user` et `/user/emails` (e-mail vérifié principal), puis redirige vers `fondation://auth/github?code=<code à usage unique, 2 min>` que l'app échange (`POST /v1/auth/exchange`) avec ses clés d'appareil.

## 5. Modèle de données

Migrations : `services/account/internal/db/migrations/`.

- `accounts` : id, nom affiché, e-mail principal, appareil racine.
- `identities` : compte, `provider` (apple, github, email, passkey), `subject`, e-mail, libellé, dates. Unicité (`provider`, `subject`).
- `passkey_credentials` : identifiant de credential, credential sérialisée (clé publique COSE, compteur), nom.
- `auth_challenges` : défis à usage unique (lien magique, code, état OAuth, session WebAuthn, code de connexion), hachage du secret, essais, expiration, `used_at`.
- `devices` : id dérivé, compte, nom, plateforme, clés publiques, statut (`pending`, `approved`, `denied`, `revoked`), émetteur, signature du certificat, signature de révocation, dates, dernière IP vue.
- `sessions` : compte, appareil, famille, hachage du jeton de rafraîchissement, expiration, rotation, révocation.
- `hosts` : id dérivé, compte, nom, OS, architecture, clés publiques, statut (`pending`, `approved`, `rejected`, `revoked`), hachage du jeton d'hôte, émetteur et signature du certificat, IP de la demande, dates.
- `audit_log` : compte, acteur, action, cible, IP, métadonnées, date.
- `host_links` (0002) : code, machine, clés, hachage du jeton d'hôte, IP, expiration (10 min).
- `webhook_queue` (0002) : id croissant, machine (suppression en cascade), scellé, taille, création, expiration.
- `devices.push_token`, `devices.push_sandbox` (0002) : jeton APNs facultatif de l'appareil ; `devices.push_updated_at` (0005).
- `live_activity_tokens` (0005) : appareil (suppression en cascade), fil, jeton, passerelle, expiration (12 h).

## 6. API

Préfixe `/v1`, JSON. Authentification `Authorization: Bearer <jeton d'accès>` sauf mention.

| Méthode et chemin | Rôle |
|---|---|
| `POST /auth/email/start` | Envoie le lien magique et le code |
| `POST /auth/email/verify` | `{token}` ou `{email, code}` + appareil → session |
| `POST /auth/apple` | `{identity_token, nonce, full_name?}` + appareil → session |
| `GET /auth/github/start` | Redirection vers GitHub |
| `GET /auth/github/callback` | Échange du code, redirection vers l'app |
| `POST /auth/exchange` | Code de connexion à usage unique + appareil → session |
| `POST /auth/passkey/login/begin`, `/finish` | Connexion par passkey |
| `POST /auth/refresh` | Rotation du jeton de rafraîchissement |
| `POST /auth/logout` | Révoque la session courante |
| `GET /account` | Profil, méthodes liées, empreinte de racine |
| `PATCH /account` | Nom affiché |
| `POST /account/link/{email,apple,github,passkey}` | Lier une méthode |
| `DELETE /account/identities/{id}` | Retirer une méthode (jamais la dernière) |
| `GET /devices` | Appareils du compte avec certificats |
| `POST /devices/{id}/approve` | `{cert_sig}` signé par l'appareil appelant |
| `POST /devices/{id}/deny` | Refus |
| `POST /devices/{id}/revoke` | `{revocation_sig, at}` |
| `GET /hosts` | Machines enregistrées avec certificats et état relais |
| `DELETE /hosts/{id}` | Deregister |
| `GET /host-requests` | Machines en attente |
| `POST /host-requests/{id}/approve` | `{cert_sig}` (signature du certificat d'hôte) |
| `POST /host-requests/{id}/reject` | Refus |
| `POST /hosts/requests` | (machine, sans compte) demande d'hôte `{address, name, os, arch, version, noise_pub, sign_pub, pop}` → `{request_id, host_token, code}` |
| `POST /hosts/enroll` | (machine, jeton d'accès d'un appareil approuvé transmis localement par le Mac) enrôlement direct |
| `GET /hosts/me` | (jeton d'hôte) statut, certificat, appareils du compte |
| `GET /relay/host`, `GET /relay/connect` | WebSockets du relais |
| `POST /hosts/link` | (machine, sans compte) code de liaison pour `fondationd connect link` → `{host_id, host_token, code, expires_at}` |
| `GET /host-links/{code}` | Machine qui attend avec ce code (clés, `host_limit`, `hosts_used`) |
| `POST /host-links/{code}/approve` | `{cert_sig}` : ajoute la machine dans une place libre |
| `DELETE /hosts/me` | (jeton d'hôte) `fondationd connect unlink` : révoque et libère la place |
| `GET /hosts/me/connect` | (jeton d'hôte) base webhook, file, limites, places, `push_configured` |
| `POST /hooks/{host}/{token}` | (public) webhook scellé pour la machine : `200 delivered`, `202 queued`, `404`, `413`, `429` |
| `POST /devices/push-token` | `{token, sandbox}` : jeton APNs de l'appareil ; `token` vide l'efface → `{saved, push_configured}` |
| `DELETE /devices/push-token` | Efface le jeton APNs de l'appareil |
| `POST /devices/activity-token` | `{thread_id, token, sandbox}` : jeton de la Live Activity d'un fil ; `token` vide l'efface |
| `POST /hosts/me/push` | (jeton d'hôte) `{kind, title, body, thread_id, notice_key, occurrence, devices[], silent, activity?}` → `{sent, devices, removed, activities_sent}` ; `503 push_not_configured` sans clé APNs, `429` au-delà de 120 par minute |
| `GET /healthz` | Santé (sans authentification) |
| `GET /auth/providers` | (sans authentification) méthodes offertes `{email, apple, github, passkey}` ; les apps masquent GitHub tant que `github` est faux (client id vide ou secret `not-configured`) |
| `GET /test/mailbox?email=` | Mode test explicite seulement (`MAIL_TEST_DOMAIN` et `MAIL_TEST_KEY`, sinon 404) : dernier message gardé pour une adresse du domaine de test, avec `Authorization: Bearer <mail-test-key>`. Ces adresses ne passent jamais par ACS |
| `GET /updates/{channel}/{file}` | (sans authentification) redirection 302 vers le conteneur Blob `updates` : emplacement réservé au manifeste signé de version de fondationd et à ses artefacts ; 404 `not_configured` tant que `UPDATES_BASE_URL` est vide ; noms limités à `[A-Za-z0-9._-]` |

Côté démon (local, non exposé par le relais) : `GET /api/cloud/status` (avec `webhooks` et `account`), `POST /api/cloud/enabled`, `POST /api/cloud/request`, `POST /api/cloud/enroll`, `POST /api/cloud/forget`, `POST /api/cloud/link-code`, `POST /api/cloud/unlink`.

Messages texte du WebSocket hôte ajoutés (le mux v2 et la compatibilité v1 ne changent pas) : relais vers machine `webhook`, `host_removed` ; machine vers relais `webhook_ack`.

## 7. Plan de tests

- Go, unitaires : certificats et chaînes (vecteurs croisés avec Rust et Swift), codes d'approbation, JWT, limites de débit, vérification Apple (clé RSA de test, JWKS servi par `httptest`), GitHub (serveur OAuth factice `httptest`), WebAuthn (authentificateur virtuel en test : clé P-256 générée, attestation `none`).
- Go, intégration contre Postgres local en container (`fondation-account-db`) : parcours complet lien magique, premier appareil racine, deuxième appareil en attente puis approuvé, rejet d'une signature fausse, rotation et réutilisation du jeton de rafraîchissement, demande d'hôte et approbation, relais (deux WebSockets, trames opaques recopiées, refus d'un appareil d'un autre compte).
- Rust : Noise IK (réponse à un initiateur `snow`), vérification de certificats, multiplexage de flux, refus d'un appareil non signé ; test de bout en bout avec un service de compte simulé.
- Swift : vecteurs Noise produits par Rust, codes d'approbation identiques.
- Bout en bout local : service + Postgres en containers, démon privé avec le relais activé, Mac qui enrôle la machine et approuve l'iPhone, simulateur « iPhone » qui joint le démon uniquement par le relais (le démon n'est jamais donné à l'app).

## 8. Déploiement Azure

Fichiers : `services/account/infra/main.bicep`, `services/account/infra/README.md`. Groupe de ressources dédié `fondation-account`, région westus3 (westus2 refuse tout provisionnement pour cet abonnement), base en centralus.

- Azure Container Apps (profil Consumption), 1 réplique minimum (le relais garde des WebSockets), 1 maximum en première version (l'état du relais est en mémoire ; au-delà, routage par `host_id` entre répliques).
- Domaine par défaut `*.azurecontainerapps.io` : il porte l'API, le relais, le RP ID WebAuthn (l'hôte complet) et `apple-app-site-association`. Aucun domaine acheté.
- Azure Database for PostgreSQL Flexible Server, Burstable B1ms, centralus (seule région proche qui accepte la série B pour cet abonnement), 32 Gio, sauvegardes gérées 7 jours, pare-feu « services Azure », TLS obligatoire, extension `CITEXT` autorisée.
- Key Vault (RBAC) : `database-url`, `token-signing-key`, `acs-connection-string`, `github-client-secret`, `mail-test-key`. L'app les lit par identité managée affectée par l'utilisateur ; l'opérateur a le rôle Secrets Officer. Aucun secret dans le repo ni dans les paramètres versionnés.
- Azure Container Registry Basic pour l'image (`fondation-account:<version>`, construite par `az acr build`).
- Log Analytics (plafond 0,1 Gio par jour) pour les logs JSON zerolog.
- Azure Communication Services Email, domaine géré par Azure (`DoNotReply@<id>.azurecomm.net`), envoi par l'API REST signée HMAC. `MAIL_ALLOWLIST` limite les destinataires à l'adresse de test tant que le service n'est pas ouvert.
- Compte de stockage Standard LRS, conteneur `updates` en lecture publique (clé partagée désactivée) : emplacement du manifeste signé de mise à jour de fondationd et des artefacts, servi par `GET /v1/updates/{channel}/{file}`. Non branché sur le démon pour l'instant.

### 8.1 État réel (13 décembre 2026)

En ligne : `https://fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io`, image `0.1.1`, migration `0001_init.sql` appliquée, `GET /healthz` à 200. PostgreSQL B1ms `fondacct-pg-6sjx2f` en centralus. `apple-app-site-association` liste `M968YV4J8W.com.ultra.fondation.mobile` et `M968YV4J8W.com.ultra.fondation.mac`. GitHub désactivé (`github: false`) en attendant l'OAuth App. `MAIL_ALLOWLIST` = `pending@invalid.invalid` : aucun e-mail réel ne part ; mode test sur `fondation-test.invalid`.

Prouvé contre l'URL publique (`AccountRelayE2ETests`) : inscription par code e-mail (mode test), Mac racine, enrôlement d'un fondationd privé, relais en ligne, iPhone en attente puis approuvé par le Mac, tunnel Noise scellé jusqu'au démon, projets visibles, routes de compte du démon refusées par le relais (403), révocation.

Reste : enregistrement des capacités Sign in with Apple et Associated Domains sur les App IDs (premier build signé depuis la session Xcode de Quentin), OAuth App GitHub, adresse de test réelle. Détails dans `infra/README.md`.

### 8.2 Coût réel estimé (prix publics, 13 décembre 2026)

| Poste | Hypothèse | USD par mois |
|---|---|---|
| PostgreSQL Flexible B1ms centralus | 0,0192 USD/h | 14,0 |
| Stockage Postgres | 32 Gio | 3,7 |
| Container Registry Basic | | 5,1 |
| Container Apps | 0,25 vCPU, 0,5 Gio, 1 réplique continue, après l'offre gratuite ; tarif inactif au repos | 4,3 (inactif) à 14,3 (actif en continu) |
| Key Vault, Log Analytics (plafond 0,1 Gio par jour), stockage `updates`, ACS | | moins de 1 |
| **Total** | | **environ 27 ; plafond théorique 37** |

Le trafic relais sortant est facturé au-delà de 100 Gio par mois (environ 0,087 USD par Gio).

## 9. Lignes CSV « T3 Connect » concernées

Lignes aujourd'hui marquées VOLONTAIREMENT DIFFÉRENT ou IMPOSSIBLE à cause de l'absence de compte cloud, et que ce système permet de passer en IDENTIQUE une fois prouvées :

- iOS (`ios-done.csv`) : IOS-0035 (SettingsAuth), IOS-0089 (ConnectOnboarding), IOS-0186 à IOS-0189 (ConnectOnboarding), IOS-0190 à IOS-0195 (Machines waiting to join), IOS-0196 à IOS-0202 (Registered servers, Deregister), IOS-0215 (Managed by <relay>), IOS-0250 (Welcome, Sign in once…), IOS-0706 (Refresh cloud environments), IOS-0769 (T3 Account dans Réglages). IOS-0701 relève de la politique gérée du démon (section 1.5), pas de ce service.
- Notifications push par le relais (IOS-0721, IOS-0724, IOS-0725, IOS-0727, IOS-0729, IOS-0733) : construites le 15 décembre 2026 (service 0.1.6, `mobile_push.rs`, `MobilePush.swift`) ; elles restent éteintes jusqu'à la clé APNs, puis à prouver sur un iPhone.
- Mac réglages (`settings-done.csv`) : « T3 Connect: Enable T3 Connect, Sign in, Manage tunnels », « Require approval for new T3 Connect devices », « T3 Connect devices list (Approve / Deny / Revoke) ». « Hold webhook requests while offline » est fait (section 2.5). « Publish agent activity to mobile clients » : push par le compte (`mobile_push.rs`), éteint sans clé APNs.
- Mac premier lancement (`panels-pages-done.csv`) : « Sign in with GitHub / Google / email / passkey » (Google remplacé par Apple, décision de Quentin), « Check / Set up / Sign in to T3 Connect ».
- Mac shell (`shell-done.csv`) : « T3 Connect onboarding: Publish / Connect devices / Require approval ».

Registres `docs-spec/parity/` (14 décembre 2026) : les lignes `impossible` des surfaces environnements, panneau/devices, panneau/diff et shell (hors invités) et les 4 lignes iOS `state` sont passées en `prouvé` ou `diff-voulue` (« équivalent Fondation Connect »), décisions dans `mac-overrides.tsv` et `ios-overrides.tsv` ; menus et onboarding passent `ouvert`. Preuves locales : `~/Library/Application Support/Fondation-backups/proof-connect-2026-12-14/`.

La liste exacte des lignes effectivement passées, avec leurs preuves, est dans le rapport final et dans les CSV (nouvelles lignes « remplace la ligne précédente »).
