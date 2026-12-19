# Spécification complète — Clone Rust + macOS / iOS de T3 Code

Dossier d'audit et de spécification complet construit par extraction directe sur `pingdotgg/t3code` @ **`76e30113`** (2026-12-11), complété par les mesures M5 Max, l'analyse des issues GitHub ouverts et les maquettes validées.

> **Direction produit & UI retenue :**
> - **Moteur :** Rust (`fondationd` + `fondation-client-core` compilé en XCFramework via UniFFI).
> - **Clients cibles :** 100 % natifs Apple (**macOS** SwiftUI/AppKit, **iOS & iPadOS** SwiftUI/UIKit, **watchOS**).
> - **Design :** ergonomie et multi-surfaces de **T3 Code** + **sidebar gauche transparente native macOS** (Liquid Glass / `NSVisualEffectView`) + feuille opaque arrondie aux teintes sobres Anthropic (`#0D0D0C` sombre / `#FAF9F5` *Warm Paper* clair / `#D97757` terracotta chirurgicale).
> - **Nom retenu :** **Fondation Ultra** (CLI `fondation`, daemon `fondationd`, apps `FondationMac` / `FondationMobile` / `FondationWatch`).

---

## Documents maîtres (lire dans l'ordre)

| # | Document | Contenu |
| --- | --- | --- |
| **01** | [01-audit-t3code.md](./01-audit-t3code.md) | Audit quantitatif complet de T3 Code (`76e30113`), mesures M5 Max (745 Mo RSS / 466 Mo footprint), preuve par `mobile-nitro`, forces à conserver, failles & issues GitHub réels à éliminer par conception, cadre légal |
| **02** | [02-t3-catalog-complet.md](./02-t3-catalog-complet.md) | Catalogue exhaustif de 100 % des capacités T3 : 274 RPC, 86 outils MCP (16 toolkits), 24 `TurnItem`, 11+ providers, 8 forges, 237 clés de réglages, 72 keybindings, 36 modules CLI + étiquettes `MVP / V1 / V2 / Ultra+ / Drop` |
| **03** | [03-architecture-rust-core.md](./03-architecture-rust-core.md) | Architecture Cargo (`11 crates`), machine à états pure `RunState` (blindée contre les bugs `steer / compaction / checkpoint / usage_limit`), schéma SQLite WAL propre (~22 tables), protocole binaire `postcard + zstd` sur WS & QUIC, `gix`, `portable-pty` + VT grid, sécurité 18 scopes & BLAKE3, surface UniFFI |
| **04** | [04-spec-macos-ios.md](./04-spec-macos-ios.md) | Architecture Swift (`FondationKit` + `FondationMac` + `FondationMobile` + `FondationWatch`), sidebar transparente macOS, pop-outs multi-fenêtres, 7 surfaces panneau droit, lancement premier-frame iOS, Live Activities, Widgets, APNs, Apple Watch, pipeline de build & CI |
| **05** | [05-plan-implementation.md](./05-plan-implementation.md) | Schémas système complets (architecture globale, flux d'un tour, graphe Cargo/Swift), contrats de démarrage (trame binaire, DDL SQLite, surface UniFFI), plan d'exécution détaillé semaine par semaine (Jalons 0 → 3) et matrice des risques |

---

## Annexes détaillées & Maquettes

- **Protocoles & Providers :** [server-protocol.md](./server-protocol.md) · [providers.md](./providers.md)
- **Design & Feuille de route :** [features-ui.md](./features-ui.md) · [parity-roadmap.md](./parity-roadmap.md)
- **Maquette retenue (T3 + Sidebar transparente, 1440 px) :** [mockup-t3.html](./mockup-t3.html) · [Sombre PNG](./mockup-t3.png) · [Clair PNG](./mockup-t3-light.png)
- **Maquettes comparatives :** [Codex HTML](./mockup-codex.html) ([PNG](./mockup-codex.png)) · [Claude Code HTML](./mockup-claude.html) ([PNG](./mockup-claude.png))
