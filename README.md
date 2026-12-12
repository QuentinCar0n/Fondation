# Fondation Ultra

Alternative Rust + clients natifs Apple (macOS, iOS, iPadOS, watchOS) à T3 Code : un seul daemon léger (`fondationd`), tous les agents de code (Claude Code, Codex, ACP, Replay), sidebar transparente macOS Liquid Glass et budgets de performance stricts.

## Architecture

- **`crates/` (11 crates Rust) :**
  - `fondation-protocol` — Contrats domaine, 18 scopes auth, `RunState`, 24 `TurnItem`, protocole filaire binaire (`rmp-serde` + `zstd`).
  - `fondation-auth` — Identité Ed25519, DPoP, tickets WS éphémères, appairage QR, store d'assets content-addressed BLAKE3, digest push hooks, écritures atomiques.
  - `fondation-orchestrator` — Machine à états 100 % pure sans I/O (`decide`).
  - `fondation-store` — SQLite WAL (EventSink transactionnel, receipts idempotents, outbox, pagination bornée + gaps) + recherche plein texte `tantivy`.
  - `fondation-git` — Lectures `gix`, checkpoints cachés RAII (`refs/fondation/checkpoints/*`), worktrees lockés, inspection push hooks.
  - `fondation-pty` — `portable-pty` + parser VT serveur (`vte`) envoyant uniquement les `DirtyRow`.
  - `fondation-providers` — `ProviderAdapter` + Claude Code (`stream-json`), ACP générique stdio, Replay déterministe (CI/Bench).
  - `fondation-mcp` — Serveur MCP JSON-RPC 2.0 embarqué (`/mcp`).
  - `fondation-remote` — Serveur HTTP/WS binaire `axum`, `CommandOutputHub` RAM (jamais en SQLite), configuration QUIC `quinn`.
  - `fondation-client-core` — Cœur client partagé (cache SQLite + WS binaire + UniFFI XCFramework).
  - `fondationd` — Binaire unique daemon + CLI (`up`, `pair`, `doctor`, `bench`).
- **`apple/` (Swift 6 / SwiftUI / AppKit / UIKit) :**
  - `Packages/FondationKit` — Modèles, API/cache premier-frame, thème Sombre/Warm Paper, vues partagées.
  - `Apps/FondationMac` — App macOS native avec sidebar transparente `NSVisualEffectView`, feuille opaque T3, pop-outs multi-fenêtres et palette `⌘K`.
  - `Apps/FondationMobile` — App iOS & iPadOS native orientée approbations et suivi flotte.
- **`docs-spec/`** — Audit complet de `pingdotgg/t3code` (`76e30113`), catalogue des 274 RPC / 86 outils MCP, architecture et plan d'implémentation Jalons 0 → 3.

## Démarrage rapide

```bash
# Tests du workspace Rust
cargo test --workspace

# Compiler et lancer les benchmarks (RAM, démarrage, 10 threads, filaire)
cargo run --release -p fondationd -- bench --threads 10

# Vérifier l'environnement local (Claude CLI, RAM, ID)
cargo run --release -p fondationd -- doctor

# Démarrer le daemon local (+ --share pour QR LAN iPhone)
cargo run --release -p fondationd -- up

# Générer & ouvrir les projets Xcode macOS / iOS
cd apple/Apps/FondationMac && xcodegen generate && open FondationMac.xcodeproj
cd apple/Apps/FondationMobile && xcodegen generate && open FondationMobile.xcodeproj
```
