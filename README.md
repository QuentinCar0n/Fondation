# Fondation Ultra

Clone 1-pour-1 de T3 Code écrit en **Rust + Swift 6 natif (macOS, iOS, iPadOS)** : un seul daemon léger (`fondationd`), tous les agents de code (Claude Code, Codex, ACP + Registry, Replay), les **16 toolkits MCP (101 outils)**, WebSocket temps réel + **QUIC 0-RTT**, sidebar transparente macOS Liquid Glass et budgets de performance stricts.

## Architecture complète

- **`crates/` (11 crates Rust) :**
  - `fondation-protocol` — Contrats domaine complets, 18 scopes auth, `RunState` exhaustif, **28 `TurnItemKind`** (incl. `html_visual`), protocole filaire `rmp-serde` + `zstd` & JSON.
  - `fondation-auth` — Identité Ed25519 persistante, DPoP, tickets WS éphémères, appairage QR, store d'assets content-addressed BLAKE3, digest push hooks, écritures atomiques.
  - `fondation-orchestrator` — Machine à états 100 % pure (`decide`) : steer, early-stop, file d'attente (`QueueTurn`), fork, compaction, sous-agents (`DelegateSubagent`), plans approuvables, secrets, usage limits, rollback, handoff inter-providers.
  - `fondation-store` — SQLite WAL transactionnel (`EventSink`, `command_receipts`, `outbox_effects`, pagination bornée + gaps, réglages, MCP, schedules, workflows, peers, commentaires de revue, fichiers vus, hooks approuvés) + recherche plein texte `tantivy`.
  - `fondation-git` — Lectures `gix`, checkpoints cachés RAII (`refs/fondation/checkpoints/*`) + rollback, worktrees lockés, push-hooks BLAKE3, explorateur de fichiers sécurisé + `git grep`, intégration GitHub PRs & Issues (`gh`).
  - `fondation-pty` — `portable-pty` + parser VT serveur (`vte`) avec scrollback, snapshot et `DirtyRow` temps réel.
  - `fondation-providers` — `ClaudeCliAdapter` (`stream-json` + `--resume` + thinking/tools), `CodexAppServerAdapter`, `AcpStdioAdapter` complet + registre ACP (OpenCode, Gemini, Kiro), `ReplayAdapter` interactif (`/approve`, `/question`, `/plan`, `/html`, `/todo`).
  - `fondation-mcp` — **16 toolkits MCP (101 outils)** conformes à T3 (`orchestrator`, `thread`, `project`, `worktree`, `pullRequests`, `issues`, `preview`, `previewControls`, `device`, `environment`, `attachment`, `html`, `workflow`, `feedback`, `theme`, `toolSearch`) câblés en direct sur `FondationRuntime`.
  - `fondation-remote` — Serveur HTTP REST + Binary WS (`/ws`) + JSON WS (`/ws-json`) + **QUIC (`quinn`)** + `/mcp` + `CommandOutputHub` RAM + découverte Tailscale passive (`getifaddrs`) + simulateurs iOS (`xcrun simctl`) + scheduler de fond.
  - `fondation-client-core` — Cœur client partagé (cache SQLite + WS binaire + environnements sauvegardés + **UniFFI XCFramework** macOS/iOS/iOS Sim).
  - `fondationd` — Binaire unique daemon + CLI (`up`, `pair`, `doctor`, `service install|uninstall|status`, `thread`, `project`, `diagnostics`, `bench`).

- **`apple/` (Swift 6 / SwiftUI / AppKit / UIKit) :**
  - `Packages/FondationKit` — WebSocket push temps réel `/ws-json` (zéro polling), cache disque premier-frame, **28 renderers `TurnItemRow`** + minimap verticale, **7 surfaces interactives** (`Diff`, `Files`, `Terminal PTY`, `PR & Issues`, `Browser WKWebView`, `Device Simulator`, `Side Chat`), Trousseau Apple (`KeychainVault`), lecture vocale (`AVSpeechSynthesizer`), générateur QR CoreImage.
  - `Apps/FondationMac` — App macOS native avec sidebar transparente `NSVisualEffectView(material: .sidebar)`, feuille workspace inset arrondie, superviseur automatique `fondationd` + Keep-Awake, popover Environnement/Git, pop-outs multi-fenêtres, palette `⌘K` et fenêtre Réglages (`⌘,`) à 6 onglets.
  - `Apps/FondationMobile` — App iOS & iPadOS (`NavigationSplitView` iPad / `TabView` Action-First iPhone), approbations haptiques 1-tap, scanner caméra QR `AVFoundation`, toutes les surfaces dans une feuille rapide.

## Démarrage rapide

```bash
# Tests unitaires & E2E complets (WS binaire/JSON, QUIC, PTY, Git, MCP, Assets)
cargo test --workspace

# Compiler tout (fondationd release + XCFramework + FondationMac + FondationMobile)
bash scripts/build-all.sh

# Vérifier l'environnement & lancer les benchmarks
./target/release/fondationd doctor
./target/release/fondationd bench --threads 10

# Démarrer le daemon local (+ --share pour QR LAN/Tailscale iPhone)
./target/release/fondationd up --share

# Installer en service macOS launchd permanent
./target/release/fondationd service install --share
```
