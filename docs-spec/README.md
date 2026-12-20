# Spécification complète de Fondation (moteur Rust, clients macOS et iOS)

Dossier de spécification de Fondation : architecture, clients natifs, protocole, providers et plan d'implémentation, complété par les mesures M5 Max et les maquettes validées.

> **Direction produit & UI retenue :**
> - **Moteur :** Rust (`fondationd` + `fondation-client-core` compilé en XCFramework via UniFFI).
> - **Clients cibles :** 100 % natifs Apple (**macOS** SwiftUI/AppKit, **iOS & iPadOS** SwiftUI/UIKit, **watchOS**).
> - **Design :** ergonomie multi-surfaces (chat, panneau droit Diff / Terminal / Browser / Files) + **sidebar gauche transparente native macOS** (Liquid Glass / `NSVisualEffectView`) + feuille opaque arrondie aux teintes sobres Anthropic (`#0D0D0C` sombre / `#FAF9F5` *Warm Paper* clair / `#D97757` terracotta chirurgicale).
> - **Nom retenu :** **Fondation Ultra** (CLI `fondation`, daemon `fondationd`, apps `FondationMac` / `FondationMobile` / `FondationWatch`).

---

## Documents maîtres (lire dans l'ordre, numérotation historique à partir de 03)

| # | Document | Contenu |
| --- | --- | --- |
| **03** | [03-architecture-rust-core.md](./03-architecture-rust-core.md) | Architecture Cargo (`11 crates`), machine à états pure `RunState` (blindée contre les bugs `steer / compaction / checkpoint / usage_limit`), schéma SQLite WAL propre (~22 tables), protocole binaire `postcard + zstd` sur WS & QUIC, `gix`, `portable-pty` + VT grid, sécurité 18 scopes & BLAKE3, surface UniFFI |
| **04** | [04-spec-macos-ios.md](./04-spec-macos-ios.md) | Architecture Swift (`FondationKit` + `FondationMac` + `FondationMobile` + `FondationWatch`), sidebar transparente macOS, pop-outs multi-fenêtres, 7 surfaces panneau droit, lancement premier-frame iOS, Live Activities, Widgets, APNs, Apple Watch, pipeline de build & CI |
| **05** | [05-plan-implementation.md](./05-plan-implementation.md) | Schémas système complets (architecture globale, flux d'un tour, graphe Cargo/Swift), contrats de démarrage (trame binaire, DDL SQLite, surface UniFFI), plan d'exécution détaillé semaine par semaine (Jalons 0 → 3) et matrice des risques |

---

## Annexes détaillées & Maquettes

- **Protocoles & Providers :** [server-protocol.md](./server-protocol.md) · [providers.md](./providers.md)
- **Design & Feuille de route :** [features-ui.md](./features-ui.md)
- **Maquettes comparatives :** [Codex HTML](./mockup-codex.html) ([PNG](./mockup-codex.png)) · [Claude Code HTML](./mockup-claude.html) ([PNG](./mockup-claude.png))
