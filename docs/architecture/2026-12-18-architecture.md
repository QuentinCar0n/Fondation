# Architecture de Fondation

Date : 2026-12-18. Branche : `feat/bots`, avec le travail non commité du jour (jetons clients `fct_`, `local_guard/`, `PairedClientAuth.swift`). Lecture seule : ce document décrit le code tel qu'il est, il ne fixe rien. Les chemins sont relatifs à la racine du dépôt. Les numéros de ligne datent de ce jour et bougeront.

Schéma : `docs/architecture/architecture.html` (diagramme global et séquence du flux (a)).

## 1. Vue d'ensemble

Fondation est un plan de contrôle local pour agents de code : un démon Rust, `fondationd`, lance Claude Code, Codex et les agents ACP dans les projets de l'utilisateur et garde chaque fil, tour, diff, terminal et approbation dans une base SQLite locale (`README.md:21-23`, `crates/fondation-store/src/lib.rs:504-507`). Le démon expose une API HTTP et deux WebSockets (`/ws` binaire, `/ws-json`) construits par `build_router` (`crates/fondation-remote/src/lib.rs:1858`, `:2097-2098`). Deux apps SwiftUI, Mac et iPhone/iPad, partagent le paquet `FondationKit` et son unique store `FondationStoreViewModel` (`apple/Packages/FondationKit/Sources/FondationKit/FondationAPI.swift:15`). Toute écriture passe par une fonction pure `decide(state, command, now)` (`crates/fondation-orchestrator/src/lib.rs:340`), puis par un journal d'événements append-only et des projections dans la même transaction (`crates/fondation-store/src/lib.rs:691`, `:760`). Chaque événement validé part sur un bus `broadcast` (`crates/fondation-remote/src/lib.rs:358`, `:865-867`) que chaque WebSocket client relaie. L'iPhone joint le Mac en direct (LAN ou Tailscale, jeton client) ou par Fondation Connect : un canal Noise_IK de bout en bout porté par un relais Go sur Azure, ou par un lien TCP direct sur le LAN (`crates/fondation-remote/src/cloud_relay.rs:39`, `apple/Packages/FondationKit/Sources/FondationKit/AccountRelayTunnel.swift:1-30`). Les notifications en arrière-plan passent par ce même service de compte, qui parle à APNs (`crates/fondation-remote/src/mobile_push.rs:1-26`). Autour de ce cœur gravitent des fonctions de frontière (bots, GitHub, usage, voix, simulateurs) et des extensions (bureau à distance, automations, santé), tranchées par l'audit du 2026-12-17 (`docs/audits/2026-12-17-core-extensions-audit.md`).

## 2. Composants

### 2.1 Crates Rust

Lignes : `wc -l` de tous les `.rs` de la crate, tests compris, mesuré le 2026-12-18. Dépendances internes : lues dans chaque `Cargo.toml`.

| Crate | Responsabilité | Modules principaux | Dépendances internes | Lignes |
|---|---|---|---|---|
| `fondation-protocol` | Types du domaine et protocole filaire | `lib.rs` (`AuthScope` `:16`, `OrchestrationCommand` `:1449`, `DomainEvent` `:1763`, `OutboxEffect` `:1838`, `PROTOCOL_VERSION = 2` `:10`), `wire.rs` (msgpack nommé + zstd au-delà de 512 o, `negotiate_protocol` `:12`) | aucune | ~2 960 |
| `fondation-auth` | Identité de l'hôte, tickets d'appairage | `lib.rs` : `HostIdentity` Ed25519 (`:50-87`), `TicketStore` (`:158-194`), lien `fondation://pair` (`:198-243`) | protocol | ~400 |
| `fondation-orchestrator` | Machine d'état pure des fils et tours | `lib.rs` (`decide` `:340`, `decide_for_bot_runtime` `:352`), `thread_runs.rs` | protocol | ~5 830 |
| `fondation-store` | SQLite (journal, projections, kv), recherche tantivy, ledger d'usage | `lib.rs` (`open` `:504`, `commit_decision_with_fork` `:691`), `migrations.rs` (`PRAGMA user_version`), `usage.rs`, `usage_ledger.rs`, `bots.rs`, `bot_team.rs`, `automations.rs`, `state_index.rs` | protocol, orchestrator | ~8 930 |
| `fondation-git` | Git local (statut, diff, worktrees, checkpoints) et forge GitHub | `lib.rs`, `forge.rs`, `conflicts.rs`, `network.rs`, `sources.rs` | protocol, auth | ~6 470 |
| `fondation-pty` | Terminaux (portable-pty + vte), grille et diffs | `lib.rs` (`PtyManager` `:436`) | protocol | ~840 |
| `fondation-providers` | Trait `ProviderAdapter` et adaptateurs d'agents | `lib.rs` (`ProviderAdapter` `:185`), `claude*.rs`, `codex*.rs`, `acp*.rs`, `registry.rs`, `session_mcp.rs`, `model_catalog.rs`, `replay.rs` | protocol | ~16 650 |
| `fondation-mcp` | Serveur MCP du démon (`POST /mcp`) | `lib.rs` (`McpRuntimeBridge` `:11`, route `:671`) | aucune | ~810 |
| `fondation-browser` | Chromium headless piloté en CDP pour les aperçus | `lib.rs`, `page.rs`, `scripts.rs` (`crates/fondation-browser/src/lib.rs:1-8`) | aucune | ~2 990 |
| `fondation-update` | Manifestes signés Ed25519, canal GitHub Releases, installation atomique | `manifest.rs`, `fetch.rs` (`:134`), `install.rs` (`crates/fondation-update/src/lib.rs:1-6`) | aucune | ~1 420 |
| `fondation-bots` | Bots persistants : superviseur, boîte de réception, canaux, moteurs, ordinateur, proactif | `supervisor.rs`, `inbox.rs`, `channels/` (`telegram.rs`, `imessage.rs`, `hub.rs`), `engine_provider.rs`, `engine_native/`, `computer/`, `proactive/`, `approvals.rs`, `vm.rs` | protocol, store, orchestrator, providers | ~52 070 |
| `fondation-automations` | Jobs à modèle (correcteur d'issues nocturne) | `runner.rs`, `window.rs`, `store.rs`, `report.rs` (`crates/fondation-automations/src/lib.rs:1-2`) | store | ~5 560 |
| `fondation-remote` | Runtime central et serveur HTTP/WS, plus presque toutes les fonctions | `lib.rs` (4 596 lignes : `FondationRuntime` `:298`, `build_router` `:1858`, `serve_http` `:4227`, 78 `.merge(`), `local_guard*`, `connection_scopes.rs`, `wire_frames.rs`, `ws_outbound.rs`, `stream_deltas.rs`, `turn_effects.rs`, `cloud_relay*`, `cloud_mux.rs`, `cloud_direct.rs`, `cloud_webhooks.rs`, `mobile_push.rs`, `notice_presence.rs`, `bots_glue.rs`, `automations_glue.rs`, `schedule_options.rs`, `workflows_labs.rs`, `desktop/`, `mcp_bridge.rs`, `github_app.rs` (157 fichiers `.rs`) | les 12 autres crates sauf `fondationd`, plus `vendor/jumpspace-policy` (`crates/fondation-remote/Cargo.toml`) | ~114 240 (dont ~11 660 de `tests/`) |
| `fondationd` | Binaire démon et CLI | `main.rs` (`up`, `pair`, `doctor`, `service`, `thread`, `project`, `diagnostics`, `triage`, `bench`, `update`, `connect`, `import-settings` : `:63-160`), `data_dir_lock.rs`, `connect_cmd.rs`, `update_cmd.rs` | protocol, auth, store, providers, remote, update | ~3 430 |

Autre code Rust : `vendor/jumpspace-policy` (règles de l'encodeur Jumpspace, `crates/fondation-remote/Cargo.toml`, commentaire avant la dépendance).

### 2.2 Cibles Swift

| Cible | Type | Rôle | Lignes |
|---|---|---|---|
| `FondationMac` | app macOS 15 (`apple/Apps/FondationMac/project.yml`) | Interface Mac, supervise le démon embarqué (`DaemonSupervisor`, `apple/Apps/FondationMac/Sources/DaemonLauncher.swift:21`), LaunchAgent optionnel (`KeepReachableAgent.swift:12-40`), mises à jour Sparkle 2.11 | ~68 500 |
| `FondationMobile` | app iOS 18 (`apple/Apps/FondationMobile/project.yml`) | Interface iPhone/iPad, scan QR, push, Live Activities | ~67 200 (+ `Shared/` ~1 040, intents) |
| `FondationWidgets` | extension WidgetKit (`project.yml`, cible `FondationWidgets`) | Widgets Agents, Usage, widgets perso ; Live Activities de tour, dictée et bot (`apple/Apps/FondationMobile/Widgets/FondationWidgets.swift:10-19`) | ~640 |
| `FondationMobileTests`, `FondationMobileUITests` | tests | Tests unitaires et serveur de commandes XCUITest du banc E2E (`project.yml`) | |
| `FondationKit` | bibliothèque SwiftPM (`apple/Packages/FondationKit/Package.swift`) | Client partagé : store, API, modèles, vues, compte, Noise, relais | ~63 900 |
| `FondationSpeech` | bibliothèque SwiftPM | Moteurs de dictée, aussi utilisés par l'assistant `fondation-speech` (`Package.swift`, commentaire du produit) | ~2 430 |
| `FondationWidgetCore` | bibliothèque SwiftPM | Instantané partagé app/extension dans le groupe d'apps (`FondationWidgetCore/FondationWidgetSnapshot.swift:98-107`) | ~1 140 |
| `FondationComputerHelper` | paquet SwiftPM, app helper macOS | Capture d'écran, accessibilité, entrées, iMessage (`chat.db` en lecture), VM macOS des bots (`apple/Tools/FondationComputerHelper/Package.swift:1-12`) | ~24 300 |
| `FondationSpeechHelper` | exécutable `fondation-speech` | Dictée locale pour le démon | ~210 |
| `FondationReportPDF` | outil | Rendu PDF de rapports | ~110 |
| `FondationClientCoreFFI` | xcframework seul | Non suivi par git, référencé par aucun Swift ni `Package.swift` (section 9) | |

Fichier Swift compilé par le démon : `crates/fondation-remote/src/simstream.swift`, inclus par `include_str!` et compilé avec `xcrun swiftc` au premier usage pour diffuser un simulateur (`crates/fondation-remote/src/sim_stream.rs:6`, `:51`).

### 2.3 Pièces externes

- **CLI d'agents** : `claude -p --verbose --output-format stream-json` (`crates/fondation-providers/src/claude.rs:1`, `:146`), `codex app-server` en JSON-RPC 2.0 sur stdio (`crates/fondation-providers/src/codex.rs:1`), agents ACP (OpenCode, Gemini, Kiro, Pi...) en JSON-RPC sur stdio (`crates/fondation-providers/src/acp.rs:1`). Ces CLI parlent elles-mêmes aux API de leurs fournisseurs. Seul le moteur natif des bots appelle directement des API Anthropic ou compatibles OpenAI (`crates/fondation-bots/src/engine_native/`, `agent_loop.rs:136`).
- **Serveurs MCP donnés aux agents** : le serveur principal du démon `/mcp` (`crates/fondation-mcp/src/lib.rs:671`), plus par session `fondation-browser`, `fondation-devices`, `fondation-computer` (bots), `fondation-device` (connecteurs), OnePass, `fondation-memory`, `fondation-widgets`, `fondation-health` (`crates/fondation-remote/src/lib.rs:1314-1365`, `crates/fondation-providers/src/session_mcp.rs:1-13`).
- **Fondation Connect** : `services/account`, un binaire Go (API compte `/v1/...`, relais WebSocket `/v1/relay/{host,connect}`, push, webhooks retenus, liens invités), Postgres, sur Azure Container Apps (`services/account/internal/app/server.go:86-139`, `services/account/infra/README.md`, `docs/account/SPEC.md` section 2). URL par défaut : `crates/fondationd/src/connect_cmd.rs:11-13`, `AccountStore.swift:41`.
- **APNs** : appelé seulement par le service Go (HTTP/2, clé .p8, jeton ES256), alertes et Live Activities (`services/account/internal/apns/apns.go:1-7`, `:212-220`).
- **GitHub** : `gh` ou jeton personnel, ou la GitHub App de Fondation par code d'appareil, sans webhook (`docs/github-app.md:7-26`, `crates/fondation-remote/src/github_app.rs:1-18`). Mises à jour : GitHub Releases pour `fondationd` (`crates/fondation-update/src/fetch.rs:134`) et l'appcast Sparkle (`apple/Apps/FondationMac/InfoExtra.plist:18-19`).
- **Canaux de bots** : Telegram (long poll `getUpdates`, jamais de webhook, `crates/fondation-bots/src/channels/telegram_api.rs:1`, `:17`) et iMessage via le helper (`chat.db` en lecture, envoi AppleScript). Pas de Slack ni de Discord (`docs/bots/SPEC.md:21`, `crates/fondation-bots/src/channels/mod.rs:40`).
- **Tailscale** : détection passive d'une adresse 100.64.0.0/10 (`crates/fondation-remote/src/lib.rs:4254-4300`), hôte du lien d'appairage (`crates/fondationd/src/main.rs:723`), hôtes `*.ts.net` admis par la garde (`crates/fondation-remote/src/local_guard.rs:381`). Fondation ne pilote pas Tailscale, il s'en sert comme réseau.
- **Manifeste de modèles** : récupéré toutes les heures depuis le dépôt Fondation (`crates/fondation-providers/src/model_catalog.rs:21`, `crates/fondationd/src/main.rs:221-240`).

## 3. Processus et lieux d'exécution

**Sur le Mac**

- `FondationMac.app` : interface ; lance le démon embarqué `Contents/Helpers/fondationd up --port <p> --data-dir ~/Library/Application Support/Fondation`, port préféré 7480 (`apple/Apps/FondationMac/Sources/DaemonLauncher.swift:4-20`, `:52`, `:207`). En Debug : démon de développement sur 7433 (`DaemonLauncher.swift:90`).
- `fondationd` : un processus par dossier de données, verrou `daemon.lock` et fichier `daemon.json` (`crates/fondationd/src/data_dir_lock.rs:25-26`). Lancé par l'app, ou par le LaunchAgent `com.ultra.fondation.daemon` quand « Keep reachable » est actif (`KeepReachableAgent.swift:12-40`), ou à la main (`fondationd up`, défaut `127.0.0.1:7433`, `crates/fondationd/src/main.rs:66-73`).
- Processus enfants du démon : CLI d'agents (section 2.3), shells PTY (`crates/fondation-pty/src/lib.rs:436`), Chromium headless (`crates/fondation-browser/src/lib.rs:7-8`), `fondation-simstream <udid>` par simulateur suivi (`crates/fondation-remote/src/simstream.swift:1-4`).
- `FondationComputerHelper.app` : processus séparé ouvert par `/usr/bin/open` (`crates/fondation-bots/src/helper_launcher.rs:48`), joint par socket Unix `<data>/computer.sock` (bots, iMessage) et `<data>/desktop.sock` (bureau à distance) (`crates/fondation-bots/src/paths.rs:115-123`, `crates/fondation-remote/src/desktop/mod.rs:4-7`). L'app Mac y enregistre son démon enfant (`apple/Apps/FondationMac/Sources/DaemonHelperRegistration.swift:5-19`).

**Sur l'iPhone**

- `FondationMobile.app` : interface, `AccountRelayTunnel` (proxy `127.0.0.1:<port>` vers le canal Noise) dans le même processus (`AccountRelayTunnel.swift:1-30`).
- Extension `FondationWidgets` : widgets et Live Activities, lit l'instantané du groupe `group.com.ultra.fondation` (`apple/Apps/FondationMobile/project.yml`, commentaire de la cible).

**Dans le cloud**

- `services/account` sur Azure Container Apps (westus3, une réplique) et Postgres (`services/account/infra/README.md`).
- APNs (Apple), GitHub, API Telegram, API des fournisseurs d'IA (appelées par les CLI).

## 4. Transports et frontières de sécurité

### 4.1 Écoute HTTP/WS

- `fondationd up` écoute sur `127.0.0.1:7433` par défaut ; `--share` passe en `0.0.0.0` et imprime un lien d'appairage, jamais le jeton (`crates/fondationd/src/main.rs:666`, `:713-725`). L'app Mac utilise son propre port (7480 de préférence).
- `serve_http` ouvre le `TcpListener` et lance aussi le relais, le push et les planificateurs (`crates/fondation-remote/src/lib.rs:4227-4236`).
- Couches du routeur, de l'extérieur vers l'intérieur : `panic_guard::catch_panics`, `local_guard::enforce`, `observability::trace_http`, `faults::inject_faults`, `managed_policy::enforce`, `long_poll::no_store_by_default` (`lib.rs:2178-2189`).
- WebSockets : `/ws` (msgpack nommé, zstd niveau 1 au-delà de 512 o, `crates/fondation-protocol/src/wire.rs:32-77`) et `/ws-json` (`lib.rs:2097-2098`). Les deux apps n'utilisent que `/ws-json?stream_deltas=1` (`FondationAPI.swift:604-619`).
- File sortante par socket : 4 096 trames et 16 Mio, ping 25 s, coupure après 90 s d'inactivité (`crates/fondation-remote/src/ws_outbound.rs:30-67`).
- `Hello` négocie la version (1 à 2) et renvoie les scopes déjà accordés, sans rien accorder (`crates/fondation-remote/src/wire_frames.rs:34-51`, `connection_scopes.rs:42-55`). Les apps Swift ne l'envoient pas et lisent `GET /api/connection/scopes` (`FondationAPI+ClientPairing.swift:21-24`).

### 4.2 Garde locale (`local_guard`)

`Guard::admit` (`crates/fondation-remote/src/local_guard.rs:309-363`) applique dans l'ordre :

1. liste d'hôtes admis : noms loopback, IP littérales, `*.ts.net`, `FONDATION_ALLOWED_HOSTS` (`:378-383`) ;
2. contrôle d'`Origin` pour les méthodes non sûres et les upgrades WebSocket (`:324-331`) ;
3. `POST /api/pair/exchange` toujours ouvert (`:335-341`) ;
4. `Bearer fct_...` : jeton client vérifié, inconnu = 401 `client_revoked` (`:342-349`) ;
5. requête marquée tunnel Connect : admise en `Tunnel` (`:351`) ;
6. jeton d'API : admis en `Token` (`:354`) ;
7. requête locale, ou `GET/HEAD /api/health` : admise en `NoToken` (`:357-360`) ;
8. sinon 401.

Une requête est « locale » si le pair et l'en-tête `Host` sont loopback et qu'aucun `forwarded`, `x-forwarded-for` ou `tailscale-user-login` n'est présent (`:386-393`).

- **Jeton d'API** : `<data>/api-token`, 32 octets aléatoires en hex, mode 0600, comparé en temps constant (`local_guard.rs:52`, `:432-505`). L'app Mac le lit dans le dossier de son démon et ne l'envoie qu'à ce démon (`apple/Apps/FondationMac/Sources/LocalDaemonToken.swift:5-25`, `apple/Packages/FondationKit/Sources/FondationKit/LocalDaemonAuth.swift:32-79`).
- **Jetons clients (non commité)** : `fct_` + 64 hex, id `cli_<16hex>`, seul le SHA-256 est gardé dans `<data>/client-tokens.json` (0600) ; révocation par `CancellationToken`, qui ferme les WebSockets (code 1008) (`crates/fondation-remote/src/local_guard/client_tokens.rs:9-41`, `:136-210`, `ws_outbound.rs:277-289`). Politique par route : lectures ouvertes sauf terminal et fichiers de l'hôte, préfixes d'administration réservés à l'accès complet, `/api/pair*` interdit (`local_guard/client_routes.rs:1-120`).
- **Scopes de connexion** : 18 variantes d'`AuthScope` (`crates/fondation-protocol/src/lib.rs:16-35`) ; toute commande dispatchée demande `OrchestrationOperate`, les commandes réservées au démon sont refusées aux clients (`connection_scopes.rs:62-117`).
- **Preuve de présence** : clé P-256 Secure Enclave par appareil, défi de 60 s, grâce de 5 min, usage actuel `desktop` (`crates/fondation-remote/src/presence.rs:1-55`, `apple/Packages/FondationKit/Sources/FondationKit/PresenceKey.swift:85-121`).
- **Approbation d'appareil** : demandes en mémoire de 5 min, approbation réservée au jeton d'API (`crates/fondation-remote/src/device_approval.rs:32`, `:211-260`). Voir section 9 : ce chemin ne se déclenche jamais aujourd'hui.

### 4.3 Fondation Connect : relais et chemin LAN direct

- Canal `Noise_IK_25519_ChaChaPoly_SHA256`, démon répondeur avec `snow` (`crates/fondation-remote/src/cloud_relay.rs:39`, `:1395-1440`), iPhone et Mac initiateurs avec une implémentation CryptoKit maison épinglée sur des vecteurs `snow` (`apple/Packages/FondationKit/Sources/FondationKit/AccountNoise.swift:1-6`).
- Confiance : le certificat Ed25519 de l'appareil doit remonter à la racine du compte épinglée lors de la liaison du Mac, et sa clé Noise doit correspondre (`cloud_relay.rs:1407-1418`, `cloud_certs.rs:39-101`). Clé statique du démon : `<data>/cloud_noise.key` (`cloud_relay.rs:169-183`).
- Relais : le démon garde un WebSocket sortant vers `{account}/v1/relay/host` (`cloud_relay.rs:1068-1082`), l'appareil se connecte à `/v1/relay/connect` (`AccountRelayTunnel.swift:648`). Le relais ne copie que du chiffré (`services/account/internal/relay/relay.go:1-3`).
- Multiplexage v2 : trames OPEN, DATA, CLOSE, ACK, sessions reprenables, 8 Mio non acquittés, 120 s de grâce (`crates/fondation-remote/src/cloud_mux.rs:1-38`, miroir `RelayMux.swift:15-25`).
- Chemin LAN direct : TCP sur le port HTTP + 2, même Noise_IK et même mux, ouvert seulement quand le Mac est lié et que `direct` est actif, adresse annoncée dans le canal Noise (`crates/fondation-remote/src/cloud_direct.rs:1-19`, `:120-197`). L'iPhone essaie le LAN d'abord et lance le relais 250 ms plus tard (`AccountRelayTunnel.swift:20-24`).
- Côté démon, le tunnel aboutit à un second écouteur privé `127.0.0.1:0` qui sert le même `build_router` ; `mark_tunnel_peer` marque ces requêtes, la garde les admet en `Tunnel` (accès complet sans jeton) et `/api/cloud/*` y est bloqué (`cloud_relay.rs:885-976`).
- Webhooks retenus : `POST {account}/v1/hooks/{host}/{token}`, scellés en `Noise_N` vers la clé du Mac, gardés 24 h, puis rejoués sur `/api/hooks/{token}` (`crates/fondation-remote/src/cloud_webhooks.rs:4-60`, `:270-295`, `services/account/internal/app/connect.go:12-16`).
- Liens invités `/g/{token}` : servis par le relais, pas chiffrés de bout en bout (`services/account/internal/relay/guest.go:1-9`).

### 4.4 Chemin direct sans Connect

Avec `--share` ou derrière Tailscale, l'iPhone parle en HTTP/WS clair à `http://<hôte>:<port>` avec `Authorization: Bearer fct_...` (`apple/Packages/FondationKit/Sources/FondationKit/PairedClientAuth.swift:1-10`, `LocalDaemonAuth.swift:70`). Rien ne chiffre ce chemin hors Tailscale (section 9).

### 4.5 Push

Le démon ne parle jamais à APNs. `mobile_push` envoie `POST {account}/v1/hosts/me/push` avec `Authorization: Host <host_token>` ; le service Go envoie l'alerte ou la mise à jour de Live Activity (`crates/fondation-remote/src/mobile_push.rs:641-658`, `services/account/internal/app/push.go:69-73`). Aucun contenu de conversation ne quitte le Mac : texte générique, titre du fil seulement si le téléphone l'a demandé (`mobile_push.rs:13-17`, `:96-115`).

### 4.6 Trousseau (Keychain)

| Service | Contenu | Source |
|---|---|---|
| `com.ultra.fondation.vault` | jetons clients `fct_`, jetons d'hôtes sources, clé de dictée hébergée, `pair_code_<hôte>` | `AppleNativeHelpers.swift:224-243`, `PairedClientAuth.swift:104-138` |
| `fondation.account.device-keys` | clés X25519 et Ed25519 de l'appareil Connect, `AfterFirstUnlockThisDeviceOnly` | `AccountCrypto.swift:93`, `:122` |
| `fondation.account.session` | jetons de session du compte | `AccountStore.swift:106`, `:237` |
| `com.ultra.fondation.presence` | clé Secure Enclave | `PresenceKey.swift:69` |
| `com.ultra.fondation.speech` | clés d'API de dictée cloud | `FondationSpeech/CloudSpeech.swift:196` |
| `fondation.mobile.credentials` | jetons de forge sur iOS | `MobileSettingsSourceControl.swift:20` |
| `com.ultra.fondation.github-app` (démon) | jetons utilisateur de la GitHub App | `crates/fondation-remote/src/github_app.rs:7-9`, `:42` |
| coffre des connecteurs (démon) | secrets, jeton Telegram | `crates/fondation-remote/Cargo.toml` (`security-framework`), `crates/fondation-remote/src/bot_channels.rs:21` |

## 5. Stockage

### 5.1 Base SQLite

Un seul fichier, `<data>/state.sqlite`, ouvert par `FondationStore::open` (`crates/fondation-store/src/lib.rs:504-507`), en WAL, `busy_timeout` 5 s (`migrations.rs:22-28`), versionné par `PRAGMA user_version` avec migrations numérotées et refus d'un fichier plus récent (`migrations.rs:1-14`). Une seule connexion derrière un `Mutex` (`docs/audits/2026-12-17-core-extensions-audit.md`, C2).

| Table | Rôle | Source |
|---|---|---|
| `events` | journal d'événements (seq, thread_id, type, payload), seule source de vérité | `lib.rs:75`, `INSERT` `:760` |
| `command_receipts` | idempotence des commandes | `lib.rs:84`, `get_receipt` `:574` |
| `outbox_effects` | effets écrits `pending` dans la même transaction | `lib.rs:91`, `:1093` |
| `proj_projects`, `proj_threads`, `proj_turn_items` | projections ; les requêtes ouvertes sont des items `state_kind='request'` | `lib.rs:100-115`, `:642-657` |
| `thread_runs` | projection des exécutions (schéma v2) | `state_index.rs:122` |
| `turn_queue`, `checkpoints` | file de tours, checkpoints git | `lib.rs:124`, `:133` |
| `kv_settings` | kv générique (réglages, enregistrements de téléphones, curseurs de canaux) | `lib.rs:143`, `get_kv` `:1613`, `put_kv` `:1628` |
| `provider_configs`, `mcp_servers`, `scheduled_tasks`, `peer_links` | configuration | `lib.rs:149-173` |
| `workflows` | jamais lue ni écrite | `lib.rs:167` |
| `review_comments`, `viewed_files`, `push_hook_approvals`, `thread_external_links` | revue et liens | `lib.rs:179-201` |
| `bots`, `bot_inbox`, `bot_journal`, `bot_chains`, `bot_chain_entries` | bots, dans la même base | `crates/fondation-store/src/bots.rs:6-38`, `bot_team.rs:10-19` |
| `automations`, `automation_queue`, `automation_runs`, `automation_run_items` | automations | `crates/fondation-store/src/automations.rs:7-47` |
| `usage_ledger` | ledger d'usage, rempli au démarrage | `usage_ledger.rs:30`, `lib.rs:511` |

Index plein texte : tantivy dans `<data>/search_index` (`lib.rs:516-518`), un second sous `<data>/memory-backup` (`crates/fondation-remote/src/memory_backup/mod.rs:193`).

### 5.2 Dossier de données du démon

Emplacement : `~/.fondation/userdata` pour la CLI (`crates/fondationd/src/main.rs:214-217`), `~/Library/Application Support/Fondation` pour le démon de l'app (`DaemonLauncher.swift:66-69`).

Fichiers notables : `daemon.lock`, `daemon.json` (`data_dir_lock.rs:25-26`) ; `identity.json` (`main.rs:519`) ; `assets/` (`main.rs:525`) ; `api-token` ; `client-tokens.json` ; `cloud.json`, `cloud_noise.key`, `cloud_devices.json` (`cloud_relay.rs:55-95`, `:169-184`) ; `trusted_devices.json` (`presence.rs:47`) ; `github-app.json` (`docs/github-app.md:60-63`) ; `computer.sock`, `computer.token` (`crates/fondation-bots/src/paths.rs:115-123`), `desktop.sock` (`crates/fondation-remote/src/desktop/mod.rs:6`) ; `logs/server.trace.ndjson` (`observability.rs:39-42`) ; `model-manifest.json` (`main.rs:543`) ; `worktrees/`, `automations/`, `memory-backup/`. Hors du dossier : `~/.fondation/bots/<id>/` (`paths.rs:79-86`) et `~/.fondation/userdata/workflows` (`workflows_labs.rs:351`).

### 5.3 Côté clients

- Caches : instantané du shell `fondation-shell-cache-v3-<base>.json` (`FondationAPI.swift:233-238`), pages de fils `fondation-thread-cache-v1/` (`ThreadPageCache.swift:32`), listes d'activité et de forge (`ActivityListCache.swift:22`, `ForgeListCache.swift:29`), session du compte `FondationAccount/session-cache-*.json` (`AccountStore.swift:177`).
- Préférences : environnements iOS dans `UserDefaults` sous `fondation.mobile.environments` (`apple/Apps/FondationMobile/Sources/MobileEnvironments.swift:22`).
- Groupe d'apps `group.com.ultra.fondation` : clé `fondation.widget.snapshot.v1` pour les widgets (`FondationWidgetCore/FondationWidgetSnapshot.swift:98-107`).
- Trousseau : section 4.6.

## 6. Flux principaux

### (a) Envoyer un message, le tour s'affiche sur le Mac et l'iPhone

1. Entrée dans le composer Mac : `FondationMacRootView.submitPrompt()` (`apple/Apps/FondationMac/Sources/FondationMacApp.swift:4186`) appelle `store.sendTurn(...)` (`:4315`), ou `steerRun` / `queueTurn` si le fil travaille (`ComposerTriggers.swift:1049-1072`).
2. `FondationStoreViewModel.sendTurn` (`FondationAPI.swift:1138`) construit `{"type":"send_turn", thread_id, run_id, text, ...}` (`:1196`).
3. `postDispatchReportingRefusal` envoie `POST /api/dispatch` avec `{idempotency_key, command}`, deux reprises sur 0 ou 5xx avec la même clé (`FondationAPI.swift:1858-1871`).
4. La garde admet la requête (`local_guard.rs:309`), puis `api_dispatch` (`crates/fondation-remote/src/lib.rs:2329`, route `:1925`) applique ses refus et appelle `rt.dispatch(env)`.
5. `FondationRuntime::dispatch_with` (`lib.rs:729`), sous `dispatch_lock` : reçu d'idempotence (`:777`), état en cache (`crates/fondation-store/src/lib.rs:591`), puis `decide(&state, command, now)` (`lib.rs:822`).
6. `decide`, branche `SendTurn` (`crates/fondation-orchestrator/src/lib.rs:871`) : refuse `ThreadBusy` si le fil tourne, sinon passe le run en `Starting`, émet `ThreadUpserted` et `TurnItemUpserted(UserMessage)`, et l'effet `OutboxEffect::StartProviderTurn` (`:1083`).
7. `commit_decision_with_fork` (`crates/fondation-store/src/lib.rs:691`) : une transaction avec `INSERT INTO events`, projections `proj_*`, `outbox_effects` et `command_receipts`.
8. Chaque événement validé part sur `events_tx.send((seq, ev))` (`lib.rs:865-867`), bus `broadcast` de 1 024.
9. L'effet est lancé par `tokio::spawn(rt.execute_effect(eff))` (`lib.rs:878-905`) ; la branche `StartProviderTurn` (`lib.rs:928`) attend le worktree, crée un canal `mpsc::unbounded_channel` (`:993`), lance la tâche « feeder » (`:1005`), construit le `TurnRequest` avec les serveurs MCP de session (`:1304-1365`), arme `turn_watchdog::spawn` (`:1381`) et appelle `adapter.run_turn(req, tx)` (`:1407`).
10. `ClaudeCliAdapter::run_turn` (`crates/fondation-providers/src/claude.rs:1007`) lance `claude -p --verbose --output-format stream-json ...` (`:146`), écrit le prompt sur stdin (`:188`), lit les lignes JSON de stdout et émet `ItemUpserted` en streaming (`:342-394`) puis `TurnCompleted` (`:1046-1078`). Codex : `turn/start` sur `codex app-server` (`codex.rs:148`, `:255`). ACP : `session/prompt` (`acp.rs:898`).
11. Le feeder (`lib.rs:1014-1250`) transforme chaque événement en commande (`report_provider_item` `:1790`, coalescence à 50 ms `:174`) et la renvoie par `FondationRuntime::report` (`crates/fondation-remote/src/turn_effects.rs:108`) : les étapes 5 à 8 se répètent pour chaque morceau.
12. Fin de tour : `ProviderTurnCompleted` passe en `AwaitingCheckpoint` et émet `CaptureCheckpoint` (`orchestrator/src/lib.rs:2094-2127`), puis `CheckpointCaptured` passe en `Completed` et vide la file si besoin (`:2129-2192`, `turn_effects.rs:181`).
13. Diffusion : chaque socket `/ws-json` ouvert dans `handle_ws` (`lib.rs:3931`) s'abonne au bus (`:3983`), transforme l'événement en `StreamAppend` (`stream_deltas.rs:55`) ou `EventDelta` (`lib.rs:3993-3996`), renvoie un `Shell` complet en cas de retard (`:3999-4013`) et met la trame dans `WsOut` (`ws_outbound.rs:30-32`).
14. Côté Mac : `runWebSocketLoop` (`FondationAPI.swift:604`) passe chaque texte à `handleWireFrameJSON` (`:681`), qui applique `applyStreamAppend` (`FondationAPI+StreamApply.swift:63`), `applyStreamedItem` (`:14`) ou `applyStreamedThread` (`:107`) et demande un rafraîchissement du shell en HTTP (`FondationAPI.swift:710-722`).
15. Côté iPhone : même code Swift. À distance, `AccountRelayTunnel` présente le canal Noise comme `http://127.0.0.1:<port>` ; le démon sert ces flux par son écouteur de tunnel (`cloud_relay.rs:885-918`, `open_stream` `:1539`) et l'iPhone reçoit ses propres trames d'un abonné distinct du bus.

### (b) Demande d'approbation et réponse depuis l'iPhone

1. Le fournisseur demande : Claude envoie un `control_request` `can_use_tool` (`claude.rs:535`, `:707`) ; Codex une requête `item/*/requestApproval` (`codex_approvals.rs:44-47`, `codex.rs:872`) ; ACP `session/request_permission` (`acp_permissions.rs:16`, `acp.rs:981`). Chaque adaptateur garde la demande en attente et émet `ProviderEvent::RequestOpened` (`claude.rs:790-804`).
2. Le feeder la rapporte en `OrchestrationCommand::ProviderRequestOpened` (`lib.rs:1129`). `decide` (`orchestrator/src/lib.rs:1509`) passe le run en `AwaitingInput`, incrémente `pending_approvals` et émet un item `ApprovalRequest` (aucune table dédiée, l'item vit dans `proj_turn_items`).
3. Diffusion identique au flux (a), étapes 8 et 13.
4. iPhone : `MobileShellView` (`apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift:315`) rend `MobileThreadCards.card`, qui affiche `MobileApprovalCard` avec « Allow once », « Allow session », « Decline » (`apple/Packages/FondationKit/Sources/FondationKit/MobileThreadCards.swift:113`, `:163-168`, `:692`).
5. Le bouton appelle `store.respondApproval` (`FondationAPI.swift:1358`), qui envoie `POST /api/dispatch` avec `{"type":"respond_approval", thread_id, request_id, decision}`.
6. `decide`, branche `RespondApproval` (`orchestrator/src/lib.rs:1572`) : `open_request` (`:2566`), `after_request_answered` (`:2638`), effet `OutboxEffect::ResolveProviderRequest`.
7. `execute_effect`, branche `ResolveProviderRequest` (`lib.rs:1485`), appelle `adapter.resolve_request` : Claude écrit un `control_response` sur stdin (`claude.rs:1199`, `claude_permissions.rs:210`, `:260`), Codex répond au même id JSON-RPC (`codex.rs:648`, `codex_approvals.rs:383-421`), ACP idem (`acp.rs:541`).

### (c) Notification quand l'app est en arrière-plan

1. `mobile_push::spawn` (`mobile_push.rs:720`), lancé par `serve_http` (`lib.rs:4234`), est un abonné de plus sur `events_tx` ; il ne regarde que `ThreadUpserted`.
2. `Watcher::update` (`mobile_push.rs:552`) compare l'état du run ; `classify` (`:287`) produit `Approval`, `Question`, `Limit`, `Failed` ou `Finished`.
3. `deliver` (`:660`) vérifie que le Mac est lié à Connect, lit les téléphones enregistrés dans le kv `notifications.devices.<id>` (écrits par `MSNotifier.register`, `apple/Apps/FondationMobile/Sources/MobileSettingsNotifications.swift:252-272`), applique leurs filtres et se tait si une app est au premier plan (`notice_presence`, `PUT /api/notifications/presence/{device_id}`, `crates/fondation-remote/src/notice_presence.rs:235`).
4. `send_request` envoie `POST {account}/v1/hosts/me/push` (`mobile_push.rs:642-658`) ; un 503 coupe le push 10 min.
5. Le service Go `hostPush` choisit la catégorie et envoie à APNs (`services/account/internal/app/push.go:54-70`, `:247`, `:355`, `internal/apns/apns.go:170`).
6. iOS : catégories `fondation.approval` (Approve, Deny), `fondation.approval.bot`, `fondation.question` (Reply), `fondation.finished`, `fondation.failed` (`MobileSettingsNotifications.swift:62`, `:119-143`). Une action appelle `userNotificationCenter(didReceive:)` (`:301`), puis `MSNotificationActions.respondApproval` (`:433`) qui envoie `POST /api/dispatch respond_approval` : on rejoint le flux (b) à l'étape 6.
7. Live Activities : `MSTurnActivity` démarre l'activité avec `pushType: .token` et envoie son jeton à `POST /v1/devices/activity-token` (`apple/Apps/FondationMobile/Sources/MobileTurnActivity.swift:84`, `:101-111`) ; le démon envoie des mises à jour `activity` (`mobile_push.rs:485`) que le service pousse en type `liveactivity` (`push.go:388`).
8. Sans push : rafraîchissement toutes les 5 s pendant 25 s après le passage en arrière-plan, puis `BGAppRefreshTask` (`MobileSettingsNotifications.swift:199-248`).

### (d) Appairer un appareil

**Lien direct (QR code)**

1. Mac : `SharingSettingsPage.pairingSheet` ou la feuille « iPhone and iPad » affichent `QRCodeView(payload: pair.uri)` (`apple/Apps/FondationMac/Sources/SettingsPagesSystem.swift:795`, `:1138`, vue `AppleNativeHelpers.swift:258`). `CreateLinkSheet` choisit un libellé et des scopes (`SettingsEnvironmentsExtras.swift:239-325`).
2. Démon : `GET /api/pair` → `api_pair` (`lib.rs:2245`) → `pairing_payload` (`lib.rs:432-441`) qui frappe un ticket `tkt_` d'une heure avec `AuthScope::ALL` ; ou `GET /api/pair/scoped` → `api_scoped_pair` (`settings_extras.rs:289-331`) avec les scopes choisis et un code court. Lien : `fondation://pair?env=&endpoint=&pk=#secret=tkt_...` (`crates/fondation-auth/src/lib.rs:206-243`).
3. iPhone : `QRScannerSheet` (`apple/Apps/FondationMobile/Sources/QRScannerView.swift:7`, AVFoundation `:111-141`) ou `.onOpenURL` dans `MobilePairingHost` (`MobilePairing.swift:16-48`), puis `PairingLink.parse` (`PairedClientAuth.swift:22`) et `applyPairingURI` (`FondationAPI+ClientPairing.swift:37-65`).
4. `PairingExchange.exchange` envoie `POST <endpoint>/api/pair/exchange {"secret":"tkt_..."}` sur une session éphémère (`PairedClientAuth.swift:153-208`).
5. Démon : la garde laisse passer (`local_guard.rs:335-341`), `api_exchange` consomme le ticket (`client_pairing.rs:36-50`) et crée le jeton (`client_tokens.rs:136`). Réponse `{token, client_id, label, scopes}`.
6. iPhone : `PairedClientTokens.save` range le jeton dans le trousseau (`PairedClientAuth.swift:104-138`) ; chaque requête porte ensuite `Bearer fct_...` (`LocalDaemonAuth.swift:70`). Un 401 efface le jeton et propose « Pair again » (`FondationAPI+ClientPairing.swift:71`).
7. Gestion côté Mac : `PairedClientsSettingsSection` (`apple/Apps/FondationMac/Sources/SettingsPairedClients.swift:8`) via `GET/DELETE /api/pair/clients` (`client_pairing.rs:110-116`).

**Fondation Connect (sans QR)**

1. Le Mac s'enrôle : `AccountStore.enrollLocalDaemon` (`AccountStore.swift:996`) envoie `POST v1/hosts/enroll` au service puis `POST /api/cloud/link` au démon (`:1015-1017`), où `api_link` épingle la racine du compte et écrit `cloud.json` (`cloud_relay.rs:541`).
2. Un nouvel appareil se connecte au compte ; un appareil déjà approuvé signe son certificat par `AccountStore.approve` (`AccountStore.swift:792`, `POST v1/devices/{id}/approve`).
3. L'appareil ouvre `AccountRelayTunnel` (`AccountStore.swift:1060`) ; le démon accepte la poignée de main seulement pour un appareil vérifié et approuvé (`cloud_relay.rs:1395-1418`).

### (e) Message reçu par un bot

1. Démarrage : `bots_glue::install_full` (`crates/fondation-remote/src/bots_glue.rs:1013`) enregistre les moteurs `provider` et `native`, construit le hub de canaux (`bot_channels.rs:43`), lance le superviseur, les canaux (`ChannelHub::start_all`, `crates/fondation-bots/src/channels/hub.rs:415`) et la boucle proactive.
2. Telegram : `TelegramRunner::run` (`channels/telegram.rs:245`) long-poll `getUpdates` (`telegram_api.rs:201`), filtre par liste d'autorisation (`telegram.rs:199`), puis `sink.push`. iMessage : `IMessageRunner::run` (`channels/imessage.rs:382`) interroge le helper toutes les 2 s (`imessage_poll`), qui lit `~/Library/Messages/chat.db` en lecture seule (`apple/Tools/FondationComputerHelper/Sources/FondationComputerMessages/ChatDBReader.swift:119`, `:144`).
3. `GatedSink::push` (`hub.rs:182`) → `RuntimeInboxSink::push` (`crates/fondation-bots/src/api.rs:593`) → `push_and_wake` (`:501`) : ligne `bot_inbox` (`inbox.rs:189`) et réveil du superviseur (`supervisor.rs:705`).
4. `bot_loop` (`supervisor.rs:1584`) prend l'entrée (`:1613`), `run_one` (`:1683`) appelle `TurnEngine::run_turn` sous garde (`:1730`).
5. Moteur fournisseur : `ProviderEngine::run_turn` (`engine_provider.rs:322`) → `RuntimeBotHost::start_home_turn_from` (`bots_glue.rs:349`) → `dispatch_bot_runtime(SendTurn)` → `decide_for_bot_runtime` (`orchestrator/src/lib.rs:352`) → même chemin que le flux (a) dans le fil maison du bot ; le moteur attend `Completed` en interrogeant `poll_turn` toutes les 250 ms (`bots_glue.rs:388`, `engine_provider.rs:19`). Moteur natif : `NativeEngine::run_turn` (`engine_native/mod.rs:397`) dispatche un tour `fondation-native` qui boucle dans le démon (`bots_native.rs:368-407`).
6. Outils à risque : `approve_native` (`crates/fondation-bots/src/computer/gateway.rs:445`) ouvre une carte d'approbation dans le fil du bot (`bots_glue.rs:485`), réponse seulement depuis l'app avec le jeton d'API (`bots_glue.rs:1353`), résolue par `bots_glue::resolve_card` (`:1607`).
7. Fin : `finish_inbox` (`supervisor.rs:1765`), crochet de réponse (`proactive/mod.rs:878`), `ChannelHub::on_turn_end` (`hub.rs:1418`) → `deliver` ; Telegram `send_message` (`telegram_api.rs:220`), iMessage `imessage_send` via le helper et AppleScript (`imessage.rs:322`).

### (f) Automatisation planifiée

Trois mécanismes coexistent, plus la boucle proactive des bots :

1. **Tâches planifiées** : `spawn_background_scheduler` (`crates/fondation-remote/src/lib.rs:467`, toutes les 15 s, intervalles) et `schedule_options::spawn_time_scheduler` (`schedule_options.rs:449`, toutes les 20 s, heure fixe et unique), lancés par `serve_http` (`lib.rs:4230-4232`). `run_due_task` (`schedule_options.rs:484`) → `trigger_scheduled_task` (`lib.rs:494`) → `run_scheduled_task` (`:573`) dispatche `CreateThread` « [Scheduled] ... » puis `SendTurn` (`:657`, `:683`), ou pousse dans `bot_inbox` si la cible est un bot (`bots_glue.rs:1561`). Résultats : table `scheduled_tasks` et kv `schedule.<id>.*`. Déclencheurs externes : `POST /api/hooks/{token}` (`schedule_options.rs:590`) et `POST /api/schedules/{id}/run` (`lib.rs:2079`).
2. **Automations** : `automations_glue::on_scheduler_tick` (`automations_glue.rs:83`), appelé par la boucle de 20 s (`schedule_options.rs:457`), → `AutomationsRuntime::tick` (`crates/fondation-automations/src/runner.rs:282`) : fenêtre horaire (`window.rs:20`), budget, `start_run` (`:362`), `process_issue` (`:570`) qui crée un fil avec worktree et un tour (`automations_glue.rs:248-292`). Résultats : tables `automation_*` et rapports HTML/PDF sous `<data>/automations/`.
3. **Workflows Labs** : pas de minuterie ; `POST /api/labs/workflows/runs` (`workflows_labs.rs:587`) lance un pilote qui tique toutes les 500 ms (`:609-690`) et dispatche `CreateThread` puis `SendTurn` (`:1387-1420`). Exécutions en mémoire seulement.
4. **Bots proactifs** : `proactive::start` (`crates/fondation-bots/src/proactive/mod.rs:746`) tique toutes les 30 s et pousse des entrées « heartbeat » ou « briefing » dans `bot_inbox`, puis flux (e).

## 7. Frontière produit : cœur, frontière, extensions

D'après l'audit du 2026-12-17 (`docs/audits/2026-12-17-core-extensions-audit.md`, sections 3 et 4) :

- **Cœur** (définition proposée : « un démon local qui lance des agents de code dans des projets, enregistre chaque événement de façon durable, demande l'approbation de l'humain, et expose tout cela à des clients natifs authentifiés ») : `fondation-protocol`, `fondation-orchestrator`, `fondation-store` (journal, projections, kv), `fondation-auth`, le trait d'adaptateur et le registre de `fondation-providers`, le serveur HTTP/WS, la garde locale et le cycle des fils et tours (aujourd'hui dans `fondation-remote`), git local minimal, hôte MCP, politique gérée, mise à jour signée, et côté Apple connexion, timeline, composer, approbations et liste des fils.
- **Frontière** (livrée, construite sur l'API d'extension) : adaptateurs Claude, Codex, ACP ; terminal ; diff ; fichiers ; actions git ; relais Connect et push (statut encore ouvert, décision 4) ; aperçu navigateur ; usage et limites ; secrets ; sous-agents ; tâches planifiées simples ; voix ; SnapShots ; GitHub ; bots ; simulateurs ; thèmes ; diagnostic.
- **Extensions** (bibliothèque) : Jumpspace (`crates/fondation-remote/src/desktop/`), automations, moniteur d'activité, santé, widgets perso, mémoire des conversations, connecteurs d'appareil, partage invité, Workflows Labs, import des réglages, previewers riches.
- **À retirer de la production** : sondes de test iOS, `FondationClientCoreFFI`, variables d'environnement de test.

État du code au 2026-12-18 face à cette frontière : `fondation-remote` dépend toujours de `fondation-bots` et `fondation-automations` (`crates/fondation-remote/Cargo.toml`), donc `fondationd` embarque tout ; l'orchestrateur contient encore `decide_for_bot_runtime` (`crates/fondation-orchestrator/src/lib.rs:352`). En revanche deux garde-fous de la phase 0 sont déjà là : protocole versionné et négocié (`crates/fondation-protocol/src/wire.rs:9-30`) et schéma versionné par `user_version` (`crates/fondation-store/src/migrations.rs:1-14`), alors que l'audit les listait comme manquants (C5, C6).

## 8. Résumé des transports

| De | Vers | Protocole | Authentification | Source |
|---|---|---|---|---|
| App Mac | `fondationd` | HTTP + WS `/ws-json` sur loopback | `Bearer` jeton d'API | `LocalDaemonAuth.swift:32-79` |
| App iPhone | `fondationd` (direct) | HTTP + WS clair, LAN ou Tailscale | `Bearer fct_` (scopes du lien) | `PairedClientAuth.swift:1-10` |
| App iPhone | relais Connect | WSS `/v1/relay/connect`, Noise_IK | certificat d'appareil signé par le compte | `AccountRelayTunnel.swift:648` |
| `fondationd` | relais Connect | WSS sortant `/v1/relay/host` | preuve signée par `HostIdentity` | `cloud_relay.rs:400-410`, `:1068-1082` |
| App iPhone | `fondationd` (LAN Connect) | TCP port HTTP + 2, Noise_IK | idem relais | `cloud_direct.rs:120-197` |
| `fondationd` | service de compte | HTTPS `POST /v1/hosts/me/push` | `Authorization: Host <jeton>` | `mobile_push.rs:641-658` |
| Service de compte | APNs | HTTP/2 | clé .p8, jeton ES256 | `apns.go:1-7` |
| `fondationd` | CLI d'agents | stdio, JSON lignes ou JSON-RPC | processus enfant | `claude.rs:146`, `codex.rs:1` |
| CLI d'agents | `fondationd` | HTTP MCP sur loopback (`/mcp`, `/mcp/...`) | URL par fil, jetons par serveur | `lib.rs:1297-1365` |
| `fondationd` | helper ordinateur | socket Unix, une ligne JSON | `computer.token`, signature de l'app | `paths.rs:115-123`, `DaemonHelperRegistration.swift:5-19` |
| `fondationd` | Telegram | HTTPS long poll | jeton de bot (trousseau) | `telegram_api.rs:1-23` |
| `fondationd` | GitHub | HTTPS (`gh`, API) | `gh`, jeton personnel ou GitHub App | `github_app.rs:1-18` |

## 9. Points d'attention relevés pendant la lecture

1. **`GET /api/pair` frappe un ticket `AuthScope::ALL` à chaque appel** (`crates/fondation-remote/src/lib.rs:439`), et le Mac l'appelle à chaque `refreshAdminData` (`FondationAPI.swift:1760`). Une requête loopback sans jeton est admise en `NoToken` (`local_guard.rs:357-360`) : un processus local peut probablement obtenir un `fct_` complet. À confirmer par un test.
2. **L'approbation d'appareil ne se déclenche jamais** : le relais filtre déjà sur `verified && status == "approved"` (`cloud_relay.rs:1413`), donc `approval_state` (`:1510`) n'est pas atteint, et `api_exchange` ne consulte pas `require_device_approval` (`client_pairing.rs:36-69`). Le commentaire de `device_approval.rs:11-14` dit le contraire.
3. **Sorties de terminal non filtrées par scope** : chaque WebSocket reçoit les diffs PTY et les sorties de commandes sans contrôle (`lib.rs:4027-4068`) ; seules les trames entrantes sont filtrées (`connection_scopes.rs:121-140`).
4. **Chemin direct en clair** : le lien porte `endpoint=http://...` et la clé `pk` n'est jamais vérifiée (`PairedClientAuth.swift:40`, `lib.rs:435`). Hors Tailscale, jeton `fct_` et trafic passent en clair sur le LAN.
5. **Outbox écrite mais jamais relue** : les effets partent par `tokio::spawn` (`lib.rs:878`), la table est seulement marquée `retired` au démarrage (`crates/fondation-store/src/lib.rs:1307`). La reprise passe par `boot_recovery` et `restart_resume`.
6. **Deux entrées de dispatch** : HTTP `api_dispatch` intercepte `/goal` (`lib.rs:2338`), la trame WS `Dispatch` (`wire_frames.rs:61`) non ; aucun client ne l'utilise. De même `/ws` binaire et `Hello` ne servent à aucun client Apple.
7. **Routeur construit deux fois** (port local et écouteur de tunnel, `cloud_relay.rs:897`), avec deux instances de `Guard`.
8. **Quatre ordonnanceurs** (15 s, 20 s, 30 s, 500 ms) et la boucle de 15 s exécute `run_due_task` sur le runtime async alors que celle de 20 s utilise `spawn_blocking` (`lib.rs:486`, `schedule_options.rs:474`).
9. **Restes morts ou orphelins** : table `workflows` (`crates/fondation-store/src/lib.rs:167`), `verify_dpop_proof`, `narrow_scopes`, `require_scope` (`crates/fondation-auth/src/lib.rs:104-147`), trame mux CONTROL (`cloud_mux.rs:7`), `apple/Packages/FondationClientCoreFFI/` (non suivi, non référencé), mentions QUIC (`crates/fondationd/src/main.rs:65`, `SettingsPagesSystem.swift:722`, `README.md:31`) alors qu'aucun écouteur QUIC n'existe (`lib.rs:425`).
10. **Ports et dossiers incohérents** : app 7480, CLI 7433, `fondationd connect` cherche 7433 puis 50338 (`crates/fondationd/src/connect_cmd.rs:41-51`) ; dossier `~/.fondation/userdata` contre `~/Library/Application Support/Fondation`, et les bots et Workflows écrivent sous `~/.fondation` quel que soit le dossier de données.
11. **Deux surveillants de notifications** (démon `mobile_push` et téléphone `MSNotifier`) séparés seulement par la présence ; les actions de notification utilisent `URLSession.shared` sans l'en-tête d'authentification du store (`MobileSettingsNotifications.swift:426`, `:481`).
12. **Chaque `thread_upserted` déclenche un `GET /api/shell` complet** côté Swift (`FondationAPI.swift:715`), en plus du flux d'événements.
