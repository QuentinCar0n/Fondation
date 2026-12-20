# Audit en cinq étapes : tout remettre en question

Date : 2026-12-17. Branche : `feat/bots`. Lecture seule : rien n'a été modifié, compilé ni commité.
Méthode : six audits parallèles (fondation-remote, bots et automations, autres crates Rust, app Mac et paquets Swift, app iOS et outils, dépôt et processus), puis vérification ponctuelle des affirmations clés.

Taille de départ : environ 1,3 M lignes suivies. `crates/` 211k, `apple/` 261k, `design/` 669k (295 Mo), `docs*` 103k. Le dépôt a 6 jours.

## Le constat principal

Le volume vient surtout de deux exigences jamais remises en question :

1. **La parité avec un produit amont.** 82 fichiers de `fondation-remote` (53k lignes) disent en tête qu'ils le copient. Les registres de parité (supprimés depuis) comptaient 8 966 lignes de parité libellé par libellé, et un script surveille le dépôt amont. Le backlog est « ce que l'amont a livré », pas l'usage réel.
2. **« Les bots sont un second produit. »** Environ 64k lignes de Rust (crate, glue, tests) et 45k de Swift écrites en trois jours, sans aucune exécution réelle prouvée (les preuves de `docs/bots/proofs` tournent contre un faux démon Python).

Tant que ces deux exigences restent, supprimer du code mort ne changera pas l'ordre de grandeur.

## Étape 1 : rendre les exigences moins bêtes

| # | Exigence à remettre en cause | Preuve | Proposition |
|---|---|---|---|
| 1.1 | Parité comme moteur du backlog | 53k lignes marquées comme copies ; TSV de parité ; script de veille amont | Geler la parité. Remplacer par 10 tâches utilisateur que Fondation doit mieux faire. Pour chaque module : « utilisé ces 30 derniers jours ? » |
| 1.2 | Moteur de bot natif (`engine_native/`) | 9,3k lignes : clients Anthropic/OpenAI maison, boucle d'agent, outils shell/fichiers, politique et coûts propres | Le produit pilote déjà Claude Code et Codex. Supprimer, garder le moteur fournisseur. Grok éventuel via ACP |
| 1.3 | VM macOS par bot | `vm.rs` 1 337 + `FondationVM` 2 471 + tests 1 904 + écrans 1 473 | Supprimer |
| 1.4 | Équipes de bots | `team.rs` 2 273 + glue + e2e + Swift ≈ 4k | Supprimer |
| 1.5 | Canaux iMessage et Telegram | `channels/` 5,2k + tests 4,3k + helper 1,8k ; iMessage exige Full Disk Access | Geler. Au plus Telegram |
| 1.6 | « Proactif » avec son propre planificateur | minuterie 30 s dans `proactive/mod.rs:34`, lecture de l'index privé d'Apple Mail | Briefings et heartbeats deviennent des tâches planifiées vers le bot |
| 1.7 | Bots et automations, deux concepts pour le même besoin | même `CreateThread + SendTurn + poll` dans les deux glues ; deux interrupteurs d'arrêt ; 5 modèles d'automation sur 6 « bientôt » | Une automation = tâche planifiée avec modèle. Un bot = destination. Un seul stop |
| 1.8 | App iPhone aussi grosse que l'app Mac (69k lignes chacune) | terminal, navigateur, bureau distant, revue de PR, git, réglages de modèles vocaux sur le téléphone | Périmètre iPhone : fils, lecture, approbation, réponse/dictée, notifications, appairage, Live Activity. Le reste sur Mac/iPad. Gain ≈ 25 à 30k lignes |
| 1.9 | 29 pages de réglages sur Mac | `SettingsRootView.swift:6-16` ; 24 clés de filtre `activity.*` copiées de GitHub | ≈ 10 pages |
| 1.10 | Deux modes d'UI (simple, avancé) | 124 branches `UIMode` sur Mac, 76 sur iOS | Garder un mode, divulgation progressive pour le reste |
| 1.11 | Rapport PDF des automations | `report.rs`, `diagram.rs`, `FondationReportPDF` jamais compilé par la release | Résumé markdown dans la PR |
| 1.12 | Service de compte avec 4 méthodes de connexion | Go 9,4k lignes ; Apple, passkeys, GitHub, lien magique | Garder relais et APNs. Sign in with Apple suffit pour des clients Apple |
| 1.13 | Docs qui promettent des gates CI inexistants | la feuille de route de parité (supprimée depuis) : « Échec CI au-dessus » ; aucune étape perf dans `ci.yml` | Ajouter un vrai gate (RSS au repos de `fondationd`) ou retirer la colonne |

## Étape 2 : supprimer

Sûr dès maintenant, sans décision produit :

- **25 outils MCP qui simulent un succès.** `crates/fondation-remote/src/mcp_bridge.rs:862` : `_ => Ok(json!({"tool": tool, "status": "ok", ...}))`. Exemples : `pull_request_update`, `ci_rerun`, `comment_on_issue`, `set_issue_state`. Un agent croit avoir agi alors que rien ne se passe. Corriger en premier : erreur `-32601` ou retrait de la liste. Vérifié.
- **`fondation-client-core` et `apple/Packages/FondationClientCoreFFI`.** Aucun import Swift, en-tête FFI vide (`build-xcframework.sh` fait un `touch`), 51 crates via `uniffi`, 3 compilations release croisées par `build-all.sh`, 163 Mo. Vérifié.
- **Transport QUIC.** Lié au loopback seulement (« no authentication yet »), aucun client Swift. Le texte de `SettingsPagesSystem.swift:704` promet un appairage QUIC qui n'existe pas. Supprimer `quic.rs`, `rcgen`, le texte.
- **Routes HTTP sans client** : `/api/workflows*`, `/api/shell/active`, `/api/cloud/request`, `/api/cloud/forget`, `/api/memory/search`, une route guest-share. La table `workflows` n'est jamais alimentée, donc l'outil `fondation_workflow` renvoie toujours `[]`.
- **Types Swift jamais référencés** : 22 sur Mac (≈ 500 lignes, dont 7 dans `ComposerControls.swift`), ≈ 1 200 lignes sur iOS (`MobileChatsScreen` et ses aides, `MobileDictationButton`, `MobileUsageTab`, etc.).
- **Fonctions mortes** : `verify_dpop_proof`, `narrow_scopes`, `require_scope`, `events_since`, `remove_worktree`, `claude_model_supports_fast_mode`, et 9 dans remote (`broadcast_control`, `runs_by_file`, `current_epoch`...).
- **Dépendances inutilisées** : `fondation-mcp` → `fondation-store` (bloque le graphe derrière tantivy et rusqlite), `fondation-protocol`, `uuid` ; `uuid` dans protocol et git ; `serde` dans providers ; `tracing` dans browser ; `async-trait` dans automations.
- **11 fichiers `*.orig`** non suivis (≈ 16k lignes, dont `lib.rs.orig`, `MobileShell.swift.orig`) dans des dossiers que XcodeGen compile.
- **5 modèles d'automation « bientôt »** (`model.rs:11-15`).
- **Scripts jamais référencés** : `scripts/local/e2e-pilot.mjs`, un script de comparaison de performances, `first_event.mjs`, `mac_timeline_ab.sh`.
- **`design/` hors du dépôt** : 606 PNG, 3 MP4, 198 Mo de blobs atteignables depuis HEAD, aucun code n'y lit. Idem `docs/mockups` et `docs-spec/mockup-*`.
- **96 refs importées du dépôt amont** : 376 Mo de blobs, dont des vidéos e2e de 100 Mo. Élaguer puis `git gc`.

Après décision produit (étape 1) : `engine_native` (≈ 15,5k), VM (≈ 7,2k), équipes (≈ 4k), canaux (6 à 13k), proactif (5 à 7k), Labs workflows (≈ 1,5k), import des réglages (≈ 1,9k), rapport PDF (≈ 0,9k), périmètre iPhone (25 à 30k).

## Étape 3 : simplifier

- **Trois API de PR** pour un seul besoin (`/api/projects/.../prs`, `/api/activity/...`, `/api/mobile/...`). Une ressource. Gain ≈ 1 à 1,5k lignes.
- **Trois couches git** : gix (8 appels lecture), 42 `Command::new("git")` dans `fondation-git`, 35 de plus dans remote avec 10 helpers `fn git` privés. Un seul exécuteur dans `fondation-git`.
- **`fondation-providers/src/lib.rs` 5 528 lignes**, trois adaptateurs avec `cancel_turn`/`force_stop` copiés-collés, 7 `Command::new("kill")` alors que `libc` est là, JSON-RPC écrit à la main deux fois. Découper en `claude.rs`, `codex.rs`, `acp.rs` avec un registre de processus et un client JSON-RPC communs.
- **Keep-awake implémenté trois fois.** Un seul garde dans `turn_effects`.
- **Coût des automations estimé à `chars/4`** alors que `usage_ledger` enregistre déjà les tokens réels. Lire le ledger. Corrige aussi les budgets nocturnes faux pour Codex.
- **Deuxième client HTTP non typé sur Mac** : `enum W3HTTP` (19 appels, renvoie `(0, Data())` sur erreur), 49 `URLSession.shared`. Tout passer par `FondationAPI`.
- **Code copié Mac → iOS** : `MobileComposerLogic.swift` (« copiée de... Ne pas modifier ici sans reporter »), `MobileChrome.swift`, 8 paires de pages bot (≈ 1 000 lignes identiques). Logique pure dans FondationKit.
- **Mise en page bot iPad et iPhone en double.** Une seule.
- **Vues géantes** : `FondationMacRootView` ≈ 4 300 lignes et 107 `@State` ; `MobileShellView` 2 339 lignes et 61 `@State` ; `SurfaceViews.swift` 5 329.
- **`FondationRuntime`** : `impl` de 1 480 lignes, 76 statiques globales (`OnceLock`, `Mutex`).
- **Fichiers nommés par vague** (`W3`, `W4`, `Wave19`, `ParityW3`, `B1`, `B2`). Renommer par fonctionnalité.
- **121 drapeaux `FONDATION_*`** de débogage dans le code de production iOS, 38 seulement sous `#if DEBUG`. Un registre unique sous `#if DEBUG`.

## Étape 4 : réduire le temps de cycle

- **Lot non poussé** : `feat/bots` a 307 commits d'avance sur `origin/feat/bots`, plus 245 fichiers modifiés. Le travail n'existe que sur ce disque. Des commits de 1 272 fichiers. Pousser maintenant, puis des branches d'environ un jour.
- **`target/` à 219 Go** (plafond prévu : 40 Go). Pas de `[profile.dev]`. Ajouter `debug = "line-tables-only"` et `[profile.dev.package."*"] debug = false`. Supprimer `target/split-check` (7,6 Go).
- **`fondation-remote` est une seule unité de compilation de ≈ 94k lignes**, dont 27k de tests en ligne, et 23 binaires de test qui relient chacun toute la crate. Passer 82 `pub mod` en `pub(crate)` (le compilateur signalera le code mort), fusionner les tests en un binaire, puis découper par groupe (cloud, git/PR, médias, usage).
- **Dépendances lourdes** : uniffi (51 crates, inutile), gix (153 crates pour 8 appels), tantivy (107 crates alors que SQLite FTS5 est disponible). Mesurer avant de remplacer gix.
- **CI** : pas de filtre `paths:`, donc une PR de docs lance deux jobs macOS ; pas de cache DerivedData/SPM ; `cargo test --workspace` sur macOS seulement ; `brew install xcodegen` à chaque run.
- **Vues Swift géantes** qui ralentissent le type-check. Ajouter `-warn-long-function-bodies=200`.
- **Un seul `#Preview`** sur Mac et FondationKit : chaque changement d'UI exige un lancement complet.

## Étape 5 : automatiser (en dernier)

- **Lint qui ne peut pas échouer** : fmt et clippy en `continue-on-error` tant que `CI_STRICT_LINT` n'est pas vrai ; 78 fichiers échouent à `cargo fmt --check`. Un `cargo fmt --all`, puis rendre bloquant.
- **Hooks pre-commit** (lefthook) : `cargo fmt`, gofmt, shellcheck, refus des fichiers > 2 Mo et des `*.orig`.
- **`.gitignore`** : `*.orig`, `*.rej`, `.superpowers/`, `design/`. Sorties vidéo e2e hors du dépôt.
- **Contrôles CI** : `cargo machete`, `cargo deny`, `rust-toolchain.toml` épinglé, test « chaque outil MCP listé a un gestionnaire », script « chaque route a un client ».
- **Tests** : aucune cible de test pour l'app Mac ni pour la logique iOS ; `fondation-mcp` 1 test pour 101 outils ; `fondation-protocol` 11 tests pour le codec dont dépendent tous les clients. Déplacer la logique dans FondationKit la rend testable gratuitement. Un scénario e2e simulateur (appairer, ouvrir un fil, approuver) en CI.
- **Release jamais exécutée** : 0 tag, donc `release.yml` n'a jamais tourné. Couper `v0.1.0-beta.1`. CHANGELOG généré (git-cliff). Retirer Homebrew tant qu'il n'y a pas d'utilisateurs.

## Ordre d'exécution proposé

1. Pousser `feat/bots` (risque de perte).
2. Corriger le fallback MCP qui simule un succès (bug de correction, pas de ménage).
3. Suppressions sûres de l'étape 2 : client-core/FFI, QUIC, routes et types morts, deps inutilisées, `*.orig`, scripts morts. Environ 5 à 8k lignes et ≈ 50 crates de moins.
4. Décisions produit de l'étape 1 (parité, bots, périmètre iPhone, mode UI, réglages). C'est le seul levier qui change l'ordre de grandeur : 60 à 100k lignes.
5. Simplifications de l'étape 3 sur ce qui reste.
6. Cycle : profil dev, `pub(crate)`, CI avec filtres et caches, `design/` et refs importées hors de git.
7. Automatisation : lint bloquant, hooks, contrôles CI, tests.

## Décisions qui reviennent au mainteneur

- Geler la parité ?
- Bots : garder seulement fil maison + moteur fournisseur + MCP ordinateur + journal + boîte de réception ? Supprimer moteur natif, VM, équipes, iMessage ?
- Fusionner bots et automations ?
- Réduire l'iPhone au cœur approbation/lecture/réponse ?
- Un seul mode d'UI ?
- Réécrire l'historique git pour retirer `design/` (le README dit le dépôt public) ?
