# Matrice de Parité T3 Code & Feuille de Route (`Fondation Ultra`)

Ce document relie chaque fonctionnalité existante de `pingdotgg/t3code` à son statut dans la réécriture Rust, afin de piloter le développement sans perdre de périmètre ni sacrifier les budgets de performance.

---

## 1. Budgets de Performance & Portes CI (Non négociables)

Inspiré de `docs/internals/16_performance-regressions.md` mais durci par des seuils absolus vérifiés en CI sur chaque PR :

| Métrique | T3 Code mesuré (M5 Max, 2026-12-11) | Cible `Fondation Ultra` | Porte CI |
| --- | --- | --- | --- |
| **RAM serveur à vide (0 thread)** | 186 Mo footprint (234 Mo RSS) | **< 15 Mo** | Échec CI au-dessus |
| **RAM serveur (10 threads actifs)** | Non mesuré (hors agents) | **< 60 Mo** (hors process agents) | Benchmark `scaling` + `soak` |
| **RAM client desktop à vide** | ~270 Mo footprint (Electron + GPU) | **< 80 Mo** | Benchmark `client` |
| **Démarrage à froid → UI prête** | ~945 ms (serveur seul) + Electron | **< 150 ms** | `profile:startup` |
| **CPU au repos (60 s)** | 1,7 % d'un cœur | **~0 %** (zéro polling actif) | Benchmark `server:idle` |
| **Latence token agent → pixel** | Non bornée | **< 16 ms** (1 frame à 60 Hz, cible 8 ms à 120 Hz) | Benchmark streaming |
| **Scroll 10 000 messages** | DOM virtualisé | **120 fps constants**, 0 drop | Benchmark UI natif |
| **Taille binaire serveur / app** | 546 Mo (bundle Electron) | **< 15 Mo** (`fondationd`), **< 30 Mo** (app macOS) | Contrôle artefact release |
| **Transfert filaire (RX + TX)** | JSON WS + compression | Binaire (`postcard`/`rkyv`) + `zstd` ; **-60 % min vs T3** | `report:wire` (budgets stricts) |

> **Méthodologie A/B :** comme dans T3 Code, toute comparaison de performance se fait en rondes alternées (A/B puis B/A) sur la même machine avec un provider scripté déterministe (`replay` / `evalbot`) et des tests `soak` pour détecter les fuites mémoire.

---

## 2. Matrice de Parité Fonctionnelle

Légende :
- **MVP** : Jalon 1 (validation architecture, ergonomie Codex×Anthropic, benchmarks vs T3).
- **V1** : Remplacement quotidien complet de T3 Code pour un développeur Apple/Linux.
- **V2** : Parité avancée & écosystème complet.
- **Ultra+** : Avantage différenciant par rapport à T3 Code.
- **Optionnel** : Uniquement si besoin avéré (pour éviter le gonflement).

### 2.1 Cœur Serveur, Orchestration & Sécurité

| Fonctionnalité T3 Code | Phase | Notes d'implémentation Rust (`fondationd`) |
| --- | --- | --- |
| Orchestration event-sourced (`Orchestrator` → `EventSink` → `EffectWorker`) | **MVP** | SQLite WAL (`rusqlite`), transaction unique événements + projections + outbox + receipts |
| Fenêtres bornées, pagination avec `gaps`, `CommandOutputHub` hors SQLite | **MVP** | Natif dès la conception du schéma filaire binaire |
| Provider `replay` déterministe (tests & benchmarks CI) | **MVP** | Indispensable pour mesurer RAM, latence et non-régression dès le jour 1 |
| Auth par scopes (18 permissions), DPoP (Ed25519/ES256), tickets WS | **MVP** | Appairage QR + réduction stricte des scopes (`narrowing`) |
| Checkpoints Git cachés (`refs/fondation/checkpoints/...`) + rollback coordonné | **V1** | Lecture `gix`, écriture `git`, refus si provider sans rollback |
| Gestion multi-projets, worktrees par thread, projets multi-dossiers (`fondation.json`) | **V1** | Approbation humaine obligatoire des scripts de layout et push hooks |
| Recherche plein texte locale sur tous les threads | **Ultra+** | Index `tantivy` incrémental local (instantané, hors ligne) |
| Export & replay hors ligne d'un thread complet | **Ultra+** | Archive d'événements partageable et rejouable localement |
| Gestion des secrets (Keychain macOS + 1Password + `request_secret`) | **V1** | Jamais de secret brut dans les projections ni dans le workspace |
| Politique gérée entreprise (`managedPolicy`) | **V2** | Plafond `maxRuntimeMode` et restriction providers/relais |
| Guest links en lecture seule (HMAC hors `SessionStore`) | **V2** | Partage ponctuel d'un thread avec révocation instantanée |
| Tâches planifiées (cron + webhooks) & Workflows multi-étapes | **V2** | Garde-fou humain sur scripts gate, inbox webhook |
| Sonde ressources native + observabilité OpenTelemetry async | **V1** | Réutilisation de l'approche Rust (`resource-monitor`) sans polling lourd |

### 2.2 Providers & Orchestration MCP

| Fonctionnalité T3 Code | Phase | Notes |
| --- | --- | --- |
| **Claude Code** (CLI `stream-json`, skills, historique, usage) | **MVP** | Premier adapter natif Rust, zéro Node |
| **Codex** (`codex app-server` JSON-RPC stdio, profils, usage) | **V1** | Client JSON-RPC Rust direct |
| **ACP générique + ACP Registry** (Antigravity, OpenCode, Kiro, Pi, etc.) | **V1** | Un seul moteur ACP strict en Rust (couvre la majorité des agents futurs) |
| **Multi-instances par driver** (plusieurs comptes isolés) | **V1** | Routage strict par `ProviderInstanceId` |
| Modes de permissions (Supervised / Auto-accept / Auto / Full access) + Plan | **MVP** | Honnêteté stricte : jamais d'émulation silencieuse |
| Serveur MCP embarqué (`orchestrator`, `thread`, `worktree`, `pullRequests`, `preview`, `device`, `html`, `toolSearch`) | **V1** | Injection par thread + accès agents externes via `/mcp` OAuth PKCE |
| Sous-agents & délégation cross-provider (approbations inline parent) | **V1** | Changement de modèle/provider en plein thread avec handoff de contexte |
| Quotas en direct + `usage_limit` (`autoResume` / `snooze`) | **Ultra+** | Lecture directe CLI + jauge temps réel dans le composer |
| Sidecar Node optionnel (Cursor / SDK TS pur) | **V2 / Optionnel** | Lancé uniquement à la demande ; jamais chargé par défaut |
| Mode « Agent natif API directe » (sans CLI externe) | **Optionnel** | Question ouverte (hors promesse « vos abonnements » initiale) |

### 2.3 Clients, UI & Remote

| Fonctionnalité T3 Code | Phase | Notes |
| --- | --- | --- |
| **Desktop macOS SwiftUI** (`fondation-client-core` Rust via UniFFI) | **MVP** | Layout Codex + Palette Anthropic (Clair/Sombre), `< 80 Mo` RAM |
| Timeline Codex (Work Log compact sans hauteur fantôme, Thinking auto-replié, cartes Approbation/Plan) | **MVP** | Virtualisation native 120 fps |
| Composer Codex (Steer vs Queue, prédictions fantômes `Tab`, `/` & `@`, stash) | **MVP** (base) / **V1** (prédictions) | Raccourcis complets + changement de modèle à chaud |
| Inspecteur droit **Diff & Review** avec commentaires inline envoyés à l'agent | **MVP** (diff) / **V1** (commentaires inline & PR) | Filtres All / Last turn / Checkpoint |
| **Terminal intégré** (PTY + parser VT serveur → diffs de grille) | **V1** | Zéro surcharge flux brut ; attachement au prompt |
| **App Mobile iOS SwiftUI** (LAN + appairage QR + approbations) | **MVP** (LAN) / **V1** (complet) | Approbation en 1 geste Lock Screen & **Apple Watch** (**Ultra+**) |
| **Vue Flotte** (tous les agents de toutes les machines) & **Triage** | **Ultra+ / V1** | Un seul écran multi-environnements |
| **Remote Tailscale + SSH** | **V1** | Sans compte cloud obligatoire |
| **Relais E2EE (Noise/MLS) + APNs Push + QUIC (`quinn`)** | **V2** | Alternative souveraine et chiffrée de bout en bout à T3 Connect |
| **Peer Links & Handoff portable** entre machines | **V2** | Transfert d'un thread Mac ↔ VPS avec `linkOrigin` et rétrécissement de droits |
| **Client Web WASM** (local + hébergé sans proxy) | **V2** | Accès de secours depuis n'importe quel navigateur |
| **Forges PR** (GitHub/GitLab d'abord, puis autres) & **Issues** (Linear/Jira) | **V1** (GitHub) / **V2** (autres) | Commit/Push/PR 1 clic, checks CI, guide de review |
| **Preview Web partagé** (tunnel SOCKS5) & **Devices** (Sim/Emu) | **V2** | Surfaces avancées d'inspection/automatisation |
| **Rendu HTML / Graphiques inline** & **Voix** (Apple Speech / Read Aloud) | **V1** (Voix macOS/iOS) / **V2** (HTML) | Intégration native Apple |
| **Desktop Linux / Windows (GPUI ou Tauri) & Android (Kotlin)** | **V2** | Partagent tous `fondation-client-core` (UniFFI / Rust) |

---

## 3. Découpage en Jalons Exécutables

### Jalon 0 — Benchmarks & Fondations (1–2 semaines)
- Terminer les mesures manquantes sur T3 Code (relance à chaud, 10 threads actifs, streaming, gros diff).
- Initialiser le workspace Cargo : `fondationd`, `fondation-protocol`, `fondation-client-core`, `fondation-provider-replay`.
- Mettre en place le harnais CI mesurant RAM à vide, cold start et débit filaire dès le premier commit.

### Jalon 1 — MVP Utilisable au Quotidien (4–6 semaines)
- `fondationd` : orchestration SQLite WAL, auth Ed25519/QR, adapter natif **Claude Code (`stream-json`)**, lecteur diff `gix`.
- Client **macOS SwiftUI** (design Codex × Anthropic, modes Clair & Sombre) : sidebar projets/threads, timeline nœuds riches, composer Steer/Queue, approbation inline, panneau droit Diff.
- Client **iOS SwiftUI minimal** : appairage QR sur LAN, suivi live et approbation de commande.
- Comparaison chiffrée directe face à T3 Code sur le même Mac.

### Jalon 2 — V1 « Daily Driver » (6–10 semaines)
- Adapters **Codex** + **ACP générique/Registry** + multi-instances + sous-agents + serveur MCP embarqué.
- Worktrees par thread, checkpoints Git + rollback coordonné, commentaires inline sur diffs, GitHub PR 1-clic.
- Terminal serveur-VT, recherche `tantivy`, vue Flotte/Triage, dictée Apple Speech, Remote Tailscale & SSH, notifications Watch/Lock Screen.

### Jalon 3 — V2 Écosystème Complet
- Relais E2EE + QUIC + APNs, Peer Links & Handoff, Client Web WASM, Preview Web (tunnel SOCKS5), Devices panel, Workflows/Crons, Linear/Jira/GitLab, Android & desktop multiplateforme.
