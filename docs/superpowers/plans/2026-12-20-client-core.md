# Cœur client Rust (sous-projet 1) : plan d'implémentation

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal :** la crate `crates/fondation-client-core`, qui porte toute la logique client (transport, appairage, état observable, cache, Fondation Connect) et s'expose par uniffi en Kotlin et en C#.

**Architecture :** un objet `FondationClient` possède un runtime tokio, un transport HTTP et WebSocket vers un `fondationd`, un store en mémoire adossé à SQLite, et notifie l'app par un callback `ClientObserver`. Les types de `fondation-protocol` servent en interne ; la frontière FFI expose des records propres au cœur (`ffi_types.rs`), plus une porte `dispatch_json` pour les commandes pas encore typées. Les tests d'intégration lancent un vrai routeur du démon dans le test (motif de `crates/fondation-remote/tests/client_tokens_e2e.rs`).

**Tech Stack :** Rust 2024, tokio, reqwest (rustls), tokio-tungstenite, rusqlite (bundled), snow 0.10, uniffi (version fixée par la tâche 1), `uniffi-bindgen-cs`, Kotlin/JVM + JNA, .NET 9 + xUnit.

**Spec :** `docs/superpowers/specs/2026-12-20-android-windows-core-design.md` (section 4).

## Global Constraints

- Tout le travail se fait sur les VM : `fondev-linux` pour les tâches 2 à 11, `fondev-win` pour les tâches 1 et 12 (partie C#). Rien n'est construit ni modifié sur le Mac.
- Branche `feat/client-core`, partie de la branche de base fixée dans le plan des VM (tâche 5).
- La crate dépend de `fondation-protocol` et `fondation-auth` seulement, côté code. `fondation-remote`, `fondation-store`, `fondation-providers` sont des `dev-dependencies` réservées aux tests.
- Enum d'erreur unique `ClientError` : `Network`, `Unauthorized`, `Revoked`, `ProtocolMismatch`, `Server { code, detail }` (le champ s'appelle `detail` car `message` heurte `Throwable.message` en Kotlin et `Exception.Message` en C#).
- Plage de protocole acceptée : `1..=2` (`PROTOCOL_VERSION = 2` dans `crates/fondation-protocol/src/lib.rs:10`).
- Motif Noise : `Noise_IK_25519_ChaChaPoly_SHA256`, comme `crates/fondation-remote/src/cloud_relay.rs:39`.
- Backoff de reconnexion identique à `ReconnectBackoff.swift` : premier essai 0,3 s, puis `1 s * 2^(n-2)`, plafond 8 s (2 s si l'hôte est hors ligne), plus 0 à 25 % de gigue.
- Clé d'idempotence des commandes : `k_<uuid v4>` (comme `FondationAPI+TurnQueueSend.swift`).
- Bindings générés, jamais modifiés à la main.
- Pas de tiret cadratin, pas d'attribution Claude, commits avec chemins explicites.

## Review Focus

- Démon redémarré pendant que l'app observe : la WebSocket coupe, le client se reconnecte avec le backoff, recharge `/api/shell` et l'observateur reçoit `ShellChanged`, sans événement perdu en silence (test dans la tâche 5).
- Jeton révoqué pendant une session ouverte : le démon ferme la WebSocket en 1008, le client émet `ConnectionStateChanged(Revoked)` une seule fois et ne boucle pas en reconnexion (test dans la tâche 4).
- Trame avec `protocol_version` 3 : `ProtocolMismatch`, état `Incompatible`, aucune reconnexion en boucle (test dans la tâche 5).
- Callback de l'observateur lent ou qui panique côté app : le runtime ne doit ni bloquer la boucle WebSocket ni mourir (file bornée vers l'observateur, panique attrapée ; test dans la tâche 5).
- Cache SQLite corrompu ou d'un schéma plus ancien : le client démarre quand même, jette le cache et recharge depuis le démon (test dans la tâche 8).

---

### Task 1 : spike async C# (jetable, sur `fondev-win`)

**Files :**
- Create (hors dépôt) : `~/spikes/uniffi-cs/` sur `fondev-win`
- Create : `docs/superpowers/plans/2026-12-20-client-core-spike.md` (résultat, 20 lignes au plus)

**Interfaces :**
- Produces : la version d'uniffi à fixer (`UNIFFI_VERSION`), la version de `uniffi-bindgen-cs`, et le mode async C# retenu : `native` (méthodes `async` uniffi rendues en `Task`) ou `completion` (callback de complétion enveloppé à la main en `Task`).

- [ ] **Step 1 : prendre la dernière version de `uniffi-bindgen-cs` et la version d'uniffi qu'elle exige (son `Cargo.toml`)**
- [ ] **Step 2 : crate jetable avec `#[uniffi::export] async fn ping(ms: u64) -> String` et un `#[uniffi::export(callback_interface)] trait Listener { fn on_event(&self, n: u32); }`**
- [ ] **Step 3 : générer le C#, appeler `await ping(10)` et recevoir 3 événements dans une app console .NET 9**

Expected : `pong` affiché et `3` événements reçus. Si l'async ne compile pas ou ne rend pas la main, mode `completion`.

- [ ] **Step 4 : écrire le résultat dans `2026-12-20-client-core-spike.md` et commit**

```bash
git add -- docs/superpowers/plans/2026-12-20-client-core-spike.md
git commit -m "Client core: record the uniffi C# async spike result"
```

### Task 2 : squelette de la crate, erreurs et objet client

**Files :**
- Create : `crates/fondation-client-core/Cargo.toml`, `src/lib.rs`, `src/error.rs`, `src/client.rs`, `src/platform.rs`, `uniffi-bindgen.rs`
- Modify : `Cargo.toml` (membre `crates/fondation-client-core`, dépendance de workspace `uniffi = "<UNIFFI_VERSION>"`)
- Test : `crates/fondation-client-core/src/error.rs` (module `tests`)

**Interfaces :**
- Consumes : `UNIFFI_VERSION` (tâche 1).
- Produces :
  - `#[derive(uniffi::Error)] pub enum ClientError { Network { detail: String }, Unauthorized, Revoked, ProtocolMismatch { got: u32 }, Server { code: u16, detail: String } }`
  - `pub(crate) fn error_from_response(status: u16, body: &serde_json::Value) -> ClientError`
  - `#[uniffi::export(with_foreign)] pub trait SecureStore: Send + Sync { fn get(&self, key: String) -> Option<String>; fn set(&self, key: String, value: String); fn remove(&self, key: String); }`
  - `#[uniffi::export(with_foreign)] pub trait ClientObserver: Send + Sync { fn on_event(&self, event: ClientEvent); }`
  - `#[uniffi::export(with_foreign)] pub trait Logger: Send + Sync { fn log(&self, level: LogLevel, message: String); }` et `#[derive(uniffi::Enum)] pub enum LogLevel { Debug, Info, Warn, Error }`. Le cœur passe ses événements `tracing` au `Logger` ; jamais de jeton ni de contenu de message dans une ligne.
  - `#[derive(uniffi::Enum)] pub enum ClientEvent { ConnectionStateChanged { state: ConnectionState }, ShellChanged, TimelineDelta { thread_id: String }, ApprovalRequested { thread_id: String, request_id: String }, NoticePosted { message: String } }`
  - `#[derive(uniffi::Enum)] pub enum ConnectionState { Offline, Connecting, Online, Revoked, Incompatible }`
  - `#[derive(uniffi::Object)] pub struct FondationClient` avec `#[uniffi::constructor] pub fn new(data_dir: String, secure_store: Arc<dyn SecureStore>, observer: Arc<dyn ClientObserver>, logger: Arc<dyn Logger>) -> Result<Arc<Self>, ClientError>` et `pub fn connection_state(&self) -> ConnectionState`.

- [ ] **Step 1 : tests de `error_from_response`**

```rust
#[test] fn revoked_401() { assert!(matches!(error_from_response(401, &json!({"error":{"code":"client_revoked"}})), ClientError::Revoked)); }
#[test] fn plain_401() { assert!(matches!(error_from_response(401, &json!({})), ClientError::Unauthorized)); }
#[test] fn server_500() { assert!(matches!(error_from_response(500, &json!({"error":{"message":"boom"}})), ClientError::Server { code: 500, ref detail } if detail == "boom")); }
```

Vérifier la forme exacte du corps `client_revoked` dans `crates/fondation-remote/src/local_guard.rs:342-349` et ajuster le JSON du test à cette forme.

- [ ] **Step 2 : `cargo test -p fondation-client-core` échoue (fonction absente)**
- [ ] **Step 3 : implémenter, `crate-type = ["lib", "cdylib", "staticlib"]`, `uniffi::setup_scaffolding!()` dans `lib.rs`, runtime tokio multi-thread créé dans `new` et gardé dans `FondationClient`**
- [ ] **Step 4 : `cargo test -p fondation-client-core` passe, et `cargo run -p fondation-client-core --bin uniffi-bindgen -- generate --library target/debug/libfondation_client_core.so --language kotlin --out-dir $TMPDIR/k` produit un `.kt`**
- [ ] **Step 5 : commit**

```bash
git add -- Cargo.toml Cargo.lock crates/fondation-client-core
git commit -m "Client core: crate skeleton, ClientError, platform callbacks and FondationClient"
```

### Task 3 : transport HTTP et lecture du shell

**Files :**
- Create : `src/transport.rs`, `src/ffi_types.rs`, `tests/support/mod.rs`, `tests/shell.rs`
- Modify : `src/client.rs`

**Interfaces :**
- Consumes : `ClientError`, `error_from_response` (tâche 2).
- Produces :
  - `pub enum Credential { ApiToken(String), ClientToken(String) }` (interne) ; en-tête `Authorization: Bearer <jeton>`.
  - `pub(crate) struct HttpTransport { pub async fn get_json<T: DeserializeOwned>(&self, path: &str) -> Result<T, ClientError>; pub async fn post_json<T: DeserializeOwned>(&self, path: &str, body: &Value) -> Result<T, ClientError> }`
  - FFI : `pub async fn FondationClient::attach(&self, base_url: String, api_token: Option<String>) -> Result<(), ClientError>` (jeton d'API pour les tests et l'app Windows locale ; sinon jeton client du `SecureStore`).
  - FFI : `pub fn FondationClient::shell(&self) -> Option<ShellView>` ; `#[derive(uniffi::Record)] pub struct ShellView { environment_name: String, projects: Vec<ProjectView>, active_threads: Vec<ThreadView>, settled_count: u64 }`, `ProjectView { id, name, root_path }`, `ThreadView { id, project_id: Option<String>, title: String, status: String, updated_at_ms: i64 }`, convertis depuis `fondation_protocol::ShellSnapshot` (`lib.rs:1967`). Les noms exacts des champs source se lisent dans `ThreadSummary` (`lib.rs:659`).
  - FFI : `pub async fn FondationClient::refresh_shell(&self) -> Result<(), ClientError>` (GET `/api/shell`).
  - Test : `support::spawn() -> (SocketAddr, Arc<FondationRuntime>, TempDir, String /*api token*/)`, copie du `spawn()` de `client_tokens_e2e.rs:29-50` avec `ReplayAdapter`.

- [ ] **Step 1 : test `shell_reads_projects`** : créer un projet par `POST /api/dispatch` (`CreateProject`, jeton d'API), puis `client.attach(url, Some(token))`, `client.refresh_shell().await`, et `assert_eq!(client.shell().unwrap().projects[0].name, "demo")`.
- [ ] **Step 2 : test `unreachable_is_network`** : `attach("http://127.0.0.1:1", None)` puis `refresh_shell()` renvoie `ClientError::Network { .. }`.
- [ ] **Step 3 : les deux échouent**
- [ ] **Step 4 : implémenter (`reqwest` rustls, timeout 8 s, `attach` stocke base et crédit puis appelle `refresh_shell`)**
- [ ] **Step 5 : les deux passent, puis commit**

```bash
git add -- crates/fondation-client-core
git commit -m "Client core: HTTP transport and shell snapshot over FFI records"
```

### Task 4 : appairage et révocation

**Files :**
- Create : `src/pairing.rs`, `tests/pairing.rs`

**Interfaces :**
- Consumes : `HttpTransport`, `SecureStore` ; `fondation_auth::PairingPayload::parse_uri` (`crates/fondation-auth/src/lib.rs:227`).
- Produces :
  - FFI : `pub async fn FondationClient::pair(&self, link: String) -> Result<PairOutcome, ClientError>` ; `#[derive(uniffi::Enum)] pub enum PairOutcome { Paired { client_id: String }, PendingApproval { request_id: String, verification_code: String } }`.
  - FFI : `pub async fn FondationClient::resume_pairing(&self, request_id: String) -> Result<PairOutcome, ClientError>`.
  - Clé `SecureStore` : `client_token:<environment id du lien>` ; base courante dans `SecureStore` sous `current_endpoint`.
  - Règle : toute réponse `ClientError::Revoked` efface `client_token:<env>`, passe l'état à `Revoked` et émet `ConnectionStateChanged { state: Revoked }` une seule fois.

- [ ] **Step 1 : test `pair_then_read`** : lien obtenu par `GET /api/pair/scoped?scopes=all&label=phone` (jeton d'API, comme `client_tokens_e2e.rs:98-112`), `client.pair(uri)` renvoie `Paired`, le faux `SecureStore` contient `client_token:*` commençant par `fct_`, puis `refresh_shell()` réussit sans jeton d'API.
- [ ] **Step 2 : test `pending_when_approval_required`** : réglage `device_approval = Always` ; `pair(uri)` renvoie `PendingApproval` avec un `verification_code` non vide.
- [ ] **Step 3 : test `revoked_clears_token`** : après `pair`, `DELETE /api/pair/clients/{client_id}` (jeton d'API) ; `refresh_shell()` renvoie `Revoked`, le `SecureStore` n'a plus la clé, l'observateur a reçu exactement un `ConnectionStateChanged { Revoked }`.
- [ ] **Step 4 : les trois échouent ; implémenter ; les trois passent**
- [ ] **Step 5 : commit**

```bash
git add -- crates/fondation-client-core
git commit -m "Client core: pairing links, pending approval and revocation"
```

### Task 5 : WebSocket, backoff et observateur

**Files :**
- Create : `src/stream.rs`, `src/backoff.rs`, `src/observer_queue.rs`, `tests/stream.rs`

**Interfaces :**
- Consumes : transport, état, `ClientObserver`.
- Produces :
  - `pub(crate) struct Backoff { pub fn next(&mut self, host_offline: bool, random: f64) -> Duration; pub fn reset(&mut self) }` avec les valeurs des Global Constraints.
  - FFI : `pub fn FondationClient::start(&self)` et `pub fn FondationClient::stop(&self)` : boucle sur `ws(s)://<base>/ws-json?stream_deltas=1`, en-tête `Authorization` comme HTTP. Format des trames : `{ protocol_version, request_id, payload }`, `payload.frame == "shell"` puis événements (voir `crates/fondation-remote/tests/stream_deltas_ws.rs`).
  - Règles : toute trame avec `protocol_version` hors `1..=2` donne état `Incompatible`, émet `ConnectionStateChanged { Incompatible }` et arrête la boucle. Fermeture 1008 : même chemin que `Revoked` (tâche 4). Autre coupure : `Connecting`, attente `Backoff::next`, reconnexion, `refresh_shell`, `ShellChanged`.
  - Les événements de notice du flux (nom de trame lu dans `crates/fondation-remote/src/notice_presence.rs`) émettent `NoticePosted { message }`.
  - `observer_queue` : file bornée à 1 024 événements entre la boucle et l'observateur, livrée par une tâche dédiée ; si pleine, les `ShellChanged` en attente fusionnent ; chaque appel `on_event` est enveloppé dans `catch_unwind`.

- [ ] **Step 1 : tests unitaires `Backoff`** : `next(false, 0.0)` donne 0,3 s, puis 1 s, 2 s, 4 s, 8 s, 8 s ; `next(true, 0.0)` après 4 échecs donne 2 s ; `next(false, 1.0)` au 2e appel donne 1,25 s.
- [ ] **Step 2 : test `event_reaches_observer`** : `start()`, puis un `CreateProject` par HTTP ; l'observateur reçoit `ShellChanged` en moins de 5 s et `shell()` contient le projet.
- [ ] **Step 3 : test `reconnects_after_restart`** : le test garde la main sur la tâche serveur ; l'arrêter, la relancer sur le même port et le même dossier ; l'observateur voit `Connecting` puis `Online` puis `ShellChanged` en moins de 15 s.
- [ ] **Step 4 : test `bad_protocol_stops`** : faux serveur `tokio-tungstenite` qui envoie `{"protocol_version":3,"request_id":null,"payload":{"frame":"shell"}}` ; état `Incompatible` et une seule connexion acceptée en 5 s.
- [ ] **Step 5 : test `slow_observer_does_not_block`** : observateur qui dort 200 ms par événement et panique au premier ; 50 `CreateProject` ; `shell()` voit les 50 projets en moins de 5 s et le client reste `Online`.
- [ ] **Step 6 : tous échouent ; implémenter ; tous passent**
- [ ] **Step 7 : commit**

```bash
git add -- crates/fondation-client-core
git commit -m "Client core: WebSocket stream, reconnect backoff and bounded observer queue"
```

### Task 6 : timeline, deltas et approbations

**Files :**
- Create : `src/timeline.rs`, `tests/timeline.rs`
- Modify : `src/ffi_types.rs`, `src/stream.rs`

**Interfaces :**
- Consumes : stream, transport.
- Produces :
  - FFI : `pub async fn FondationClient::open_thread(&self, thread_id: String) -> Result<(), ClientError>` (GET `/api/threads/{thread_id}`, page `ThreadPage`) ; `pub fn FondationClient::timeline(&self, thread_id: String) -> Vec<TimelineItemView>`.
  - `#[derive(uniffi::Record)] pub struct TimelineItemView { id: String, ordinal: u64, kind: TimelineKind, text: String }` ; `#[derive(uniffi::Enum)] pub enum TimelineKind { User, Assistant, Tool, Approval { request_id: String }, Other }`, converti depuis `TurnItemKind`.
  - Les trames `stream_append` (voir `crates/fondation-remote/src/stream_deltas.rs`) ajoutent le texte à l'élément visé et émettent `TimelineDelta { thread_id }` ; un élément `ApprovalRequest` émet aussi `ApprovalRequested`.

- [ ] **Step 1 : test `turn_streams_into_timeline`** : créer projet et fil, lancer un tour (`StartTurn`, provider `replay`) par HTTP, `open_thread` ; l'observateur reçoit au moins un `TimelineDelta` et la timeline finit avec un élément `Assistant` au texte non vide.
- [ ] **Step 2 : test `approval_is_announced`** : tour dont le texte contient `/approve` (voir `crates/fondation-providers/src/replay.rs:610-625`) ; l'observateur reçoit `ApprovalRequested` et la timeline contient `TimelineKind::Approval`.
- [ ] **Step 3 : les deux échouent ; implémenter ; les deux passent**
- [ ] **Step 4 : commit**

```bash
git add -- crates/fondation-client-core
git commit -m "Client core: thread timeline, streamed deltas and approval events"
```

### Task 7 : commandes typées

**Files :**
- Create : `src/commands.rs`, `tests/commands.rs`

**Interfaces :**
- Consumes : transport ; `fondation_protocol::OrchestrationCommand` (`lib.rs:1475`).
- Produces (FFI, toutes `async`, POST `/api/dispatch` avec `{ "idempotency_key": "k_<uuid>", "command": … }`) :
  - `send_message(thread_id: String, text: String) -> Result<String /*run_id*/, ClientError>`
  - `create_thread(project_id: String, provider_instance_id: String, text: String) -> Result<String /*thread_id*/, ClientError>`
  - `answer_approval(thread_id: String, request_id: String, approve: bool) -> Result<(), ClientError>`
  - `interrupt(thread_id: String) -> Result<(), ClientError>`
  - `dispatch_json(command_json: String) -> Result<(), ClientError>` : porte pour les commandes pas encore typées ; le JSON est validé en `OrchestrationCommand` avant envoi, sinon `Server { code: 400, .. }` sans appel réseau.
  - Les variantes et champs exacts se lisent dans `OrchestrationCommand` ; ne pas inventer de champ.

- [ ] **Step 1 : test `approve_unblocks_turn`** : suite du test d'approbation de la tâche 6 ; `answer_approval(.., true)` puis la timeline reçoit un élément après l'approbation en moins de 5 s.
- [ ] **Step 2 : test `create_thread_then_message`** : `create_thread` puis `send_message` ; deux `run_id` distincts et le fil apparaît dans `shell().active_threads`.
- [ ] **Step 3 : test `dispatch_json_rejects_garbage`** : client attaché à `http://127.0.0.1:1` (injoignable) ; `dispatch_json("{\"nope\":1}")` renvoie `Server { code: 400, .. }` et pas `Network`, ce qui prouve qu'aucun appel réseau n'est parti.
- [ ] **Step 4 : les trois échouent ; implémenter ; les trois passent**
- [ ] **Step 5 : commit**

```bash
git add -- crates/fondation-client-core
git commit -m "Client core: typed commands and validated dispatch_json"
```

### Task 8 : cache SQLite hors ligne

**Files :**
- Create : `src/cache.rs`, `tests/cache.rs`
- Modify : `src/client.rs`

**Interfaces :**
- Consumes : état du shell et des timelines.
- Produces : `<data_dir>/client-cache.sqlite`, `PRAGMA user_version = 1`, tables `shell(env TEXT PRIMARY KEY, json TEXT, saved_at_ms INTEGER)` et `thread_page(thread_id TEXT PRIMARY KEY, json TEXT, saved_at_ms INTEGER)`. `FondationClient::new` charge le dernier shell ; `shell()` le rend avant toute connexion. Écriture après chaque `refresh_shell` et `open_thread` réussis.

- [ ] **Step 1 : test `shell_survives_restart_offline`** : client A attaché, `refresh_shell`, détruit ; client B sur le même dossier, sans `attach` : `shell()` rend les mêmes projets et `connection_state()` vaut `Offline`.
- [ ] **Step 2 : test `corrupt_cache_is_dropped`** : écrire des octets aléatoires dans `client-cache.sqlite` ; `new` réussit, `shell()` vaut `None`, puis `attach` + `refresh_shell` réécrit un cache valide.
- [ ] **Step 3 : test `older_schema_is_dropped`** : base avec `user_version = 0` ; même attente que l'étape 2.
- [ ] **Step 4 : les trois échouent ; implémenter ; les trois passent**
- [ ] **Step 5 : commit**

```bash
git add -- crates/fondation-client-core
git commit -m "Client core: offline SQLite cache with schema version and corruption recovery"
```

### Task 9 : Noise_IK et mux de Fondation Connect

**Files :**
- Create : `src/connect/mod.rs`, `src/connect/noise.rs`, `src/connect/mux.rs`
- Modify : `Cargo.toml` de la crate (`snow = "0.10"`)
- Test : modules `tests` de `noise.rs` et `mux.rs`

**Interfaces :**
- Consumes : rien du cœur ; références : `crates/fondation-remote/src/cloud_relay.rs:1395-1440` (répondeur), `crates/fondation-remote/src/cloud_mux.rs` (trames), `apple/Packages/FondationKit/Sources/FondationKit/AccountNoise.swift` et `RelayMux.swift` (initiateur actuel).
- Produces :
  - `pub(crate) struct NoiseInitiator { pub fn new(local_static: [u8; 32], remote_static: [u8; 32], prologue: &[u8]) -> Self; pub fn write_hello(&mut self, payload: &[u8]) -> Vec<u8>; pub fn read_reply(self, msg: &[u8]) -> Result<NoiseSession, ClientError> }`
  - `pub(crate) struct NoiseSession { pub fn seal(&mut self, plain: &[u8]) -> Vec<u8>; pub fn open(&mut self, cipher: &[u8]) -> Result<Vec<u8>, ClientError> }`
  - `pub(crate) fn encode_frame(stream_id: u32, kind: FrameKind, body: &[u8]) -> Vec<u8>` et `decode_frame(&[u8]) -> Result<(u32, FrameKind, Vec<u8>), ClientError>`, octet pour octet comme `cloud_mux.rs`.

- [ ] **Step 1 : test `handshake_with_daemon_responder`** : un répondeur construit exactement comme dans `cloud_relay.rs` (même motif, même prologue) ; `NoiseInitiator` termine la poignée de main ; `seal` d'un côté, `open` de l'autre rend le texte.
- [ ] **Step 2 : test `wrong_remote_key_fails`** : clé distante fausse ; `read_reply` renvoie une erreur.
- [ ] **Step 3 : test `mux_round_trip`** : `decode_frame(encode_frame(7, Data, b"abc"))` rend `(7, Data, b"abc")`, et une trame de `cloud_mux.rs` encodée par le démon (vecteur copié de ses tests) se décode à l'identique.
- [ ] **Step 4 : les trois échouent ; implémenter ; les trois passent**
- [ ] **Step 5 : commit**

```bash
git add -- crates/fondation-client-core
git commit -m "Client core: Noise_IK initiator and relay mux frames matching the daemon"
```

### Task 10 : compte, certificat d'appareil et relais de bout en bout

**Files :**
- Create : `src/connect/account.rs`, `src/connect/relay.rs`, `tests/connect_e2e.rs`

**Interfaces :**
- Consumes : `NoiseInitiator`, `NoiseSession`, mux (tâche 9). Références : `AccountAPI.swift`, `AccountCrypto.swift`, `AccountRelayTunnel.swift:648`, `crates/fondation-remote/src/cloud_certs.rs:39-101`, `docs/account/SPEC.md`.
- Produces (FFI) :
  - `pub async fn FondationClient::account_sign_in_with_code(&self, service_url: String, email: String, code: String) -> Result<(), ClientError>`
  - `pub async fn FondationClient::account_machines(&self) -> Result<Vec<MachineView>, ClientError>` ; `MachineView { id: String, name: String, online: bool }`
  - `pub async fn FondationClient::attach_via_connect(&self, machine_id: String) -> Result<(), ClientError>` : ouvre `/v1/relay/connect`, fait la poignée de main, puis sert le même transport HTTP et WebSocket que `attach` à travers le tunnel.
  - `pub async fn FondationClient::register_push_token(&self, platform: PushPlatform, token: String) -> Result<(), ClientError>` ; `#[derive(uniffi::Enum)] pub enum PushPlatform { Fcm, Wns, Apns }`. Même route que `PushRegistration.swift` ; côté serveur seul APNs est servi aujourd'hui, FCM et WNS arrivent avec les sous-projets 2 et 4. Ce cœur se contente d'envoyer le jeton avec sa plateforme. Le spec prévoyait un callback `PushTokenProvider` : remplacé par cet appel explicite, plus simple, l'app connaît déjà son jeton.
  - Clés `SecureStore` : `account_session`, `device_key`, `device_cert`.

- [ ] **Step 1 : test `connect_e2e` (`#[ignore]`, lancé si `FONDATION_E2E_ACCOUNT_URL` et `FONDATION_E2E_MAIL_TEST_KEY` sont définies)** : inscription par code sur une adresse `@fondation-test.invalid` (code lu par `GET /v1/test/mailbox`), enrôlement d'un démon de test (même chemin que la preuve de bout en bout de `services/account/infra/README.md`), approbation de l'appareil, `attach_via_connect`, puis `refresh_shell()` rend les projets du démon.
- [ ] **Step 2 : il échoue ; implémenter ; il passe contre le service de compte en ligne**

Run : `FONDATION_E2E_ACCOUNT_URL=<url> FONDATION_E2E_MAIL_TEST_KEY=<secret> cargo test -p fondation-client-core --test connect_e2e -- --ignored`
Expected : `test result: ok. 1 passed`. La clé de test vient de `request_secret`, jamais du dépôt.

- [ ] **Step 3 : commit**

```bash
git add -- crates/fondation-client-core
git commit -m "Client core: account sign-in, device certificate and Connect relay attach"
```

### Task 11 : bindings Kotlin et test de fumée JVM

**Files :**
- Create : `scripts/client-core/gen-bindings.sh`, `android/core-bindings/build.gradle.kts`, `android/core-bindings/settings.gradle.kts`, wrapper Gradle 8.14 (`gradle wrapper --gradle-version 8.14`), `android/core-bindings/.gitignore` (ignore `src/main/kotlin/uniffi/`), `android/core-bindings/src/test/kotlin/SmokeTest.kt`
- Generated (non commité, régénéré au build) : `android/core-bindings/src/main/kotlin/uniffi/`

**Interfaces :**
- Consumes : toute la surface FFI des tâches 2 à 10.
- Produces : `scripts/client-core/gen-bindings.sh <kotlin|csharp> <out-dir>` ; module Gradle `core-bindings` (JNA `5.17.0`, Kotlin coroutines) qui charge `libfondation_client_core.so`.

- [ ] **Step 1 : test `SmokeTest`** : créer `FondationClient` sur un dossier temporaire avec un `SecureStore` en mémoire ; `attach("http://127.0.0.1:1", null)` lève `ClientException.Network` ; l'observateur a reçu `ConnectionStateChanged(Offline)` ou `Connecting`.
- [ ] **Step 2 : il échoue (bindings absents) ; écrire le script et le module ; il passe**

Run : `scripts/client-core/gen-bindings.sh kotlin android/core-bindings/src/main/kotlin && (cd android/core-bindings && ./gradlew test)`
Expected : `BUILD SUCCESSFUL`, 1 test passé.

- [ ] **Step 3 : commit**

```bash
git add -- scripts/client-core/gen-bindings.sh android/core-bindings/build.gradle.kts android/core-bindings/settings.gradle.kts android/core-bindings/gradlew android/core-bindings/gradlew.bat android/core-bindings/gradle android/core-bindings/src/test android/core-bindings/.gitignore
git commit -m "Client core: Kotlin bindings and JVM smoke test"
```

### Task 12 : bindings C#, test de fumée Windows et CI

**Files :**
- Create : `windows/Fondation.Core/Fondation.Core.csproj`, `windows/Fondation.Core.Tests/Fondation.Core.Tests.csproj`, `windows/Fondation.Core.Tests/SmokeTest.cs`
- Modify : `.github/workflows/ci.yml` (deux jobs : `client-core-android`, `client-core-windows`)

**Interfaces :**
- Consumes : `gen-bindings.sh csharp` (tâche 11), mode async C# (tâche 1).
- Produces : bibliothèque `Fondation.Core` (net9.0) qui embarque `fondation_client_core.dll` ; jobs CI qui gardent la crate verte sur Android et Windows.

- [ ] **Step 1 : test xUnit `AttachUnreachableThrowsNetwork`** sur `fondev-win` : même scénario que le test Kotlin ; `await Assert.ThrowsAsync<ClientException.Network>(...)` ; l'observateur a reçu un `ConnectionStateChanged`.
- [ ] **Step 2 : il échoue ; générer, câbler le csproj ; il passe**

Run (sur `fondev-win`) : `cargo build -p fondation-client-core --release; bash scripts/client-core/gen-bindings.sh csharp windows/Fondation.Core/Generated; dotnet test windows/Fondation.Core.Tests`
Expected : `Passed!  - Failed: 0, Passed: 1`.

- [ ] **Step 3 : jobs CI**

`client-core-android` sur `ubuntu-24.04` : `cargo ndk -t arm64-v8a -t x86_64 build -p fondation-client-core`, puis `cargo test -p fondation-client-core`. `client-core-windows` sur `windows-latest` : `cargo build -p fondation-client-core`, génération C#, `dotnet test windows/Fondation.Core.Tests`. Mêmes étapes de checkout robustes que le job `linux` existant (`ci.yml:177-201`).

- [ ] **Step 4 : commit**

```bash
git add -- windows/Fondation.Core windows/Fondation.Core.Tests .github/workflows/ci.yml
git commit -m "Client core: C# bindings, Windows smoke test and CI jobs for Android and Windows"
```

- [ ] **Step 5 : pousser `feat/client-core` et vérifier les deux jobs verts**

Expected : `client-core-android` et `client-core-windows` en succès sur le run de la branche. Ouvrir une PR seulement avec l'accord de Quentin.
