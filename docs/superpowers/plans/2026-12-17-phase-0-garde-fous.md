# Phase 0 : garde-fous du cœur

Source : `docs/audits/2026-12-17-core-extensions-audit.md`, sections 3.3 et 9.
Objectif : rendre le protocole et la base évolutifs, et mesurer les budgets, avant d'ouvrir l'API d'extensions (niveaux A et B).
Règle : chaque étape laisse le build vert, ajoute ses tests, et ne change aucun comportement visible.

## Étape 1. Protocole tolérant aux variantes inconnues (C6)

Fait le 2026-12-17 (commité). `#[serde(other)] Unknown` sur `TurnItemKind`, `DomainEvent`, `OutboxEffect`, `FramePayload` ; `OrchestrationCommand::Unsupported` refusé par l'orchestrateur avec `OrchestratorError::UnsupportedCommand` (message `unsupported_command: ...`). Le démon répond `unsupported_frame` à une trame inconnue et saute un effet inconnu. Côté Swift, `TurnItemKindDTO.type` est déjà une chaîne : rien n'échouait ; la timeline affiche maintenant une ligne neutre pour `unknown`. Tests : aller-retour JSON et msgpack nommé par enum, trame entière, élément de timeline.

Constat : `TurnItemKind`, `OrchestrationCommand`, `DomainEvent`, `OutboxEffect` et `FramePayload` (`crates/fondation-protocol/src/lib.rs:1118, 1461, 1771, 1844, 2199`) sont étiquetés en interne (`tag = "type"` ou `"frame"`) mais n'ont pas de variant de repli. Un pair plus ancien échoue sur toute nouvelle variante.

1. Ajouter un variant unitaire `#[serde(other)] Unknown` à `TurnItemKind`, `DomainEvent`, `OutboxEffect`, `FramePayload`.
2. `OrchestrationCommand` : pas de repli silencieux. Une commande inconnue doit être refusée avec une erreur typée `UnsupportedCommand`, jamais ignorée.
3. Chaque `match` du démon traite `Unknown` : journaliser en `debug`, ignorer, ne jamais planter. Le projecteur du store ignore `Unknown`.
4. Côté Swift (`Models.swift`), le décodage d'un élément inconnu produit `.unknown` au lieu d'échouer, et la timeline affiche une ligne neutre.
5. Tests : un aller-retour rmp-serde et JSON par enum avec une étiquette inventée.

## Étape 2. Négociation de version au `Hello` (C6, C7)

Fait en partie le 2026-12-17 (commité). Points 1 à 3 : `MIN_PROTOCOL_VERSION = 1`, `negotiate_protocol`, erreurs `protocol_too_old` / `protocol_too_new`, `WireFrame.protocol_version` de la réponse = version négociée. Les apps Swift n'envoient pas de `Hello` : elles comparent `environment.protocol_version` et affichent déjà leur bandeau.
Reportés :
- point 4 (scope du `Welcome`) : aucun scope n'est vérifié nulle part aujourd'hui (`require_scope` n'a aucun appelant). Le changer seul ne protège rien. À faire avec le fil sécurité, qui doit d'abord rattacher un jeton à chaque connexion `/ws`.
- point 5 (`capabilities` structurées) : changer la forme du champ casse les clients compatibles FStyle. À faire en phase 2, sous forme d'un nouveau champ additif `extensions: [{ id, version }]`, quand une extension existera.

Constat : la version envoyée par le client est ignorée (`crates/fondation-remote/src/wire_frames.rs:13`) et le `Welcome` accorde toujours `AuthScope::ALL`.

1. Ajouter `MIN_PROTOCOL_VERSION` à côté de `PROTOCOL_VERSION`.
2. Le `Hello` est accepté si la version du client est dans `[MIN, PROTOCOL_VERSION]`, sinon erreur `ProtocolTooOld` / `ProtocolTooNew` avec les deux bornes. L'app affiche "Mets à jour l'app" ou "Mets à jour le démon".
3. Le `Welcome` renvoie la version négociée (`min(client, serveur)`).
4. Le scope du `Welcome` vient du jeton de la connexion, plus de `ALL` codé en dur. À relire avec le fil "Audit sécurité et fiabilité Mac iPhone" avant de modifier.
5. `capabilities` passe d'une liste plate à une liste structurée `{ id, version }`, prête à annoncer les extensions installées.

## Étape 3. Versionnage du schéma SQLite (C5)

Fait le 2026-12-17 (commité). `migrations.rs` : version 1 = schéma du 2026-12-17, idempotente sur toute base version 0. Base plus récente refusée avant toute écriture (`StoreError::NewerSchema`). Compteur `undecodable_rows` dans `DiagnosticsReport`. Testé sur une copie de la vraie base (947 éléments, 2 824 événements, intégrité ok).

Constat : `CREATE TABLE IF NOT EXISTS` et ajouts de colonnes ad hoc à chaque ouverture (`crates/fondation-store/src/lib.rs:56-188, :2272`, `thread_archive.rs:37`, `bots.rs:58-71`, `usage_ledger.rs:118`, `automations.rs:77`). Pas de `PRAGMA user_version`.

1. Créer `crates/fondation-store/src/migrations.rs` : liste ordonnée `&[(u32, &str)]`, appliquée dans une transaction, `PRAGMA user_version` mis à jour à chaque pas.
2. Migration 1 = l'état actuel du schéma, écrite pour être idempotente sur une base existante (bases sans `user_version` = version 0).
3. Déplacer les ajouts de colonnes ad hoc dans des migrations numérotées.
4. Base plus récente que le binaire : refuser d'écrire, servir le mode `store_unavailable` existant avec un message clair.
5. Lignes impossibles à décoder (`lib.rs:608-615`) : compteur exposé dans le diagnostic au lieu d'un silence.
6. Tests : base vide, base actuelle copiée d'un vrai profil, base plus récente refusée.

## Étape 4. Budgets de performance en CI

Fait le 2026-12-17 (commité). `fondationd bench --budgets perf-budgets.toml` (code dans `crates/fondationd/src/bench.rs`), job `perf-budgets` dans `ci.yml`, `scripts/check-core-deps.sh` informatif. Budgets = max de 3 passes locales + 20 %, et x2 sur les temps pour le runner CI. Mesure « démarrage » = jusqu'au runtime prêt, pas jusqu'au premier `Welcome`.

Bug trouvé par le bench et corrigé : le `caffeinate` lancé à chaque tour héritait des deux bouts du pipe d'un `git` lancé en même temps par `thread_branch::fill_initial_branch`, et `CreateThread` restait bloqué jusqu'à la fin du tour. `KeepAwake` tient maintenant une assertion IOKit dans le processus, sans enfant (`turn_effects.rs`).

À suivre : créer un thread et envoyer un tour coûte 20 à 35 ms par thread (22 à 35 s pour 1 000). Pas de budget pour l'instant ; à traiter en phase 1 avec le clonage de l'état complet.

1. Ajouter un job `perf-budgets` à `.github/workflows/ci.yml` qui lance `fondationd bench` (existe déjà) sur un jeu de données fixe.
2. Budgets initiaux, mesurés d'abord puis figés avec 20 % de marge :
   - démarrage du démon jusqu'au premier `Welcome` ;
   - mémoire résidente au repos après 60 s ;
   - CPU au repos sur 30 s (cible proche de 0 %) ;
   - `load_orchestrator_state` avec 1 000 threads ;
   - taille du binaire `fondationd`.
3. Fichier `perf-budgets.toml` à la racine. Un dépassement fait échouer la CI. Relever un budget demande un commit qui modifie ce fichier.
4. Test `cargo tree -p fondationd` en CI qui liste les crates d'extension présentes. En phase 0 il est seulement informatif. Il deviendra bloquant en phase 1.

## Étape 5. Corrections ciblées

Fait le 2026-12-17 (commité). `bind_addr` dans `fondationd` (IPv6, crochets, `localhost`, erreur au lieu d'une panique). `FondationRuntime::shutdown` (`CancellationToken`) annulé par `graceful_shutdown`, écouté par les 8 boucles de fond. Échantillonneur `ps` arrêté 2 min après la dernière lecture, `ps` hors du thread async. Thread de flush tantivy réveillé seulement par une écriture en attente. Tickets expirés purgés à chaque émission. Statuts d'extension oubliés à la suppression du thread.

1. **IPv6 (C10)** : `crates/fondationd/src/main.rs:658, 711`. Remplacer `format!("{bind_host}:{port}").parse().expect(...)` par `(bind_host.parse::<IpAddr>()?, port).into()` avec une erreur propre. Test avec `::1`.
2. **Boucles sans fin (C14)** : donner un `CancellationToken` lié à l'arrêt du runtime à `auto_settle.rs:389`, `widgets/mod.rs:338`, `memory_backup/mod.rs:723`, `schedule_options.rs:449`, `lib.rs:444, :4176`, `bots_glue.rs:1180`.
3. **Échantillonneur `ps` éternel** : `settings_extras.rs:154`. Le `Weak` pointe sur une valeur tenue par un `static`. S'arrêter quand plus aucun client n'écoute.
4. **Flush tantivy chaque seconde (C8)** : `store lib.rs:497-510`. Réveil seulement s'il y a des écritures en attente.
5. **Tickets jamais purgés (C11)** : `auth lib.rs:158-175`. Expiration à la création, purge à chaque émission.
6. **`extension_status.rs`** : vider l'entrée quand un thread est supprimé.

## Commits

- `17aa50f` étape 3, `9349cb7` étape 4, `dc996b5` étape 1, `be4d6c5` étape 2, `806e4a9` étape 5.
- Pour rester sous les plafonds de `scripts/check-file-size.sh`, du code est sorti de quatre fichiers :
  - protocole : `wire.rs` (codec, négociation), `compat_tests.rs` ;
  - orchestrateur : `error.rs` ;
  - store : `search_flush_tests.rs` ;
  - remote : `bots_journal_sweep.rs`, et `memory_backup::load_items` déplacé dans `render.rs`.
- Testé en vrai le 2026-12-17 : Mac (app signée dans `/Applications`, vraie base migrée sans perte) et iPhone 18 Pro Max (app installée et lancée). Sauvegarde dans `build/backup-2026-12-17-phase0/`.

## Hors phase 0

C1 à C4 (état cloné, connexion SQLite unique, canaux non bornés, bus à pertes) et C9, C12, C13 touchent l'architecture du runtime. Ils vont en phase 1 avec l'extraction de `fondation-runtime`.

## Coordination

Les étapes 1, 2 et 5 touchent `fondation-protocol`, `fondation-providers` et `fondation-remote/src/lib.rs`, que d'autres fils modifient dans le même checkout (worktrees interdits). On commence le code une fois ces fils commités et le build vert.
