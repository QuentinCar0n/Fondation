# 01 — Audit complet de T3 Code (`pingdotgg/t3code`)

Audit réalisé sur le dépôt public `pingdotgg/t3code` au commit **`76e30113`** (2026-12-11), croisé avec :
- les mesures système réelles sur Apple M5 Max (48 Go, macOS 27.3, T3 Code Beta 0.1.15),
- l'analyse du code source (`apps/*`, `packages/*`, `native/*`, `docs/internals/*`),
- les 60 derniers commits `main` et les issues GitHub ouverts les plus actifs/commentés.

---

## 1. Cartographie quantitative de la plateforme T3 Code

T3 Code n'est plus un simple wrapper de chat : c'est un **plan de contrôle distribué complet** d'une surface fonctionnelle considérable.

| Dimension | Volume mesuré (`76e30113`) | Détail |
| --- | --- | --- |
| **Applications (`apps/`)** | **7** | `server`, `web`, `desktop` (Electron), `mobile` (RN), `mobile-nitro` (RN+Nitro), `docs`, `marketing` |
| **Packages partagés (`packages/`)** | **34** | `contracts`, `client-runtime`, `shared`, 11 `provider-*`/`effect-*`, 10 `source-control-*`, 2 `issue-tracker-*`, 3 `secret-provider-*`, `ssh`, `tailscale`, `audio-cpp` |
| **Modules natifs (`native/`)** | **6** | `resource-monitor` (Rust), `hyprland-snap-shot` (Rust), `kde-snap-shot` (Rust), `apple-speech` (Swift), `browser-secret` (C), `libghostty-vt` (C/Zig) |
| **Modules natifs iOS (`mobile-nitro/Modules/`)** | **8** | `T3UIKit` (53 fichiers Swift), `T3Markdown` (Obj-C++), `T3Terminal` (Swift), `T3Platform` (Swift), `T3ReviewDiff` (Swift), `T3Highlights` (C++), `T3Voice` (Swift), `T3Clerk` (Swift) |
| **Surface RPC (`WS_METHODS` + `ORCHESTRATION_V2`)** | **274 méthodes** | 251 RPC domaines + 23 RPC/streams d'orchestration V2 |
| **Outils MCP exposés aux agents** | **~86 outils** | Répartis sur 16 toolkits (`orchestrator`, `thread`, `pullRequests`, `preview`, `device`, `issues`, `project`, `worktree`, `html`, `workflow`, etc.) |
| **Persistance SQLite** | **64 tables / 136 migrations** | Coexistence legacy `orchestration_*` / `projection_*` et `orchestration_v2_*` + tables workflows/auth/webhooks |
| **Configuration & Raccourcis** | **237 clés / 72 commandes** | 107 réglages serveur, 93 client, 37 surcharges projet, 72 keybindings, 18 scopes auth |
| **CLI & Documentation** | **36 modules CLI / 61 guides** | Daemon, pair, connect, service, thread, project, workflow, triage, doctor, trace, update |

---

## 2. Audit Performance & Coût d'exécution (Mesures M5 Max)

Mesure effectuée sur T3 Code (Beta) 0.1.15 à vide (0 projet, 0 thread, 0 agent, fenêtre ouverte) :

| Processus T3 Code | Rôle | RSS | Footprint | Threads |
| --- | --- | --- | --- | --- |
| `T3 Code (Beta)` | Main Electron | 197 Mo | 111 Mo | 68 |
| `T3 Code (Beta) --require …` | Serveur Node | 234 Mo | 186 Mo | 22 |
| `Helper (Renderer)` | UI React / Chromium | 187 Mo | 120 Mo | 26 |
| `Helper --type=gpu-process` | GPU Chromium | 72 Mo | 36 Mo | 21 |
| `Helper --type=utility` | Réseau Chromium | 49 Mo | 9 Mo | 12 |
| `t3-resource-monitor` | Sonde native Rust | 3 Mo | 4 Mo | 2 |
| **Total à vide** | **6 process** | **745 Mo** | **~466 Mo** | **151** |

- **Serveur prêt (`waitForReady`) :** `~945 ms` (traces OpenTelemetry `~/.t3/userdata/logs/*.trace.ndjson`).
- **CPU au repos (60 s) :** `1,02 s` CPU, soit `1,7 %` d'un cœur sans aucune activité.
- **Poids de l'application :** `546 Mo` sur disque.

### Où part réellement la RAM et la latence ?
1. **Taxe Electron + Chromium (~270 Mo footprint UI) :** moteur de rendu web complet + GPU + réseau + JS/React + lourdes dépendances front (`Tiptap`, `pdf.js`, `sql.js`, `katex`, `legendapp/list`).
2. **Taxe Node 26 + Effect + SDKs TS (~186 Mo footprint serveur à vide) :** V8, runtime Effect, sérialisation JSON sur WebSocket, et SDKs agents TypeScript qui tirent leurs propres arbres de dépendances.
3. **Preuve par `apps/mobile-nitro` :** sur iOS, l'équipe T3 elle-même a dû réécrire **8 modules natifs Swift / C++ / Obj-C++** (`T3UIKit`, `T3Terminal`, `T3ReviewDiff`, `T3Markdown`, `T3Highlights`, `T3Platform`, `T3Voice`, `T3Clerk`) pour contourner la lenteur de React Native et les pauses de 40–75 ms du scheduler JS au lancement.
4. **Dépôts natifs déjà amorcés en Rust/C/Swift dans T3 :** `resource-monitor` (Rust), `libghostty-vt` (émulation VT), `apple-speech` (Swift). La réécriture complète en **Rust + SwiftUI** pousse cette logique jusqu'au bout sans traîner Electron ni React Native.

---

## 3. Ce qu'il faut impérativement CONSERVER de l'architecture T3

L'ingénierie interne de T3 (`docs/internals/01–16`) contient d'excellentes décisions durcies par 500 000+ utilisateurs :

1. **Frontière d'exécution stricte :** le serveur propriétaire du workspace possède toujours les process d'agents, terminaux, Git, checkpoints et fichiers. Même en local sur Mac, l'app desktop parle au daemon via la même frontière RPC.
2. **Orchestration event-sourced pure (`Orchestrator` → `EventSink` → `EffectWorker`) :**
   - Aucun I/O dans la décision de commande ni dans la transaction SQLite.
   - Commit atomique événements + projections + `command_receipts` (idempotence) + `outbox`.
   - `EffectWorker` asynchrone qui renvoie ses résultats en commandes.
3. **Budgets filaires natifs (`16_performance-regressions.md`) :**
   - Shell incrémental partiel (pas d'archives ni de sous-agents inactifs au boot).
   - Fenêtres bornées + sauts avec **gaps** (`detach`) pour les longs threads.
   - **`CommandOutputHub` hors SQLite** : le streaming terminal/commande ne passe jamais par l'event-store et n'est envoyé qu'aux clients ayant la ligne dépliée.
4. **Modèle Providers par Capacités & Instances :**
   - Routage par `ProviderInstanceId` (plusieurs comptes isolés par driver), jamais par nom de provider.
   - Capacités honnêtes (ne jamais émuler un mode de permission absent, refuser le rollback avant de toucher au disque si le provider ne peut pas rembobiner sa conversation).
   - Conformité ACP stricte pour les agents tiers.
5. **Modèle Sécurité & Auth :**
   - 18 permissions vérifiées par RPC côté serveur, réduction stricte (*narrowing*), DPoP, tickets WS éphémères, URLs d'assets signées liées à `(device, inode)`.
   - Garde-fous sur scripts de layout (`t3.json`) et **push hooks Git** (approbation par digest en dessous de Full access).
6. **Un seul propriétaire de reconnexion client (`client-runtime`) :** évite les boucles de reconnexion concurrentes entre vues, et gère le réveil mobile par *probe + course de socket*.

---

## 4. Failles & Dettes réelles de T3 à ÉLIMINER par conception

Tirées directement des issues ouverts les plus critiques de `pingdotgg/t3code` :

| Catégorie | Issues réels T3 Code | Cause racine dans T3 | Élimination par conception (Rust + SwiftUI) |
| --- | --- | --- | --- |
| **OOM & Fuites RAM** | `#49821` (7,9 Go RSS), `#38239` (7+ Go renderer), `#30735` | Heap V8 non bornée, caches JS, DOM React | Mémoire déterministe Rust sans GC + vues virtualisées natives SwiftUI/AppKit (`NSCollectionView`/`List`) |
| **Gels Event Loop (12–46 s)** | `#52369`, `#49934`, `#26004` | Event loop Node mono-thread bloqué par SQLite/disque/spawn | Pool Tokio dédié : réseau async totalement isolé des pools `spawn_blocking` SQLite / Git / FS |
| **Checkpoints bloquants (30 s)** | `#26227` (`tmp_objdir-bulk-fsync-*`) | Appels `git` monolithiques timeoutés à 30 s sans nettoyage | Capture incrémentale via `gix` + index temporaire isolé avec nettoyage RAII garanti (`Drop`) |
| **Corruption d'état & WAL** | `#4750` (catalog corrompu), `#24486` (SQLite séparé de son WAL) | Réécritures JSON non atomiques toutes les 3 s ; symlinks shadow-home | Toutes écritures de config via `tempfile + fsync + atomic rename` ; zéro shadow-home fragmentant SQLite/WAL ; schéma SQLite V2 propre (sans les 136 migrations legacy) |
| **Steering / Compaction / Subagents** | `#54098`, `#53746`, `#44729`, `#53949`, `#54104`, `#53897` | Transitions d'états dispersées entre adapters et orchestrateur | Machine à états typée en Rust (`enum RunState`) avec transitions exhaustives vérifiées à la compilation + tests de replay déterministes |
| **Remote / Tailscale / LAN** | `#26840` (HTTP refusé en LAN), `#53901` (Tailscale CLI coupe internet), `#38671`, `#52367` | Couplage fort au relais T3 Connect + spawn actif CLI Tailscale | Appairage LAN/Tailscale autonome (clé Ed25519 + chiffrement Noise/TLS auto-signé), détection Tailscale 100 % passive (interface réseau `utun`/socket, jamais de CLI qui active *Connect on Demand*) |
| **Assets & Chemins** | `#54039` (images temp disparues), `#26685` (espaces dans chemins) | Références vers fichiers éphémères hors store | Copie content-addressed (BLAKE3) dans le store d'assets au moment de l'embed + URI encodées |
| **Worktrees** | `#53445` (suppression partielle), `#53415`, `#51355` | Nettoyage non transactionnel, sandboxes sans `.git` commun | Lock par worktree, vérification préalable qu'aucun autre thread ne pointe dessus, montage explicite du `git-common-dir` |
| **Mobile & Accessibilité** | `#45552` (lag Android), `#53996` (scroll iPad), `#53918`, 15+ fixes High Contrast/RTL | Couche React Native + CSS/DOM manuel | SwiftUI / UIKit 100 % natif iOS/iPadOS/macOS : High Contrast, VoiceOver, RTL, trackpad iPad, Dynamic Type et Liquid Glass gratuits |

---

## 5. Cadre légal & Marque

- Le code source de `pingdotgg/t3code` est sous licence **MIT**.
- `TRADEMARK.md` interdit strictement toute réutilisation du nom **T3 Code**, de ses logos, icônes ou habillage de marque.
- Notre réécriture **from scratch en Rust + SwiftUI** (**Fondation Ultra**, CLI `fondation` / daemon `fondationd`) est 100 % propre juridiquement et peut s'inspirer librement des concepts architecturaux et protocolaires ouverts tout en portant sa propre identité visuelle (sidebar transparente Liquid Glass + palette sobre Anthropic).
