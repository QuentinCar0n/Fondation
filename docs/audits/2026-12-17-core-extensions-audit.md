# Audit : cœur, frontière et extensions

Date : 2026-12-17. Branche : `feat/bots`. Lecture seule, aucun code modifié.

Ce document sert de base à une décision. Il ne fixe rien. Les choix ouverts sont listés en section 10.

## 1. Résumé

- Le code fait environ 210 000 lignes de Rust et 238 000 lignes de Swift. Le produit dont tu parles (piloter des agents de code depuis le Mac et le téléphone) en occupe moins d'un tiers.
- Le cœur existe déjà en bonne partie, et il est de bonne qualité dans les petites crates : `fondation-protocol`, `fondation-orchestrator` (fonction pure `decide`), `fondation-auth`, `fondation-store`. Zéro `unwrap` hors tests dans ces crates.
- Ce qui empêche la séparation cœur / extensions tient en quatre points :
  1. `fondation-remote` (94 000 lignes) est une crate fourre-tout. Elle contient le runtime central (`FondationRuntime`, `crates/fondation-remote/src/lib.rs:293`) et dépend de toutes les autres, bots et automations compris. `fondationd` ne peut donc pas être construit sans tout embarquer.
  2. Côté Apple, `FondationStoreViewModel` (`apple/Packages/FondationKit/Sources/FondationKit/FondationAPI.swift:15`) contient tout l'état de l'app (threads, git, PR, bots, bureau à distance, santé), étendu par environ 70 fichiers.
  3. Les points d'entrée de l'interface sont des enums fermés (`RightSurface`, `SettingsPage`, `SettingsDestination`, `MainPage`). Chaque fonctionnalité est câblée à la main dans plusieurs `switch`.
  4. Pas de versionnage du protocole ni du schéma SQLite. Une extension qui ajoute un variant ou une table casse les anciens clients ou la base.
- Il n'existe aucun système d'extension aujourd'hui. `extension_status.rs` concerne les extensions de l'agent Pi, pas les nôtres. Mais les coutures naturelles existent (section 6.2), et plusieurs fonctionnalités sont déjà presque isolées : bureau à distance, automations, browser.

## 2. Chiffres

| Zone | Lignes | Remarque |
|---|---|---|
| `fondation-remote` | 94 344 | 142 fichiers, `lib.rs` 4 566 lignes, ~80 `.merge()` de routeurs |
| `fondation-bots` | 52 125 | frontière propre par traits, mais 29 points d'accroche dans `remote/lib.rs` |
| `fondation-providers` | 16 441 | trait `ProviderAdapter` + Claude, Codex, ACP |
| `fondation-store` | 8 250 | SQLite + tantivy, dont 3 700 lignes de suivi d'usage |
| `fondation-git` | 6 291 | dont `forge.rs` (GitHub) 2 397 |
| `fondation-orchestrator` | 5 646 | moitié tests |
| `fondation-automations` | 5 558 | dépend seulement de `fondation-store` |
| `fondation-browser` | 2 964 | Chromium headless, déjà isolé |
| `fondation-protocol` | 2 808 | un seul fichier |
| Autres crates | ~6 400 | pty, auth, mcp, update, fondationd |
| `vendor/jumpspace-policy` | 6 582 | copie figée du repo Jumpspace |
| App Mac | ~68 000 | `FondationMacApp.swift` 4 655 lignes, vue racine avec 113 `@State` |
| App Mobile | ~69 000 | `MobileShell.swift` 2 757 |
| FondationKit | ~66 000 | `SurfaceViews.swift` 5 329 lignes (7 panneaux dans un fichier) |
| FondationComputerHelper | ~24 000 | capture d'écran, encodeur, VM |

## 3. Le cœur : définition

Proposition de définition. Le cœur est ce sans quoi Fondation n'est plus Fondation :

> Un démon local qui lance des agents de code dans des projets, enregistre chaque événement de façon durable, demande l'approbation de l'humain, et expose tout cela à des clients natifs authentifiés.

Tout ce qui ne sert pas directement cette phrase sort du cœur.

### 3.1 Ce qui appartient au cœur

| Brique | Où aujourd'hui | État |
|---|---|---|
| Protocole filaire et types de domaine | `fondation-protocol` | Bon, mais contient 14 types d'extensions (PR, Issue, Device, Preview, Workflow, PeerLink) |
| Orchestrateur pur `decide(state, cmd, now)` | `fondation-orchestrator` | Très bon. Contient des gardes spécifiques aux bots (`lib.rs:96-104, 296, 426-470`) à sortir |
| Journal d'événements, projections, kv | `fondation-store` | Bon socle. Usage, bots et automations à sortir |
| Identité, appairage, scopes, tickets | `fondation-auth` | Bon |
| Trait d'adaptateur d'agent et registre | `fondation-providers` | Bon. Le registre choisit l'adaptateur par `match` sur une chaîne (`lib.rs:~5100`) |
| Serveur HTTP/WS, garde locale, protection contre les panics | `fondation-remote` (cluster serveur, ~8 000 lignes) | À extraire dans une crate runtime |
| Cycle de vie des threads, tours, file d'attente, approbations | `fondation-remote` (cluster threads, ~17 000 lignes) | À extraire, à alléger |
| Git local minimal (statut, diff, worktree, checkpoint) | `fondation-git/src/lib.rs` | Bon |
| Hôte MCP (outils exposés aux agents) | `fondation-mcp` | Bon, mais catalogue statique de 76 outils |
| Politique gérée (admin) | `managed_policy.rs` | Bon, servira aussi à autoriser ou bloquer des extensions |
| Mise à jour signée | `fondation-update`, `self_update.rs` | Bon |
| Client Apple : connexion, timeline, composer, approbations, liste des threads | Mac + Mobile + Kit | Bon fonctionnellement, mais noyé dans le store global |

### 3.2 Invariants du cœur (ce qui ne doit pas changer)

Proposition de règles écrites, testées et vérifiées en CI :

1. **Le cœur ne connaît aucune extension par son nom.** Aucune crate du cœur ne dépend d'une crate d'extension. Vérifiable par `cargo tree` en CI.
2. **Le journal d'événements est la seule source de vérité.** Les projections se reconstruisent depuis le journal. Aucune extension n'écrit dans les tables du cœur.
3. **Le protocole est additif.** Tout enum filaire a un variant `Unknown` (`#[serde(other)]`). Un champ ne change jamais de sens. Version négociée au `Hello`.
4. **Une approbation humaine ne se contourne pas.** Les extensions demandent des approbations par le même chemin que les agents.
5. **Budgets mesurés en CI** : démarrage du démon, mémoire au repos, CPU au repos proche de 0 %, latence de frappe à l'affichage. Un dépassement bloque la fusion.
6. **Aucun travail bloquant dans une tâche async, aucun canal non borné, aucune tâche sans jeton d'annulation.**
7. **Le cœur doit rester petit.** Cible indicative : moins de 30 000 lignes de Rust hors tests et moins de 25 000 lignes de Swift par app.

### 3.3 Qualité actuelle du cœur : ce qu'il faut corriger

Classés par impact sur la vitesse, la mémoire et la robustesse.

| # | Problème | Preuve | Effet |
|---|---|---|---|
| C1 | L'état complet de l'orchestrateur est cloné à chaque appel. Une invalidation relit toute l'historique | `fondation-store/src/lib.rs:562-668`, 191 appels hors tests, invalidations `:826, :918, :1021...` | Coût qui croît avec l'historique total. Contredit la règle "pas de scan complet au démarrage" |
| C2 | Une seule connexion SQLite derrière un `Mutex`, appelée depuis des fonctions async | `store lib.rs:196`, `remote/src/wire_frames.rs:22,28` | Bloque les threads du runtime tokio |
| C3 | Événements des agents sur canal non borné, ligne jusqu'à 64 Mo | `providers lib.rs:234`, `line_reader.rs:12` | Pas de contre-pression, pic mémoire possible |
| C4 | Bus d'événements `broadcast` à pertes (1024) et PTY (512) | `remote lib.rs:350`, `pty lib.rs:443` | Un client lent perd des événements sans le savoir |
| C5 | Pas de versionnage du schéma SQLite | `store lib.rs:56-188`, ajouts de colonnes ad hoc | Pas de migration ordonnée, pas de détection de retour arrière, lignes illisibles ignorées en silence (`:608-615`) |
| C6 | Version du protocole ignorée, pas de variant inconnu | `protocol lib.rs:4`, `remote wire_frames.rs:13` | Toute nouvelle variante casse un ancien client. Bloquant pour les extensions |
| C7 | Le `Hello` donne toujours `AuthScope::ALL` | `remote wire_frames.rs:13` | À vérifier en revue sécurité |
| C8 | Thread de flush tantivy qui se réveille chaque seconde | `store lib.rs:497-510` | CPU au repos non nul |
| C9 | Travail lourd de démarrage sur le runtime async (index, backfill, migrations) | `fondationd/src/main.rs:498-546, 650-678` | Démarrage lent |
| C10 | `expect` sur l'adresse d'écoute, panique avec IPv6 (`::1`) | `fondationd/src/main.rs:658, 711` | Crash au démarrage |
| C11 | Tickets jamais purgés, blobs lus en entier en mémoire | `auth lib.rs:158-175, :269` | Fuite lente |
| C12 | Côté Apple, chaque trame WebSocket décodée deux fois sur le thread principal | `FondationAPI.swift:~659` | Saccades pendant les tours longs |
| C13 | Types du protocole recopiés à la main en Swift, 94 `[String: Any]` | `Models.swift`, `FondationAPI*` | Désynchronisation silencieuse |
| C14 | 93 tâches lancées dans `remote`, 10 jetons d'annulation. Boucles de polling sans fin | `auto_settle.rs:389`, `widgets/mod.rs:338`, `settings_extras.rs:154` (échantillonne `ps` pour toujours) | CPU et batterie au repos |
| C15 | ~110 boucles de polling et timers côté Swift, 19 vues redessinées chaque seconde | voir rapports Mac et Mobile | Batterie sur iPhone |

## 4. Inventaire des fonctionnalités

Trois catégories :

- **Cœur** : section 3.
- **Frontière** : nécessaire au produit, livré avec lui, mais construit sur l'API d'extension comme une extension "intégrée". Ne peut pas être désinstallé, peut être désactivé quand c'est sensé.
- **Extension** : dans la bibliothèque, installée à la demande.

Ce découpage a un avantage : si les fonctionnalités de frontière passent par la même API que les extensions, l'API est éprouvée dès le premier jour.

### 4.1 Frontière (nécessaire, proche du cœur)

| Fonctionnalité | Rust | Apple | Pourquoi pas dans le cœur |
|---|---|---|---|
| Adaptateurs Claude Code, Codex, ACP | `fondation-providers` | réglages Providers | Le cœur ne connaît que le trait. Chaque agent est un adaptateur |
| Terminal | `fondation-pty` | `LiveTerminalView` | Utile mais pas indispensable à un tour d'agent |
| Diff et revue des changements | `fondation-git` | `DiffInspectorView` | Vue sur des données du cœur |
| Arbre de fichiers + aperçu texte et code | `remote` | `FilesExplorerView` | Le lecteur riche devient un système de previewers (section 7) |
| Actions git (commit, push, branches, conflits) | `git_actions`, `merge_conflicts` | `GitActions`, `MergeConflicts` | Pratique, pas essentiel |
| Relais Connect (téléphone vers Mac à distance), push | `cloud_*`, `mobile_push`, `device_approval` | `Account*`, `RelayMux` | Le cœur parle en local. Le relais est un transport |
| Aperçu du navigateur (localhost) | `fondation-browser`, `preview_*` | `BrowserPreviewView` | Très utilisé, déjà isolé |
| Usage et limites (alerte + détail : graphiques, coûts) | `usage_limit*`, `usage_summary`, `usage_prices`, ledger du store (3 700) | anneau dans la barre latérale, `UsagePage`, `MobileUsage` | Décision du 2026-12-17 : frontière. Le ledger doit quitter la transaction du cœur (passer par `on_effect`) |
| Secrets (un seul coffre) | 5 implémentations aujourd'hui | `SettingsW3Secrets` | Le coffre unique rejoindra le cœur. Les sources (1Password, Keychain) restent à la frontière |
| Sous-agents et chat latéral | `native_child_work`, `child_approvals` | `SubagentsPanel`, `SideChatView` | Dépend du fournisseur |
| Tâches planifiées (simple) | `schedule_options` | `SettingsScheduledEditor` | Sera remplacé par le moteur d'automatisation (section 8) |
| Voix : dictée instantanée, moteurs de dictée, lecture à voix haute | `voice*`, `speech_models` | `MacDictation`, `FondationSpeech`, `SettingsVoice*` | Décision du 2026-12-17 : frontière |
| SnapShots (capture de fenêtre vers le brouillon) | | `SettingsSnapShots` | Décision du 2026-12-17 : frontière. Corriger les timers 1,5 s et 2 s sur le thread principal (`SettingsSnapShots.swift:342, 601`) |
| GitHub (PR, issues, guides de revue, GitHub App, auto-settle) | `forge.rs`, `activity.rs`, `pr_*`, `review_guide`, `github_app`, `auto_settle` (~10 000) | `PullRequest*`, `ActivityPages`, `MobilePR*` | Décision du 2026-12-17 : frontière. Le polling des PR (`auto_settle.rs:389`) doit recevoir un jeton d'annulation |
| Bots | `fondation-bots` 52 000, `bots_glue` etc. 5 700 | ~6 600 Mac + ~6 600 Mobile (écrans en double) + ~4 500 Kit | Décision du 2026-12-17 : frontière. Reste hors des crates du cœur : 4 crochets à créer (intercepter un message, décorer la session d'un tour, refuser une clé kv, préfixe de carte) et sortie des gardes bots de l'orchestrateur. Fusionner les écrans Mac et Mobile |
| Simulateurs et appareils | `devices`, `sim_stream`, `agent_devices` | `DeviceSurfaceView`, `DeviceLive`, `DeviceWall` | Décision du 2026-12-17 : frontière. Partage la crate de streaming avec Jumpspace |
| Thèmes | | `Theme`, `AccentPalette` | Les packs de thèmes peuvent devenir des extensions |
| Mise à jour, diagnostic, crash | `observability`, `host_pressure` | `CrashDiagnostics` | Exploitation |

### 4.2 Extensions (bibliothèque)

| Extension | Rust aujourd'hui | Apple aujourd'hui | Difficulté d'extraction |
|---|---|---|---|
| **Jumpspace** (bureau à distance téléphone/tablette vers Mac) | `remote/src/desktop/` 3 509 lignes, `vendor/jumpspace-policy` | `RemoteDesktopView`, `DesktopStream`, `DesktopInput` (~2 700), `MobileRemoteDesktop`, ComputerHelper `Desktop/` | **Faible.** 3 points de câblage dans `lib.rs` (`:22, :1844, :2117`). Il faut sortir les types de paquets de `sim_stream.rs` dans une crate de streaming partagée |
| **Automations** (correcteur d'issues nocturne) | `fondation-automations`, `automations_glue` | `AutomationPage`, `MobileAutomations` | **Très faible.** 2 appels hors du glue |
| **Moniteur d'activité** | Bases : `host_pressure`, `resource_telemetry`, `settings_extras` (3 parseurs `ps` différents). Ne regarde que le démon et ses enfants | `SettingsTelemetry`, `MobileHostPressure`, `MachineLoadProbe` | Nouvelle extension. Garder `host_pressure` dans le cœur pour les alertes mémoire |
| **Santé** (Apple Health) | `health/` | `Health/` 3 200 | Faible |
| **Widgets personnalisés** | `widgets/` | `MobileCustomWidgets` | Faible |
| **Mémoire des conversations** (sauvegarde git) | `memory_backup/` 4 258 | `ConversationMemory` | Faible |
| **Connecteurs d'appareil** (calendrier, contacts, localisation) | `device_connectors` 3 583 | `DeviceConnectors` | Moyenne (le coffre doit d'abord rejoindre le cœur) |
| **Partage invité** | `guest_share` | `GuestShareViews` | Faible |
| **Workflows (Labs)** | `workflows_labs` | page Workflows | Remplacé par le moteur d'automatisation |
| **Import des réglages** | `settings_import` 2 123 | `SettingsImportSection` | Très faible. Migration ponctuelle |
| **Previewers riches** | | `DocumentPreviews`, `DocumentParsers`, `PDFPreview` | Section 7 |

Note : le nom `activity.rs` (1 986 lignes) prête à confusion. Ce n'est pas un moniteur d'activité. Il sert les écrans PR, issues et usage.

### 4.3 À retirer de la build de production

- Sondes de test compilées dans l'app iOS : `MobileThreadA11yDump`, `MobileScreensA11yDump`, `MobileFrameProbe`, `MobileSettingsTestHooks`, `ChatPerfProbe`.
- Données de test ajoutées aux vraies données : `SubagentsPanelView.testSubagents` (`FondationMacApp.swift:3184`).
- `apple/Packages/FondationClientCoreFFI` : aucun code Swift ne l'importe (le commit `37d307c` a retiré le côté Rust, le paquet Swift reste).
- Variables d'environnement de test dans le code de production (`FONDATION_SURFACE` dans `PanelSurfaceAvailability`).

## 5. Ce qui bloque la séparation, et l'ordre pour le débloquer

1. **Extraire le runtime.** Créer `fondation-runtime` : `FondationRuntime`, serveur HTTP/WS, cycle des threads. Sans dépendance vers bots, automations, browser, desktop. `fondation-remote` disparaît ou devient une liste d'extensions.
2. **Trait `Extension` côté démon** (section 6.4) et un registre. Les ~80 `.merge()` et les serveurs MCP codés en dur (`lib.rs:1268-1312`) passent par ce registre.
3. **Découper le store Swift.** Un `CoreStore` (connexion, threads, timeline, approbations) et un store par extension, qui s'abonne aux événements dont il a besoin.
4. **Remplacer les enums fermés par des registres** : `RightSurface`, `SettingsPage`, `SettingsDestination`, `MainPage`.
5. **Versionner le protocole et le schéma** (C5, C6) avant d'ouvrir l'API.
6. **Partager l'UI Mac et Mobile** pour les extensions : un seul jeu de vues adaptatives par extension, au lieu des paires `BotPage` / `MobileBotPage`.

## 6. Architecture du système d'extensions

### 6.1 Principe

Une extension est un paquet signé qui contient :

- un **manifeste** (identité, version, description, captures, permissions, contributions) ;
- zéro ou plusieurs **parties démon** (un processus séparé) ;
- zéro ou plusieurs **contributions d'interface** (panneau, page de réglages, page principale, carte de timeline, previewer, action de composer) ;
- zéro ou plusieurs **outils MCP** donnés aux agents.

Le cœur charge le manifeste, vérifie la signature et les permissions, démarre la partie démon à la demande, et affiche les contributions.

### 6.2 Contrainte de plateforme à garder en tête

iOS n'autorise pas le chargement de code natif téléchargé. Cela conduit à trois niveaux d'extension :

| Niveau | Qui | Partie démon | Interface sur Mac | Interface sur iPhone |
|---|---|---|---|---|
| **A. Intégrée** | Nous (Jumpspace, frontière : Bots, GitHub...) | Crate Rust compilée dans le démon ou binaire séparé livré avec | Vues SwiftUI compilées, activées par le registre | Vues SwiftUI compilées, activées si l'extension est installée sur le Mac |
| **B. Déclarative** | Nous ou des tiers | Processus séparé, protocole JSON-RPC ou MCP | Interface décrite en données (formulaires, listes, graphiques, flux vidéo) rendue par un moteur natif du cœur | Même rendu natif |
| **C. Web** | Tiers | Processus séparé | `WKWebView` isolée avec un pont limité | Même |

Décision du 2026-12-17 : viser le niveau B dès l'hôte d'extensions (phase 2). Le niveau A reste pour la frontière et pour les extensions qui demandent du natif (décodage vidéo de Jumpspace). Le niveau B rend la bibliothèque ouverte, y compris sur iPhone, sans violer les règles de l'App Store : le téléphone ne télécharge aucun code, il affiche des données.

Conséquence : le moteur de rendu déclaratif fait partie du cœur client. Composants minimum : texte, liste, formulaire, bouton d'action, graphique temporel, jauge, tableau, image, flux vidéo (réutilise `DesktopStream`), carte d'approbation.

Point clé : **l'iPhone n'installe pas d'extensions.** Il découvre celles du Mac via les capacités annoncées (`EnvironmentDescriptor.capabilities`) et affiche leurs contributions. Le moniteur d'activité sur le téléphone est donc une contribution d'interface d'une extension qui tourne sur le Mac.

### 6.3 Manifeste (proposition)

```toml
id = "dev.fondation.jumpspace"
name = "Jumpspace"
version = "1.0.0"
summary = "Contrôle ton Mac depuis ton iPhone ou ton iPad."
description_file = "README.md"
publisher = "Fondation"
icon = "icon.png"
screenshots = ["shot1.png", "shot2.png"]
categories = ["remote", "devices"]
min_core = "2.0"
tier = "builtin"               # builtin | declarative | web

[permissions]
screen_capture = true          # demandé à l'installation, révocable
input_injection = true
network = ["lan", "relay"]
filesystem = []                # chemins, lecture ou écriture
processes = false
agent_tools = false

[resources]
max_memory_mb = 300
max_cpu_percent = 150
idle_shutdown_s = 120

[daemon]
command = "bin/jumpspace-host"
activation = ["on_ui_open:remote-desktop", "on_capability:desktop"]

[[contributes.surface]]          # panneau de droite
id = "remote-desktop"
title = "Écran du Mac"
platforms = ["ios", "ipados", "macos"]

[[contributes.settings]]
id = "jumpspace"
title = "Jumpspace"
```

### 6.4 Points d'extension côté démon

Un seul trait, dérivé des coutures déjà présentes dans le code :

```rust
pub trait Extension: Send + Sync {
    fn manifest(&self) -> &Manifest;
    /// Routes HTTP/WS sous /ext/{id}/... seulement.
    fn router(&self) -> Option<axum::Router>;
    /// Serveurs MCP ajoutés à un tour d'agent. Remplace lib.rs:1268-1312.
    fn session_mcp(&self, ctx: &TurnCtx) -> Option<SessionMcp>;
    /// Tâches de fond, toujours avec un jeton d'annulation.
    fn start(&self, host: HostHandle, cancel: CancellationToken);
    /// Événements du domaine, lecture seule, flux borné.
    fn on_event(&self, ev: &DomainEvent) {}
    /// Effets après commit (OutboxEffect), jamais dans la transaction du cœur.
    fn on_effect(&self, eff: &OutboxEffect) {}
    /// Crochets de politique, ordonnés, peuvent seulement refuser.
    fn guard(&self, cmd: &OrchestrationCommand) -> GuardDecision { GuardDecision::Allow }
}
```

`HostHandle` est la seule porte vers le cœur. Il donne : un kv réservé à l'extension (`ext/{id}/...`, déjà possible avec `put_kv`), l'envoi de commandes soumises aux mêmes approbations, la demande d'un secret au coffre unique, l'émission d'éléments de timeline génériques (`TurnItemKind::DynamicTool` existe déjà).

Une extension de niveau B ou C implémente ce même contrat, mais à travers un processus séparé et un protocole JSON-RPC. Un adaptateur côté cœur traduit.

### 6.5 Points d'extension côté interface

| Point | Remplace | Exemples |
|---|---|---|
| `SurfaceProvider` (panneau de droite) | `enum RightSurface` | Jumpspace, Moniteur, Previewer 3D (et Simulateurs, à la frontière) |
| `SettingsPageProvider` | `enum SettingsPage` | une page par extension, sous "Extensions" |
| `MainPageProvider` | `enum MainPage` | Automations (et Bots, GitHub, à la frontière) |
| `TimelineCardRenderer` | rendus codés en dur | carte de rapport de bot, carte d'automatisation |
| `FilePreviewer` | `switch` dans `SurfaceViews.swift:1557-1620` | section 7 |
| `ComposerAction` | déclencheurs codés en dur | "joindre une capture", "joindre un modèle 3D" |
| `NoticeSource` | sources de bannières codées en dur | alerte mémoire, alerte de bot |

Chaque contribution a un identifiant stable, un titre, une icône, des mots-clés de recherche, les plateformes visées et une condition de disponibilité.

### 6.6 Sécurité

- **Signature.** Paquet signé Ed25519, même chaîne de confiance que les mises à jour (`fondation-update`). Un paquet non signé n'est installable qu'en mode développeur.
- **Permissions déclarées**, demandées à l'installation et révocables dans les réglages. Le démon refuse toute route ou tout appel non couvert.
- **Isolation par processus.** Une extension B ou C tourne dans son propre processus, avec un utilisateur et un dossier de données dédiés. Sur macOS : profil App Sandbox pour les helpers signés, `setrlimit` pour la mémoire, surveillance CPU, arrêt après inactivité.
- **Aucun accès direct à SQLite ni aux secrets.** Tout passe par `HostHandle`.
- **Approbations.** Une action à risque d'une extension (injecter des entrées, supprimer des fichiers, lancer un logiciel) passe par la même carte d'approbation que les agents.
- **Politique gérée.** `managed_policy.rs` reçoit `extensions.allow` / `extensions.deny`.
- **Disjoncteur.** Une extension qui plante 3 fois en 5 minutes est désactivée avec une bannière.

### 6.7 Bibliothèque (magasin)

- Page "Extensions" dans les réglages, deux onglets : Installées, Bibliothèque.
- Fiche : icône, nom, éditeur, description courte et longue, captures, permissions demandées, taille, version, plateformes, changelog.
- Actions : installer, activer, désactiver, mettre à jour, désinstaller (supprime aussi `ext/{id}/` dans le kv et son dossier de données).
- Source de la bibliothèque : un index JSON signé (comme le manifeste de mise à jour). D'abord un index local livré avec l'app, plus tard un index distant.
- Sur iPhone : la même page, en lecture, avec le bouton "Installer sur <Mac>".

### 6.8 Comment les idées citées s'insèrent

| Idée | Niveau | Ce que l'extension utilise |
|---|---|---|
| **Jumpspace** | A | partie démon (relais du flux), helper de capture, `SurfaceProvider` iOS/Mac, permissions écran + entrées |
| **Moniteur d'activité** | A puis B | partie démon qui échantillonne la machine entière (un seul parseur, pas trois), `SurfaceProvider` + widget iPhone, flux borné |
| **Nettoyeur type CleanMyMac** | B | permissions fichiers déclarées, chaque suppression passe par une approbation, rapport en carte de timeline |
| **IA qui pilote un logiciel de CAO, MAO ou PCB** (Fusion, KiCad, SolidWorks) | A ou B | partie démon qui lance le logiciel dans une VM (`FondationVM` existe déjà dans le helper), ou dans un processus limité. Expose des outils MCP à l'agent (`session_mcp`). Flux vidéo de la VM réutilise le pipeline Jumpspace. Limites mémoire et CPU dans le manifeste, arrêt automatique |
| **Bots** (frontière) | A | `MainPageProvider`, 4 crochets `guard` et `session_mcp`, canaux Telegram/iMessage comme sous-modules |
| **Previewers** | A, B ou C | `FilePreviewer` (section 7) |

## 7. Lecteur universel (panneau de droite)

### 7.1 Aujourd'hui

Le panneau Fichiers prévisualise : images courantes, PDF (PDFKit), xlsx/docx/pptx/epub (parseurs maison), zip/tar, sqlite, ipynb, polices, Mermaid, HTML, CSV, Markdown, code (coloration maison, ~15 langages), hex. Le tout dans un `switch` à `SurfaceViews.swift:1557-1620`.

Absents : audio, vidéo, modèles 3D, SVG, QuickLook (utilisé seulement pour les pièces jointes).

### 7.2 Proposition

Un registre de previewers avec priorité, et une chaîne de repli qui garantit qu'aucun fichier ne reste sans aperçu.

```swift
protocol FilePreviewer {
    var id: String { get }
    func score(for file: FileRef) -> Int      // 0 = ne sait pas faire
    func makeView(file: FileRef, mode: PreviewMode) -> AnyView   // .preview | .edit
    var maxBytes: Int64 { get }               // au-delà : aperçu partiel ou repli
}
```

Chaîne de repli, de la plus spécifique à la plus générale :

1. Previewers d'extensions (CAO STEP/IGES, KiCad, formats audio pro...).
2. Previewers intégrés du cœur : texte et code, Markdown, image, PDF.
3. Frameworks Apple, sans dépendance :
   - **QuickLook** (`QLPreviewView` sur Mac, `QLPreviewController` sur iOS) : Office (docx, xlsx, pptx), Keynote, Pages, Numbers, RTF, USDZ, et tout format qu'une app installée sait prévisualiser.
   - **AVKit** : audio et vidéo lisibles par AVFoundation (mp4, mov, m4a, mp3, wav, aiff, flac...).
   - **SceneKit / RealityKit / ModelIO** : usdz, obj, stl, ply, abc, dae.
4. Reporté (décision du 2026-12-17) : pas de VLCKit pour l'instant. Les formats que AVFoundation ne lit pas (mkv, webm, avi, ogg, opus) tombent sur le repli 5. Le registre `FilePreviewer` laisse la place pour une extension multimédia plus tard.
5. Repli final : métadonnées + hex + "Ouvrir avec...".

Règles de mémoire : aperçu en flux pour les gros fichiers, plafond par previewer, décodage hors du thread principal, cache borné en octets et pas en nombre d'entrées (les caches Markdown actuels sont bornés en nombre, `MarkdownView.swift:172-188`).

Édition : seulement pour texte et code dans le cœur. L'édition d'autres formats est une capacité qu'une extension déclare (`mode: .edit`).

Sur iPhone : le fichier est lu par le démon et envoyé en flux. Les previewers sont les mêmes (QuickLook, AVKit et RealityKit existent sur iOS).

## 8. Brainstorm : moteur d'automatisation type n8n

Idée à mûrir, pas à coder maintenant.

### 8.1 Pourquoi

Aujourd'hui il existe trois mécanismes séparés : tâches planifiées (`schedule_options`), Workflows Labs (`workflows_labs`), automations (`fondation-automations`), sans compter la boucle proactive des bots. Un seul moteur les remplacerait.

### 8.2 Concept

Un graphe orienté de **nœuds** reliés par des **arêtes** typées :

- **Déclencheurs** : horaire, webhook, événement du domaine (tour terminé, PR ouverte, approbation en attente), événement d'extension (charge CPU > 90 %, fichier modifié), message entrant (Telegram, iMessage).
- **Actions** : lancer un tour d'agent, appeler un outil MCP, appeler une action d'extension, requête HTTP, écrire un fichier, notifier le téléphone.
- **Logique** : condition, boucle, attente, fusion, approbation humaine (nœud bloquant qui crée une carte d'approbation sur le téléphone).
- **Transformation** : expressions sur les données (JSONPath ou un petit langage), ou un nœud "agent" qui transforme en langage naturel.

### 8.3 Ce qui le rend "extrêmement optimisé"

- **Exécution dans le démon en Rust**, pas de Node.js. Le graphe est compilé une fois en plan d'exécution (tri topologique), pas interprété à chaque pas.
- **Durable par conception** : chaque pas écrit un événement dans le journal. Un redémarrage reprend exactement où il s'était arrêté. Pas de pas rejoué deux fois (clé d'idempotence par pas).
- **Zéro coût au repos** : déclencheurs sur événements, pas de polling. Les horaires passent par un seul minuteur trié.
- **Contre-pression** : files bornées par workflow, limites de concurrence par nœud, budgets (coût en tokens, temps, mémoire) déclarés dans le workflow.
- **Les extensions apportent des nœuds.** Une extension déclare ses déclencheurs et ses actions dans le manifeste (`contributes.nodes`). Le moniteur d'activité apporte "charge élevée", Jumpspace apporte "capture d'écran", le pilote CAO apporte "exporter en STEP".
- **Un agent peut écrire un workflow** : le format est un fichier texte (TOML ou JSON) versionné dans le projet, que l'agent crée et que l'humain approuve.
- **Éditeur visuel** sur Mac (canvas), consultation et lancement depuis l'iPhone.

### 8.4 Questions ouvertes

- Le moteur est-il dans le cœur ou une extension de frontière ? Proposition : frontière, mais il est le seul consommateur des déclencheurs et des nœuds des autres extensions.
- Format des expressions : un petit langage maison, ou CEL, ou JSONata ?
- Faut-il importer des workflows n8n existants ?

## 9. Plan proposé (à valider ensemble)

Chaque phase laisse l'app fonctionnelle.

| Phase | Contenu | Résultat vérifiable |
|---|---|---|
| **0. Garde-fous** | Versionner protocole (`Unknown`, négociation) et schéma (`user_version`, migrations ordonnées). Budgets de perf en CI. Corriger C10 (IPv6) et C14 (boucles sans fin) | CI échoue si un budget est dépassé |
| **1. Cœur Rust** | Extraire `fondation-runtime` de `fondation-remote`. Retirer bots, usage et automations des crates du cœur. Corriger C1 à C4, C8, C9 | `cargo tree -p fondationd` sans aucune crate d'extension |
| **2. Hôte d'extensions démon (A et B)** | Trait `Extension`, registre, kv réservé, permissions, disjoncteur. Protocole JSON-RPC pour les extensions hors processus, limites de ressources | Automations migrée en premier (niveau A), une extension de test en niveau B |
| **3. Registres d'interface et rendu déclaratif** | `SurfaceProvider`, `SettingsPageProvider`, `MainPageProvider`, `FilePreviewer`. Moteur de rendu déclaratif (section 6.2). Découper `FondationStoreViewModel` | Plus aucun `enum RightSurface` |
| **4. Page Extensions et bibliothèque** | Fiches, installation, permissions, index local signé | Jumpspace installable et désinstallable |
| **5. Jumpspace en extension** | Crate de streaming partagée, extraction de `desktop/` | Première extension de la bibliothèque |
| **6. Lecteur universel** | Chaîne de repli QuickLook, AVKit, RealityKit | Tout fichier a un aperçu |
| **7. Migrations suivantes** | Santé, Widgets, Mémoire, Connecteurs. Bots, GitHub, Simulateurs, SnapShots, Voix et Usage passent sur l'API d'extension en tant que frontière | Taille du cœur sous la cible |
| **8. Première vraie extension B** | Moniteur d'activité (machine entière, un seul parseur) | Visible sur iPhone sans code natif dédié |
| **9. Moteur d'automatisation** | Section 8 | Remplace tâches planifiées, Workflows Labs et automations |

## 10. Décisions à prendre

1. **Définition du cœur** (section 3) : d'accord avec la phrase et les invariants ?
2. ~~Bots en extension ?~~ Tranché le 2026-12-17 : non, frontière.
3. ~~GitHub en extension ou à la frontière ?~~ Tranché le 2026-12-17 : GitHub, Simulateurs, SnapShots, Voix et Usage détaillé sont à la frontière.
4. **Relais Connect** : frontière (livré par défaut) ou extension ?
5. ~~Niveaux d'extension ?~~ Tranché le 2026-12-17 : viser B dès la phase 2.
6. **Extensions tierces** : ouvertes à terme, ou réservées à nous ?
7. ~~VLCKit ?~~ Tranché le 2026-12-17 : pas pour l'instant.
8. **Moteur d'automatisation** : frontière ou extension ?
9. **Ordre** : commencer par la phase 0 (garde-fous et corrections de perf) ou directement par la phase 1 ?
