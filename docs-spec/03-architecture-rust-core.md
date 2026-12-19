# 03 — Spécification Architecture Rust Core & Serveur (`fondationd`)

Spécification technique complète du workspace Cargo partagé entre le daemon serveur (`fondationd`), le client CLI (`fondation`) et le cœur client natif embarqué sur macOS et iOS (`fondation-client-core` via UniFFI).

---

## 1. Budgets durs & Contraintes de conception

| Métrique | T3 Code mesuré (M5 Max) | Budget dur Rust | Mécanisme garantissant le budget |
| --- | --- | --- | --- |
| RAM daemon à vide (0 thread) | 186 Mo footprint (234 Mo RSS) | **< 15 Mo** | Zéro VM JS/GC, allocations bornées, `jemalloc` ou allocateur système |
| RAM daemon (10 threads actifs) | Non bornée (OOM `#49821` 7,9 Go) | **< 60 Mo** (hors agents) | Ring buffers bornés (`CommandOutputHub`), caches LRU stricts |
| Cold start daemon → prêt | ~945 ms | **< 50 ms** (UI totale < 150 ms) | Binaire natif statique, index SQLite sans scan complet |
| CPU au repos (60 s) | 1,7 % d'un cœur | **~0 %** (< 0,05 %) | Zéro polling timer ; purement événementiel (`kqueue` / `notify` / `tokio`) |
| Taille binaire serveur | 546 Mo (bundle Electron) | **< 15 Mo** | LTO + `strip = true` + `opt-level = "z"` ou `"s"` |
| Latence token → frame client | Non bornée | **< 8 ms** (120 Hz) | Trames binaires `postcard`, zéro double sérialisation JSON |
| Blocage boucle réseau sous charge disque | 12–46 s (`#52369`, `#49934`) | **0 ms** | SQLite, `gix`, FS et `spawn` isolés sur pools `spawn_blocking` dédiés |

---

## 2. Organisation du Workspace Cargo

```text
fondation-workspace/
├── Cargo.toml
├── crates/
│   ├── fondation-protocol/        # Types domaine, RPC, événements, encodage postcard/zstd, négociation version
│   ├── fondation-orchestrator/    # Machine à états PURE (sans I/O) : Command -> Vec<Event> + Vec<OutboxEffect>
│   ├── fondation-store/           # SQLite WAL (rusqlite), schéma V2 propre, écritures atomiques, index tantivy
│   ├── fondation-providers/       # Trait ProviderAdapter + Claude (stream-json) + Codex (JSON-RPC) + ACP + Replay
│   ├── fondation-git/             # Lecture gix (diff/status/refs), écriture git, worktrees lockés, checkpoints RAII
│   ├── fondation-pty/             # portable-pty + parser VT serveur (vte / libghostty-vt) -> diffs de grille
│   ├── fondation-mcp/             # Serveur MCP interne par thread + /mcp OAuth PKCE + passerelle MCP + tool_search
│   ├── fondation-auth/            # 18 scopes, Ed25519/DPoP, tickets WS, QR pairing, push-hook digest, asset BLAKE3
│   ├── fondation-remote/          # WebSocket (axum), QUIC (quinn), Tailscale passif, SSH, Noise E2EE relay client
│   ├── fondation-client-core/     # Runtime client partagé (UniFFI -> Swift macOS/iOS) : reconnect, cache, sync
│   └── fondationd/                # Binaire unique (daemon serveur + CLI `fondation`)
└── bench/
    ├── server_bench/          # Benchmarks CI : idle, scaling (10 threads), soak, cold start
    └── wire_bench/            # Budgets filaires RX+TX (comparaison A/B déterministe avec provider Replay)
```

### Dépendances Rust clés (sélection sobre et éprouvée)
- **Async & Réseau :** `tokio` (multi-thread), `axum` (HTTP/WS), `quinn` + `rustls` (QUIC/TLS), `snow` (Noise Protocol E2EE).
- **Sérialisation & Compression :** `serde`, `postcard` (binaire compact sans schéma lourd), `zstd` (streaming compression remote), `serde_json` (uniquement à la frontière CLI agents / MCP).
- **Stockage & Recherche :** `rusqlite` (`bundled`, WAL, `mmap_size`), `tantivy` (recherche plein texte locale incrémentale).
- **Git, PTY & Crypto :** `gix` (gitoxide), `portable-pty`, `vte` (ou FFI `libghostty-vt`), `ed25519-dalek`, `blake3`, `zeroize`.
- **Pont Apple :** `uniffi` (génération automatique Swift async/await + XCFramework).

---

## 3. Orchestration pure & Machine à états blindée (`fondation-orchestrator`)

Reprend le modèle `Orchestrator` → `EventSink` → `EffectWorker` de T3 en corrigeant ses classes de bugs historiques (`#54098`, `#53746`, `#44729`, `#53949`, `#54104`) grâce au typage exhaustif Rust.

### 3.1 Boucle de décision
```rust
pub struct Decision {
    pub events: Vec<DomainEvent>,
    pub effects: Vec<OutboxEffect>,
    pub receipt: CommandReceipt,
}

// Fonction PURE : aucun accès disque, réseau, horloge ou process.
pub fn decide(state: &ThreadState, cmd: Command, now: Timestamp) -> Result<Decision, DomainError>;
```

- **Transaction SQLite unique (`EventSink`) :** écrit `events` + met à jour les tables `proj_*` + enregistre `command_receipt` (idempotence) + insère `outbox_effects`, puis commit et diffuse les deltas sur le bus `tokio::sync::broadcast`.
- **Exécution isolée (`EffectWorker`) :** une *lane* ordonnée par `ThreadId` dépile les `outbox_effects` après commit et renvoie les résultats sous forme de nouvelles commandes. Au redémarrage, les effets liés à un PID provider disparu sont **clôturés proprement** (tous les outils, sous-agents et requêtes en attente passent en état terminal) et jamais rejoués à l'aveugle.

### 3.2 Machine à états d'un Run (élimination des bugs T3)
```rust
pub enum RunState {
    Starting { phase: StartupPhase, turn_started: bool },
    Running { pending_steers: VecDeque<SteerId> },
    AwaitingInput { request: RuntimeRequestId, queued_steers: VecDeque<SteerId> },
    Compacting { fork_session: ProviderSessionId }, // Compaction arrière-plan sans casser le tour
    PausedUsageLimit { reset_at: Timestamp, auto_resume: bool, snoozed: bool },
    AwaitingCheckpoint { completed_at: Timestamp }, // Durée provider figée, steers alignés derrière
    Completed,
    Cancelled,
    Failed { error: ProviderFailure },
}
```

**Invariants vérifiés par tests de propriété et replay :**
1. **Early Stop :** `CancelRun` avant `turn_started == true` place un drapeau d'annulation différée appliqué dès la réception de `TurnStarted` (jamais perdu ni bloqué).
2. **Steer vs Question (`#44729`, `#54045`) :** un steer reçu pendant `AwaitingInput` soit répond/refuse la requête active (si explicitement marqué `decline_with_feedback`), soit reste en `queued_steers` — il ne casse jamais la session ACP/provider.
3. **Steer vs Usage Limit (`#53746`) :** chaque steer porte un `delivered_at` persisté ; un `auto_resume` après `PausedUsageLimit` ne rejoue jamais un steer déjà accusé par le provider.
4. **Handoff de provider (`#54104`) :** changer de `ProviderInstanceId` en plein thread génère obligatoirement un `ContextHandoff` (résumé + fichiers + diff courant) avant d'ouvrir la nouvelle session, même après une tâche planifiée.
5. **Rollback sécurisé :** `RollbackCheckpoint` vérifie `capabilities.checkpointing.can_rollback_conversation` **avant** toute mutation Git/FS.
6. **Échecs avec checkpoint (`#54052`) :** un run qui passe `Failed` conserve le checkpoint pré-tour pour permettre *Edit from here* / restauration.

---

## 4. Schéma SQLite WAL propre (`fondation-store`)

Fini les 136 migrations et la coexistence V1/V2 (64 tables) de T3. `fondation-store` démarre sur **~22 tables normalisées**, toutes en mode `WAL`, `synchronous = NORMAL`, `foreign_keys = ON`, `busy_timeout = 5000`, et **exécutées exclusivement sur un pool dédié** (1 writer sérialisé + N readers en pool) :

- **Journal & Idempotence :** `events` (fenêtre bornée par thread, purge asynchrone), `command_receipts`, `outbox_effects`.
- **Projections cœur :** `proj_environments`, `proj_projects`, `proj_worktrees`, `proj_threads` (avec `parent_thread_id`, `link_origin`, `settled_at`, `snoozed_until`, `last_seq`), `proj_runs`, `proj_turn_items` (index `(thread_id, ordinal)` pour pagination bornée & gaps), `proj_plans`, `proj_checkpoints`, `proj_runtime_requests`, `proj_subagents`, `proj_provider_sessions`, `proj_context_handoffs`.
- **Assets & Médias :** `assets` (`hash_blake3`, `mime`, `size`, `stored_path`, `ref_count`) — **copie immuable content-addressed** dès l'attachement ou l'embed par un agent (résout `#54039` définitivement).
- **Auth & Remote :** `auth_pairing_links`, `auth_sessions` (scopes + clé DPoP), `peer_links`, `approved_layout_commands`, `approved_push_hooks`.
- **Automations & Forges :** `scheduled_tasks`, `webhook_deliveries`, `workflow_runs`, `workflow_steps`, `pr_links`, `pr_files_viewed`, `issue_links`.
- **Recherche plein texte :** index `tantivy` dans `~/.fondation/userdata/search_index/` mis à jour en asynchrone depuis les deltas `proj_turn_items` (jamais bloquant).
- **Intégrité disque (`#4750`, `#24486`) :** tous les fichiers JSON/config (`settings.json`, `connection-catalog.json`) sont écrits via `write_atomic` (`temp + sync_all + rename`) ; aucun shadow-home ne sépare jamais une base SQLite de son `-wal`/`-shm`.

---

## 5. Protocole Filaire & Transport (`fondation-protocol` + `fondation-remote`)

### 5.1 Transport dual WebSocket + QUIC
- **Local Mac & LAN :** WebSocket sur HTTP/1.1 (`axum`) sur loopback (`127.0.0.1:<port>`) ou LAN TLS auto-signé (épinglé par empreinte Ed25519 du QR code — résout `#26840` qui bloquait les liens LAN HTTP).
- **Mobile iOS / iPadOS :** WebSocket au MVP, puis **QUIC (`quinn`)** en V1 :
  - Un flux bidirectionnel de contrôle (RPC + `subscribeShell` / `subscribeThread`).
  - Des flux unidirectionnels indépendants pour `CommandOutputHub`, diffs lourds et uploads d'assets (**zéro head-of-line blocking**).
  - **Migration de connexion QUIC** : passage Wi-Fi ↔ 5G sans coupure ni reconnexion complète (`max_idle_timeout = 30s` sur profil mobile, `keep_alive = 10s`).

### 5.2 Encodage & Wire Budgets
- Trames binaires `postcard` + compression `zstd` (seuil > 512 octets) : **-60 à -80 % d'octets** par rapport au JSON de T3.
- Négociation de version & capacités à l'ouverture (`ClientHello` / `ServerHello`).
- **`subscribeShell` incrémental :** envoie uniquement les threads actifs/non archivés + curseur `seq_id`. Reprise par deltas stricts.
- **`subscribeThread` borné + gaps :** charge les N derniers items (ex. 80 items ou 256 Ko max). Saut vers un résultat `tantivy` renvoie une tranche détachée avec marqueur `Gap { from_ord, to_ord }`.
- **`CommandOutputHub` en mémoire :** ring buffer de 1 Mo max par commande active ; flux envoyé uniquement si le client a explicitement souscrit à cette commande.

### 5.3 Remote souverain sans friction
- **Tailscale passif (`#53901` résolu) :** détection d'IP Tailscale (`100.64.0.0/10`) en lisant uniquement les interfaces réseau locales (`getifaddrs`) ou le socket local en lecture seule — **jamais** de spawn automatique de la CLI Tailscale qui réactive *Connect on Demand*.
- **Routes indépendantes (`#38671`, `#52367` résolus) :** chaque route (LAN, Tailscale, SSH, Relais) porte son propre état de joignabilité, mais l'authentification repose sur la **clé Ed25519 directe de l'environnement** — une route LAN ou Tailscale fonctionne même si le relais cloud est hors ligne.
- **Relais E2EE (V2) :** relais léger aveugle (Noise XX/IK) + passerelle push APNs chiffrée (le relais ne voit jamais le code, les prompts ni les commandes).

---

## 6. Sous-systèmes critiques (`fondation-providers`, `fondation-git`, `fondation-pty`, `fondation-mcp`)

### 6.1 `fondation-providers`
- **`ProviderAdapter` trait async :** `health_check()` (100 % passif), `open_session()`, `send_turn()`, `steer()`, `cancel_turn()`, `respond_request()`, `rollback()`, `compact()`, `read_usage()`.
- **MVP :**
  - **Claude Code :** pilotage direct `claude -p --input-format stream-json --output-format stream-json` + injection config MCP + lecture sessions/usage.
  - **Replay :** provider déterministe lisant des fixtures NDJSON enregistrées pour tous les tests CI & benchmarks.
- **V1 :**
  - **Codex :** client JSON-RPC stdio direct sur `codex app-server`.
  - **ACP générique strict :** un seul client JSON-RPC stdio conforme ACP + gestionnaire ACP Registry (couvre Antigravity, OpenCode, Kiro, Pi, etc. sans code spécifique vendeur).
- **V2 :** OpenCode HTTP/SSE natif ; sidecar Node lancé uniquement à la demande pour d'éventuels agents SDK-TS purs (Cursor).

### 6.2 `fondation-git` (Checkpoints RAII & Worktrees sûrs)
- **Lectures (`gix`) :** `status`, `diff`, liste branches/commits, détection repo/worktrees — zéro fork de process `git`, temps < 5 ms.
- **Checkpoints (`refs/fondation/checkpoints/<thread>/<n>`) :** index temporaire isolé construit en mémoire / répertoire dédié sous `~/.fondation/tmp/` avec garde **RAII (`Drop`)** nettoyant tout artefact en cas de timeout ou d'erreur (résout `#26227`).
- **Worktrees :** verrou par worktree, vérification préalable qu'aucun autre thread actif ne partage le chemin (`#53415`), refus de suppression partielle si un process tient un fichier ouvert (`#53445`), export explicite du `git-common-dir` aux sandboxes (`#51355`).
- **Push hooks :** vérification par digest BLAKE3 de tous les hooks fichier + `hook.<name>.command` en dessous de Full access, exécution via répertoire de lanceurs éphémère dédié hors checkout.

### 6.3 `fondation-pty` (Grille VT côté serveur)
- Spawn PTY via `portable-pty`, alimentation d'un état d'écran VT côté serveur (`vte` / `libghostty-vt`).
- Coalescing à 60/120 Hz : envoi uniquement des **lignes sales (`DirtyRow`)** au client. Un terminal qui affiche 100 000 lignes/s ne sature ni le WebSocket ni l'UI SwiftUI.

### 6.4 `fondation-mcp` & Sécurité (`fondation-auth`)
- Serveur HTTP/Streamable-MCP loopback authentifié par thread injecté automatiquement dans les providers + endpoint `/mcp` OAuth PKCE pour agents externes.
- Implémentation progressive des 16 toolkits (avec `tool_search` / `tool_call` paresseux pour ne pas saturer le contexte des modèles).
- **18 scopes** vérifiés à chaque handler RPC ; réduction stricte sur les appairages ; secrets stockés dans **Apple Keychain** (+ intégration 1Password) et jamais sérialisés dans les projections.

---

## 7. Cœur Client Partagé (`fondation-client-core` → UniFFI Swift)

Écrit une seule fois en Rust et compilé en `FondationClientCore.xcframework` (macOS arm64 + iOS arm64 + iOS Simulator arm64) :

- **Propriétaire unique de connexion :** superviseur de reconnexion (backoff exponentiel + jitter, course de sockets au réveil mobile iOS, bascule transparente LAN → Tailscale → QUIC → Relais).
- **Cache local SQLite léger :** projections Shell + derniers threads lus stockés localement sur le Mac/iPhone → **affichage instantané au premier frame hors ligne**.
- **Surface UniFFI minimaliste :**
  - `FondationClient::connect(env_id)`, `disconnect()`, `on_app_foreground()`, `on_network_change()`
  - `dispatch(command)` (retourne un reçu immédiat)
  - Flux typés (`AsyncStream` Swift) : `shell_updates()`, `thread_updates(thread_id)`, `command_output(cmd_id)`, `terminal_grid(term_id)`, `diff_updates(thread_id)`
  - Helpers purs : recherche locale `tantivy` (Mac), parsing diff structuré, highlight syntaxique (`tree-sitter` en Rust partagé entre Mac et iOS — remplace `T3Highlights` C++ de Nitro !).
