# 05 — Schéma Système Complet & Plan d'Implémentation (**Fondation Ultra**)

Document directeur d'architecture et d'exécution pour construire **Fondation Ultra** (daemon Rust `fondationd` + cœur partagé `fondation-client-core` + clients natifs `FondationMac`, `FondationMobile`, `FondationWatch`).

---

## 1. Schémas d'architecture du système complet

### 1.1 Vue système bout-en-bout (Clients Apple → Transport → Daemon Rust → Agents)

```mermaid
flowchart TB
    subgraph APPLE["Couche Clients Natifs Apple (Swift 6 / SwiftUI / AppKit / UIKit)"]
        MAC["FondationMac (macOS)\nSidebar Liquid Glass + T3 Inset Sheet\n7 Surfaces + Pop-outs + Apple Speech"]
        IOS["FondationMobile (iOS / iPadOS)\nFirst-frame Cache + Live Activities\nWidgets + Share Ext + Trackpad iPad"]
        WATCH["FondationWatch (watchOS)\nApprobation 1-tap + Complication"]
    end

    subgraph CORE["Cœur Client Partagé (Rust -> UniFFI XCFramework)"]
        CC["fondation-client-core\nSuperviseur Connexion (Socket Race + QUIC)\nCache SQLite Local · Décodeur postcard/zstd · tree-sitter"]
    end

    subgraph NET["Transport & Sécurité (fondation-remote + fondation-auth)"]
        WS["Local / LAN\nWebSocket TLS épinglé (QR Ed25519)"]
        QUIC["Mobile / Tailscale / SSH\nQUIC (quinn) · Migration Wi-Fi/5G\nTailscale passif (getifaddrs)"]
        RELAY["Relais E2EE (V2)\nNoise XX/IK aveugle + APNs Push"]
    end

    subgraph DAEMON["Daemon Serveur (fondationd — Binaire unique < 15 Mo)"]
        ROUTER["Routeur RPC Binaire\n18 Scopes DPoP · Tickets WS"]
        ORCH["fondation-orchestrator (PUR, 0 I/O)\nMachine à états RunState\nCommand -> Events + Outbox"]
        SINK["EventSink (1 Tx SQLite WAL)"]
        STORE["fondation-store\n22 Tables WAL · tantivy FTS\nAssets BLAKE3 · Atomic Config"]
        HUB["CommandOutputHub\nRing buffer 1 Mo en mémoire\n(jamais dans SQLite)"]
        WORKER["EffectWorker\n1 Lane ordonnée / Thread"]
        GIT["fondation-git\ngix (<5ms) + Checkpoints RAII\nWorktrees lockés + Push Hooks"]
        PTY["fondation-pty\nportable-pty + VT Grid (DirtyRow)"]
        MCP["fondation-mcp\nServeur MCP / thread + /mcp OAuth\n16 Toolkits + tool_search"]
    end

    subgraph EXT["Agents & Écosystème"]
        CLAUDE["Claude Code\nCLI stream-json"]
        CODEX["Codex\napp-server JSON-RPC"]
        ACP["Agents ACP + Registry\n(Antigravity, OpenCode, Kiro, Pi...)"]
        REPLAY["Provider Replay\nFixtures NDJSON (CI / Bench)"]
        FORGE["Forges & Secrets\nGitHub / GitLab / Linear / Keychain / 1Password"]
    end

    MAC --> CC
    IOS --> CC
    WATCH --> IOS
    CC --> WS
    CC --> QUIC
    CC --> RELAY
    WS --> ROUTER
    QUIC --> ROUTER
    RELAY --> ROUTER

    ROUTER --> ORCH
    ROUTER --> HUB
    ORCH --> SINK
    SINK --> STORE
    SINK --> WORKER
    SINK -.->|"Deltas postcard+zstd"| ROUTER

    WORKER --> CLAUDE
    WORKER --> CODEX
    WORKER --> ACP
    WORKER --> REPLAY
    WORKER --> GIT
    WORKER --> PTY
    WORKER --> FORGE
    CLAUDE --> MCP
    CODEX --> MCP
    ACP --> MCP
    MCP --> ROUTER
    CLAUDE -.->|"Stdout live"| HUB
    PTY -.->|"DirtyRow 120Hz"| ROUTER
```

### 1.2 Cycle de vie exact d'un tour (`Prompt → Steer → Checkpoint → Pixel < 8 ms`)

```mermaid
sequenceDiagram
    participant UI as FondationMac / Mobile (SwiftUI)
    participant CC as fondation-client-core (Rust)
    participant API as fondationd RPC (18 Scopes)
    participant O as Orchestrator + EventSink (SQLite)
    participant W as EffectWorker (Lane Thread)
    participant A as Agent (Claude / Codex / ACP)
    participant G as fondation-git (gix)

    UI->>CC: sendTurn(threadId, text, attachments)
    CC->>API: Frame postcard (Command::SendTurn + idempotencyKey)
    API->>O: decide() [PUR, 0 I/O] -> 1 Tx SQLite (Event + Projection + Receipt + Outbox)
    O-->>API: CommandReceipt (intent committed)
    API-->>CC: Ack + Delta(UserMessage + RunState::Starting)
    CC-->>UI: AsyncStream -> Render (< 8 ms)

    O->>W: Outbox::StartProviderTurn
    W->>A: stdin JSON (stream-json / JSON-RPC) + MCP URL
    A-->>W: TurnStarted + TextDelta / ToolCall
    W->>O: Command::RecordProviderEvent
    O-->>CC: Delta binaire (jamais de snapshot complet)
    A-->>API: Stdout commande -> CommandOutputHub (RAM only)

    Note over UI,A: Si l'utilisateur tape pendant le tour -> Steer (marqué delivered_at)
    A-->>W: TurnCompleted (durée provider figée ici)
    W->>O: Command::CompleteProviderTurn -> RunState::AwaitingCheckpoint
    O->>W: Outbox::CaptureCheckpoint
    W->>G: gix snapshot -> refs/fondation/checkpoints/<thread>/<n> (RAII Drop)
    G-->>W: CheckpointCaptured (+142 -38)
    W->>O: Command::CommitCheckpoint -> RunState::Completed
    O-->>CC: Delta(Checkpoint + DiffStats) -> UI
```

### 1.3 Graphe des dépendances Cargo & Apple

```mermaid
flowchart LR
    PROTO["fondation-protocol\n(0 deps lourdes)"]
    AUTH["fondation-auth\n(ed25519, blake3)"]
    ORCH["fondation-orchestrator\n(100% pur, 0 I/O)"]
    STORE["fondation-store\n(rusqlite WAL, tantivy)"]
    GIT["fondation-git\n(gix + git CLI)"]
    PTY["fondation-pty\n(portable-pty + vte)"]
    PROV["fondation-providers\n(Claude, Codex, ACP, Replay)"]
    MCP["fondation-mcp\n(16 toolkits)"]
    REM["fondation-remote\n(axum WS, quinn QUIC, snow)"]
    BIN["fondationd\n(binaire serveur + CLI)"]
    CC["fondation-client-core\n(UniFFI + tree-sitter)"]
    SWIFT["FondationKit (Swift 6)\nMac · iOS · iPadOS · Watch"]

    PROTO --> AUTH
    PROTO --> ORCH
    PROTO --> STORE
    PROTO --> GIT
    PROTO --> PTY
    PROTO --> PROV
    PROTO --> MCP
    PROTO --> REM
    PROTO --> CC
    AUTH --> REM
    AUTH --> MCP
    AUTH --> CC
    ORCH --> BIN
    STORE --> BIN
    GIT --> BIN
    PTY --> BIN
    PROV --> BIN
    MCP --> BIN
    REM --> BIN
    REM --> CC
    CC -->|"XCFramework"| SWIFT
```

---

## 2. Contrats techniques de démarrage (Socle MVP)

### 2.1 Protocole filaire (`fondation-protocol`)
```rust
#[derive(Serialize, Deserialize)]
pub struct WireFrame {
    pub protocol_version: u16,        // Négocié dans ClientHello/ServerHello
    pub request_id: Option<u64>,      // Corrélation RPC req/resp
    pub payload: FramePayload,
}

pub enum FramePayload {
    Hello { client_caps: ClientCaps, resume_tokens: Vec<StreamCursor> },
    RpcRequest { method: RpcMethod, scope_token_id: u32, body: Vec<u8> },
    RpcResponse { result: Result<Vec<u8>, RpcError> },
    StreamDelta { stream_id: u32, seq: u64, delta: StreamEvent },
    CommandOutputChunk { cmd_id: u64, seq: u64, bytes: Vec<u8> }, // Hors SQLite
    TerminalGridDiff { term_id: u32, rows: Vec<DirtyRow> },       // 60/120 Hz coalescé
    Ping(u64),
    Pong(u64),
}
```
- Compression `zstd` appliquée automatiquement si `encoded.len() > 512` (flag bit dans l'en-tête de trame).

### 2.2 Schéma SQLite minimal du Jalon 1 (`fondation-store`)
```sql
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;

CREATE TABLE events (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    thread_id TEXT NOT NULL,
    event_type TEXT NOT NULL,
    payload BLOB NOT NULL,      -- postcard binaire
    created_at INTEGER NOT NULL
);
CREATE INDEX idx_events_thread_seq ON events(thread_id, seq);

CREATE TABLE command_receipts (
    idempotency_key TEXT PRIMARY KEY,
    result BLOB NOT NULL,
    created_at INTEGER NOT NULL
);

CREATE TABLE outbox_effects (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    thread_id TEXT NOT NULL,
    effect_type TEXT NOT NULL,
    payload BLOB NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending', -- pending | running | done | retired
    created_at INTEGER NOT NULL
);
CREATE INDEX idx_outbox_lane ON outbox_effects(thread_id, status, id);

CREATE TABLE proj_projects (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    root_path TEXT NOT NULL UNIQUE,
    settings_json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE proj_threads (
    id TEXT PRIMARY KEY,
    project_id TEXT NOT NULL REFERENCES proj_projects(id),
    parent_thread_id TEXT,
    title TEXT NOT NULL,
    branch TEXT,
    worktree_path TEXT,
    provider_instance_id TEXT NOT NULL,
    model_id TEXT,
    runtime_mode TEXT NOT NULL, -- supervised | auto_accept_edits | auto | full_access
    run_state TEXT NOT NULL,    -- idle | starting | running | awaiting_input | ...
    settled_at INTEGER,
    last_seq INTEGER NOT NULL DEFAULT 0,
    updated_at INTEGER NOT NULL
);
CREATE INDEX idx_threads_active ON proj_threads(settled_at, updated_at DESC);

CREATE TABLE proj_turn_items (
    id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL REFERENCES proj_threads(id),
    run_id TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    item_kind TEXT NOT NULL,
    payload BLOB NOT NULL,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX idx_items_order ON proj_turn_items(thread_id, ordinal);

CREATE TABLE assets (
    hash_blake3 TEXT PRIMARY KEY,
    mime TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    stored_path TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
```

### 2.3 Surface UniFFI (`fondation-client-core` → Swift 6)
- Exposition via `uniffi::export` (proc-macros Rust, zéro fichier `.udl` manuel à maintenir) :
  - `FondationClient::new(db_path: String) -> Arc<Self>`
  - `pair_with_qr(qr_uri: String) async -> Result<EnvironmentDescriptor, ClientError>`
  - `connect(env_id: String) async -> Result<(), ClientError>`
  - `on_foreground()` / `on_network_changed()` (déclenche probe + course de socket)
  - `dispatch(env_id: String, cmd: ClientCommand) async -> Result<CommandReceipt, ClientError>`
  - `subscribe_shell(env_id: String, listener: Box<dyn ShellListener>)` (poussé vers `AsyncStream` Swift)
  - `subscribe_thread(env_id: String, thread_id: String, limit: u32, listener: Box<dyn ThreadListener>)`
  - `load_cached_shell() -> ShellSnapshot` (synchrone, < 2 ms, pour premier commit instantané iOS/Mac)
  - `highlight_code(lang: String, source: String) -> Vec<HighlightSpan>` (`tree-sitter` partagé).

---

## 3. Plan d'implémentation complet (Jalons 0 → 3)

### Jalon 0 — Fondations, Mesures de référence & Harnais CI (Semaines 1–2)

**Objectif :** poser le repo, les budgets CI et la baseline chiffrée avant d'écrire la moindre feature.

| Tâche | Livrable | Critère de validation |
| --- | --- | --- |
| **0.1** Mesures manquantes T3 Code | Compléter [brainstorm-t3code-rust.md](../brainstorm-t3code-rust.md) (relance à chaud, 10 threads actifs, streaming, gros diff) | Tableau de référence complet sur le même Mac M5 Max |
| **0.2** Init workspace Cargo | `Cargo.toml` + squelettes des 11 crates + `fondation-provider-replay` | `cargo check --workspace` < 15 s, binaire release `fondationd` < 5 Mo |
| **0.3** Harnais CI de performance | `bench/server_bench` (idle RAM, cold start, scaling 10 threads, soak 5 min) + `bench/wire_bench` | CI échoue si RAM idle > 15 Mo ou cold start > 50 ms |
| **0.4** Pipeline Rust → Swift | `scripts/build-xcframework.sh` + `FondationKit` SPM + app SwiftUI minimale Mac & iOS | Appel `FondationClient::version()` réussi sur macOS arm64 et iOS Simulator |

---

### Jalon 1 (MVP) — Daily Driver Local Mac + Compagnon iPhone LAN (Semaines 3–8)

**Objectif :** remplacer T3 Code sur un workflow réel Claude Code sur Mac, avec approbation en direct depuis l'iPhone en LAN, et prouver les gains de performance face à T3.

| Semaine | Bloc | Contenu exact | Validation |
| --- | --- | --- | --- |
| **S3** | **Protocole & Store** | `fondation-protocol` (`postcard+zstd`), `fondation-store` (schéma WAL 10 tables MVP, `write_atomic`, assets BLAKE3), `fondation-orchestrator` (`RunState` pure + tests de propriété `steer`/`cancel`/`failed-checkpoint`) | 100 % des transitions `RunState` testées sans I/O |
| **S4** | **Daemon, Auth & Replay** | `fondationd` HTTP/WS (`axum`), `fondation-auth` (Ed25519, QR code LAN TLS épinglé, 18 scopes, tickets WS), `EffectWorker` par lane, `CommandOutputHub` RAM, adapter **Replay** | 10 threads Replay concurrents < 30 Mo RSS, 0 ms de gel réseau |
| **S5** | **Claude Code & Git Diff** | Adapter natif **Claude Code** (`claude -p --input-format stream-json --output-format stream-json`), `fondation-git` (`gix` status/diff/branches), capture des approbations & questions | Conversation complète Claude + diff live + arrêt propre (*Early Stop*) |
| **S6** | **`fondation-client-core`** | Superviseur connexion unique, cache SQLite local, pagination bornée + gaps, `tree-sitter` highlight, bindings UniFFI Swift `AsyncStream` | Reconnexion auto après redémarrage daemon sans perte de delta |
| **S7** | **`FondationMac` (SwiftUI)** | Layout validé ([mockup-t3.html](./mockup-t3.html)) : **sidebar transparente Liquid Glass** + feuille opaque Sombre/Warm Paper, timeline virtualisée 120 fps, composer Steer/Queue, cartes Approbation/Plan/Question, panneau droit Diff + Files, helper `fondationd` embarqué | RAM client < 80 Mo, cold start total < 150 ms, 120 fps sur 10k messages |
| **S8** | **`FondationMobile` (iOS MVP) & Bench** | Appairage QR caméra sur LAN, accueil orienté approbations (swipe 1 geste), vue Chat + Diff, premier frame instantané depuis cache, **comparatif chiffré complet Fondation Ultra vs T3 Code** | Approbation iPhone → Mac < 50 ms en LAN ; rapport A/B publié |

---

### Jalon 2 (V1) — Parité Quotidienne Complète & Remote (Semaines 9–16)

**Objectif :** couvrir 100 % du quotidien développeur sur Mac, iPad, iPhone et Apple Watch, en local comme à distance.

| Semaine | Bloc | Contenu exact | Validation |
| --- | --- | --- | --- |
| **S9–S10** | **Multi-Providers & MCP** | Adapter natif **Codex** (`codex app-server` JSON-RPC), client **ACP strict + ACP Registry** (Antigravity, OpenCode, Kiro, Pi…), multi-instances par driver, `fondation-mcp` (serveur interne par thread + `/mcp` OAuth PKCE + toolkits `orchestrator`, `thread`, `project`, `worktree`, `pullRequests`, `tool_search`), sous-agents + délégation cross-provider + compaction arrière-plan sur fork | Changement Claude ↔ Codex en plein thread avec `ContextHandoff` ; approbation sous-agent inline |
| **S11–S12** | **Git avancé, Checkpoints & PR** | Worktrees isolés par thread (verrou + `git-common-dir`), checkpoints cachés `refs/fondation/checkpoints/*` avec garde RAII + rollback coordonné conversation/disque, garde-fou **push hooks par digest BLAKE3**, commentaires inline sur diffs envoyés à l'agent, intégration **GitHub PR** (création, checks CI, logs, review, merge 1-clic) | Zéro `tmp_objdir` orphelin après timeout ; rollback refusé proprement si provider sans rollback |
| **S13** | **Terminal VT & Recherche** | `fondation-pty` (`portable-pty` + grille VT serveur `DirtyRow` 120 Hz), terminal natif CoreText/Metal Mac & iPad (avec barre flèches/Ctrl iOS + scroll trackpad iPad + `⌘F`), indexation plein texte **`tantivy`** + palette `⌘K`, pop-outs multi-fenêtres macOS | `yes` à 100k lignes/s ne dégrade ni le CPU client ni le réseau |
| **S14–S15** | **QUIC, Remote & Secrets** | Transport **QUIC (`quinn`)** avec migration Wi-Fi ↔ 5G, détection **Tailscale 100 % passive** (`getifaddrs`, zéro spawn CLI), tunnels SSH, Keychain + 1Password + `request_secret`, `launchd` background service + `keepAwake`, sonde ressources + quotas live (`usage_limit` + `autoResume`/`snooze`) | Bascule Wi-Fi → 5G sans déconnexion ; routes LAN/Tailscale 100 % autonomes |
| **S16** | **Expérience Apple complète** | Dictée on-device `Apple Speech` + `readAloud`, **Live Activities & Dynamic Island**, **Widgets**, **Share Extension**, **`FondationWatch`** (approbation 1-tap), vue **Flotte** & **Triage**, export/replay hors ligne d'un thread | Parcours complet Mac → verrouillage → approbation Apple Watch |

---

### Jalon 3 (V2) — Écosystème Complet & Multi-Machines (Semaines 17–24)

| Bloc | Contenu exact |
| --- | --- |
| **Relais E2EE & APNs** | Relais léger aveugle (Noise XX/IK, zéro compte obligatoire) + passerelle notifications push APNs chiffrées pour approbations hors LAN/Tailscale |
| **Peer Links & Handoff** | Connexion multi-machines (Mac ↔ VPS), `linkOrigin` immuable, rétrécissement des permissions (`Mode-Limit`), transfert portable de thread + branche |
| **Surfaces avancées** | **Browser Preview** (`WKWebView` automatisable `preview_*` + barre d'annotations + proxy SOCKS5 loopback vérifié par UID), **Device Panel** (Simulateur iOS local/SSH), **HTML/Graphiques inline** (`html_preview`/`html_render`) |
| **Automations & Trackers** | Tâches planifiées (cron + webhooks + scripts gate approuvés), **Workflows** multi-étapes durables, forges étendues (**GitLab**, **Forgejo**, **Bitbucket**), trackers (**Linear**, **Jira**), Guest links HMAC |
| **Client Web WASM (optionnel)** | Compilation `fondation-client-core` en WASM + UI minimaliste sans proxy pour accès ponctuel depuis un navigateur tiers |

---

## 4. Registre des risques techniques & Mitigations

| Risque | Impact | Mitigation prévue dès Jalon 0–1 |
| --- | --- | --- |
| **Évolution des protocoles CLI agents** (`claude stream-json`, `codex app-server`) | Casse un adapter lors d'une mise à jour vendeur | Isolation totale derrière `ProviderAdapter` + tests de replay sur vraies traces enregistrées + priorité au protocole standard **ACP** dès qu'un agent l'expose |
| **Performances `LazyVStack` SwiftUI sur 10 000+ messages** | Saccades au scroll ou pics RAM | Pré-mesure des blocs + bascule vers `NSTableView` (macOS) / `UICollectionView` (iOS) wrappés dans `NSViewRepresentable` / `UIViewRepresentable` si la cible 120 fps n'est pas tenue |
| **Surcharge FFI Rust ↔ Swift à haute fréquence** | Latence sur streaming tokens ou grille terminal | Batching côté Rust par frame (8 ms / 120 Hz) avant de franchir la frontière UniFFI : au plus 120 appels FFI/seconde par vue active |
| **Sandbox App Store vs exécution locale (`fondationd`)** | macOS App Store interdit le spawn libre de CLIs (`claude`, `git`, `ssh`) | Distribution macOS **hors App Store** (signée + notarisée Apple Developer ID + Sparkle + Homebrew Cask) ; App Store réservé à **iOS / iPadOS / watchOS** (clients réseau purs, 100 % conformes) |
| **Dérive fonctionnelle par rapport aux nouveautés T3** | Oubli d'une feature utile ajoutée sur `pingdotgg/t3code` | Script d'inventaire automatisé sur commit SHA épinglé pour produire un `diff` trimestriel des nouveaux RPC / outils MCP / réglages upstream |
