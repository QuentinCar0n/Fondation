# Audit système complet (2026-12-18)

Date : 2026-12-18. Branche : `feat/bots` (17 commits d'avance sur `origin/feat/bots`). Lecture seule : aucun fichier existant modifié, rien compilé ni commité.

Méthode : lecture des six audits du 2026-12-17 (`docs/audits/`), de `git log`, puis mesures par `grep`, `wc -l`, `cargo audit --no-fetch`, `gh run list`, `gh api` et lecture ciblée du code. Les chiffres Rust "hors tests" excluent les dossiers `tests/`, les fichiers `*_tests.rs` et les modules `#[cfg(test)] mod x { ... }` en ligne (134 452 lignes sur 281 fichiers). Les chiffres Swift "production" excluent les cibles de test (717 fichiers).

Zone en cours de modification par un autre agent, traitée comme inachevée : jetons par client appairé (`crates/fondation-remote/src/local_guard.rs`, `local_guard/`, `FondationKit/PairedClientAuth.swift`, `FondationAPI+ClientPairing.swift`). Les constats qui la touchent disent ce qu'il faut pour qu'elle tienne ses promesses, pas qu'elle est fausse.

Priorités : **P0** bloque la mise en production ou casse l'existant aujourd'hui. **P1** risque réel de sécurité, de perte de données ou de panne, à traiter avant une première version publique. **P2** dette qui coûte en fiabilité, performance ou vitesse d'équipe. **P3** hygiène. Effort : **S** moins d'une journée, **M** quelques jours, **L** une semaine ou plus.

## Résumé

| Priorité | Nombre |
|---|---|
| P0 | 1 |
| P1 | 11 |
| P2 | 18 |
| P3 | 11 |
| **Total** | **41** |

Ce qui ressort :

- **Le socle Rust est sain.** 7 `unwrap()` et 35 `expect()` hors tests, presque tous sur des invariants statiques. Protocole versionné, schéma SQLite versionné, journal d'événements élagué, suite de chaos des tours, panics capturés. La phase 0 et les vagues 1 et 2 de l'audit de fiabilité du chat sont en grande partie livrées.
- **La CI est rouge la plupart du temps** (13 succès sur 42 exécutions récentes), `main` n'est pas protégée et le dépôt est public. C'est le seul P0 : sans signal vert, aucune autre correction n'est vérifiable.
- **La sécurité repose sur "loopback = confiance totale".** Tout processus local, y compris un agent lancé par Fondation, peut piloter le démon sans jeton, lire les clés d'API stockées en clair et approuver ses propres demandes. Les bots exigent déjà le jeton en local ; le reste du démon non.
- **Le client Swift contourne son propre client HTTP** : 244 `URLSession.shared` en production. Dès que les jetons par client seront exigés hors tunnel, ces appels recevront des 401.
- **Rien n'a jamais été publié** : 0 tag, 0 release, aucun secret de signature visible sur le dépôt, iOS absent de `release.yml`.
- **Le volume continue de croître** : `fondation-remote` passe de 94 344 lignes (audit du 17) à 114 241. Les décisions produit de l'audit en cinq étapes (moteur natif des bots, VM, équipes, canaux) ne sont pas prises.

## Top 15 des améliorations (valeur / effort)

| # | Prio | Effort | Amélioration | Détail |
|---|---|---|---|---|
| 1 | P0 | S | Rendre la CI verte et protéger `main` | CI1 |
| 2 | P1 | S | iOS : "Auto-accept edits" envoie `auto`, corriger l'escalade de mode | SEC3 |
| 3 | P1 | S | Ne jamais lancer un agent dans `.` quand le dossier du fil est introuvable | REL1 |
| 4 | P1 | S | Sauvegarder `state.sqlite` avant toute migration de schéma | REL2 |
| 5 | P1 | M | Sortir les valeurs de `provider-env.*` du kv en clair et ne plus les servir par `GET /api/kv` | SEC2 |
| 6 | P1 | M | Faire passer les 244 `URLSession.shared` par le client authentifié du store | ARC3 |
| 7 | P1 | M | Exiger un jeton pour les requêtes locales (étendre la règle des bots), avec les jetons par client | SEC1 |
| 8 | P1 | M | Mettre à jour les dépendances à avis ignorés (SQLite, gix, p256, lru) | SEC4 |
| 9 | P1 | M | Couper une première version signée : secrets, tag, voie TestFlight | OPS1 |
| 10 | P1 | M | Store : lectures hors du verrou unique et état partagé au lieu de clones complets | PERF1, PERF2 |
| 11 | P1 | M | Gates CI manquants : tests iOS, `check-debug-hooks.sh`, voie E2E nocturne, `check-core-deps --strict` | CI2 |
| 12 | P2 | S | Décoder les trames WebSocket et écrire le cache du shell hors du thread principal | PERF3 |
| 13 | P2 | S | Remplacer les statiques mutables `nonisolated(unsafe)` par `@MainActor` ou un verrou | CONC1 |
| 14 | P2 | S | Webhooks joignables depuis Internet : signature obligatoire et comparaison à temps constant | SEC5 |
| 15 | P2 | M | Observabilité client : un journal structuré à la place des `try?` muets sur les chemins réseau | OPS2, REL3 |

## 1. Architecture et frontières

### ARC1 (P2, L) : `fondation-remote` reste la crate fourre-tout et grossit

- 114 241 lignes (94 344 le 17/12), `lib.rs` 4 596 lignes, 327 appels `.route(`.
- Elle dépend de `fondation-bots`, `fondation-automations`, `fondation-browser`, `fondation-pty`, `fondation-mcp`, `fondation-update` (`crates/fondation-remote/Cargo.toml:9-20`). `fondationd` ne peut pas être construit sans tout embarquer.
- La vérification de frontière existe mais ne bloque rien : `ci.yml:84` lance `scripts/check-core-deps.sh` sans `--strict`, et `perf-budgets.toml` ne liste que `fondation-automations` et `jumpspace-policy` comme extensions (pas `fondation-bots`).
- Proposition : extraire `fondation-runtime` (serveur, garde, cycle des threads) comme prévu en phase 1 de l'audit cœur/extensions, puis passer `check-core-deps` en `--strict` crate par crate.

### ARC2 (P2, L) : fichiers et vues géants

Plus gros fichiers suivis :

| Fichier | Lignes |
|---|---|
| `crates/fondation-orchestrator/src/lib.rs` | 5 566 |
| `apple/Packages/FondationKit/Sources/FondationKit/SurfaceViews.swift` | 5 311 |
| `crates/fondation-bots/src/supervisor.rs` | 4 920 |
| `crates/fondation-remote/src/lib.rs` | 4 596 |
| `apple/Apps/FondationMac/Sources/FondationMacApp.swift` | 4 516 (112 `@State`) |
| `crates/fondation-remote/src/bots_glue.rs` | 3 960 |
| `apple/Apps/FondationMac/Sources/ActivityPages.swift` | 3 646 |
| `crates/fondation-store/src/lib.rs` | 3 506 |
| `apple/Apps/FondationMobile/Sources/MobileShell.swift` | 2 553 (61 `@State`) |

- 96 fichiers dépassent 1 000 lignes ; 43 sont dans la liste d'exceptions de `scripts/file-size-baseline.txt` (limite 1 500).
- `FondationStoreViewModel` (`FondationAPI.swift:15`) est étendu par 76 `extension` dans 44 fichiers `FondationAPI*`. Tout l'état de l'app y vit.
- Proposition : découper d'abord les fichiers qui cassent la compilation ou la CI (voir CI1), puis `SurfaceViews.swift` par panneau, puis le store par domaine.

### ARC3 (P1, M) : le réseau contourne le client du store

- 244 `URLSession.shared` en production : Mac 49 dans 31 fichiers, iOS 137 dans 69 fichiers, FondationKit 58 dans 31 fichiers. Exemples : `MobileScreensPiP.swift:192`, `MobileThreadBMove.swift:98`, `MobileUsageRing.swift:70`, `MobileMiscFiles.swift:88`.
- Plus l'`enum W3HTTP` du Mac (20 références) qui renvoie `(0, Data())` sur erreur.
- Seul `FondationStoreViewModel.daemonData` (`LocalDaemonAuth.swift:171-176`) ajoute l'en-tête `Authorization`, relit le jeton après un 401 et applique le délai de 15 s (`LocalDaemonAuth.swift:150-155`).
- Conséquence directe pour le travail en cours : un iPhone appairé en direct (LAN, Tailscale) avec un jeton `fct_` aura des 401 sur tous ces écrans, car `URLSession.shared` n'envoie pas le jeton. Même chose si SEC1 est appliqué au Mac.
- Proposition : une seule porte `store.daemonData(for:)` (ou un `DaemonClient` dans FondationKit), puis une règle `grep` en CI qui refuse `URLSession.shared` dans `Apps/*/Sources` hors liste blanche (téléchargements externes).

### ARC4 (P2, M) : types du protocole recopiés à la main en Swift

- Aucun outil de génération (`typeshare`, `schemars`, `ts-rs` absents des `Cargo.toml`).
- 278 `[String: Any]` dans FondationKit, 109 sur Mac, 72 sur iOS. `handleWireFrameJSON` (`FondationAPI.swift:681-691`) passe par `JSONSerialization` puis réencode chaque sous-objet pour le décoder.
- Un seul test de contrat Swift (`BotsErrorCodesContractTests.swift`).
- Proposition : fixtures JSON dorées produites par un test Rust (`fondation-protocol`) et décodées par un test FondationKit. Effort modéré, protège contre les dérives silencieuses.

### ARC5 (P2, M) : chemins dupliqués Mac et iOS

- `MobileComposerLogic.swift:1-3` : "copiée de FondationMac/Sources/ComposerTriggers.swift ... Ne pas modifier ici sans reporter le changement côté Mac".
- Écrans bots : 22 fichiers Mac, 19 iOS, pour la même fonctionnalité.
- Correspondance des modes d'exécution écrite deux fois sur iOS, différemment (`MobileShell.swift:1362` et `:1432`), ce qui a produit SEC3.
- Préférences : 56 clés `@AppStorage` sur Mac, 48 sur iOS, 4 en commun, sans registre typé partagé.
- Proposition : logique pure dans FondationKit (composer, modes, libellés de bots), vues adaptatives uniques pour les bots.

### ARC6 (P3, S) : code mort et restes

- `verify_dpop_proof` (`crates/fondation-auth/src/lib.rs:104`) sans appelant ; `narrow_scopes` et `require_scope` (`:124`, `:140`) appelés seulement par les tests. À réutiliser dans les jetons par client ou à retirer.
- `apple/Packages/FondationClientCoreFFI` : 163 Mo non suivis, aucune référence dans les `project.yml` ni `Package.swift`.
- QUIC retiré du démon (`crates/fondation-remote/src/lib.rs:425`) mais champs encore dans le protocole (`crates/fondation-protocol/src/lib.rs:413-415`) et texte qui promet un appairage QUIC (`SettingsPagesSystem.swift:722`).
- Fichiers nommés par vague : 7 sur Mac, 13 sur iOS (`W3`, `W4`, `B1`, `B2`, `Parity`).
- `SubagentsPanelView.testSubagents` (`SubagentsPanel.swift:24`) passé en production à la fenêtre détachée (`FondationMacApp.swift:180`) : la fenêtre "Subagents" détachée est toujours vide hors démo.

### ARC7 (P2, L) : décisions de périmètre toujours ouvertes

- `fondation-bots` : 52 072 lignes dont `engine_native/` 18 540, `channels/` 10 452, `proactive/` 6 398, `team.rs` 2 273, `vm.rs` 1 337. 871 tests, contre 56 pour l'orchestrateur, qui est le cœur.
- App iPhone (69 542 lignes) aussi grosse que l'app Mac (68 503).
- 60 fichiers de `fondation-remote` citent encore le produit amont comme référence ; le script de veille amont et les registres de parité sont toujours là (supprimés depuis).
- Ce n'est pas un bug, mais c'est le premier levier sur le coût de maintenance, de CI et de revue. Les questions de la section "Décisions qui reviennent au mainteneur" de l'audit en cinq étapes restent posées.

## 2. Fiabilité

### REL1 (P1, S) : un agent peut démarrer dans le dossier courant du démon

- `crates/fondation-remote/src/lib.rs:990-992` : `resolve_thread_cwd(&thread_id).unwrap_or_else(|| PathBuf::from("."))` juste avant `adapter.run_turn`. Même repli pour la capture de checkpoint (`:1529-1531`), le diff du fil (`wire_frames.rs:86-88`), `presence.rs:359`, `workflows_labs.rs:357`.
- Quand le projet a été supprimé ou que l'index des emplacements est en retard, l'agent tourne dans le dossier courant du démon : `/` sous launchd, ou le dépôt Fondation en développement. Avec un mode Auto ou Full access, il peut modifier ce dossier ; le checkpoint et le diff montrent un autre dépôt.
- Proposition : échouer fermé (`ProviderTurnFailed { code: "thread_dir_missing" }`), diff vide, checkpoint `none`. Un test de régression avec un projet supprimé.

### REL2 (P1, S) : pas de sauvegarde avant migration, retour arrière impossible

- Les migrations sont numérotées et refusent un fichier plus récent (`crates/fondation-store/src/migrations.rs:11`, `:63-65`) : bon.
- Mais rien ne copie `state.sqlite` avant d'appliquer une migration. `fondationd update --rollback` (`fondation-update`) remet un binaire plus ancien qui refusera la base migrée : le démon ne démarre plus.
- Proposition : `VACUUM INTO 'backups/state-v{N}.sqlite'` avant la première migration en attente, garder les deux dernières, et faire restaurer la sauvegarde par `--rollback`.

### REL3 (P2, M) : erreurs avalées côté Swift

- 1 980 `try?` en production. `try? await` : Mac 172, iOS 303, FondationKit 283. `try? JSONDecoder` : 317.
- Exemple typique : `guard let (d, r) = try? await URLSession.shared.data(for: req) else { return false }` (`MobileThreadBSubagents.swift:117`). L'utilisateur voit "rien ne se passe", aucun journal n'en garde trace.
- Proposition : sur les chemins réseau et d'écriture, `do/catch` avec un `Logger` par domaine (OPS2), et une erreur visible quand l'action venait de l'utilisateur.

### REL4 (P2, S) : canaux non bornés

- Événements des agents : `mpsc::unbounded_channel()` (`crates/fondation-remote/src/lib.rs:993`), lignes jusqu'à 64 Mo (`crates/fondation-providers/src/line_reader.rs:12`). Point C3 de l'audit cœur, toujours ouvert.
- 9 autres canaux non bornés : `cloud_relay.rs:1132`, `:1559`, `cloud_direct.rs:287-288`, `cloud_webhooks.rs:167`, `desktop/hub.rs:553`, `desktop/mod.rs:370`, `review_guide.rs:564`, `fondation-browser/src/lib.rs:188`.
- Proposition : canal borné (par exemple 1 024) avec `send().await` pour les événements d'agent, ce qui ralentit la lecture du processus au lieu de remplir la mémoire.

### REL5 (P3, S) : surface de panic faible, quelques restes

- Hors tests : 7 `unwrap()`, 35 `expect()`, 3 `panic!`/`unreachable!`. Presque tous sur des en-têtes statiques ou des invariants locaux.
- `schedule_options.rs:917-921` : `local_at` (aide "used by tests") est publique et compilée en production, avec `.expect("valid local time")` qui panique sur une heure inexistante (changement d'heure). La passer sous `#[cfg(test)]`.

### REL6 (P2, M) : tests instables et E2E rouge en CI

- Dernier échec Rust : `crates/fondation-remote/tests/memory_backup_e2e.rs:201` (exécution 50164416199).
- 106 appels `sleep(` dans `crates/*/tests`, source classique d'instabilité sur des runners chargés.
- Banc E2E : C1 instable au premier essai (rapport de consolidation).
- Proposition : remplacer les attentes fixes par des attentes sur condition avec délai maximal, et marquer les tests instables en quarantaine explicite plutôt que de laisser la CI rouge.

Points forts relevés : surveillance du démon par le Mac avec relance et backoff (`DaemonLauncher.swift:305`, `:347`), launchd `KeepAlive` pour l'agent persistant (`crates/fondationd/src/main.rs:870`), `catch_panics` en middleware HTTP (`panic_guard.rs`), journal d'événements élagué et `auto_vacuum = INCREMENTAL` (`migrations.rs:23`), `report` avec réessai pour les commandes terminales (`lib.rs:1792`).

## 3. Sécurité

### SEC1 (P1, M) : toute requête locale a tous les droits

- `local_guard.rs:357-360` : une requête dont le pair TCP est loopback, avec un `Host` loopback et sans en-tête de proxy, passe en `RequestAuth::NoToken` et atteint toutes les routes (sauf bots et quelques routes d'appareil).
- Qui est "local" : tout processus de la machine, tout autre compte utilisateur du Mac, et surtout les agents que Fondation lance. Un agent qui peut exécuter `curl` sans approbation (mode Auto, commande déjà autorisée) peut appeler `/api/dispatch`, répondre à ses propres demandes d'approbation, relancer un tour en `full_access`, lire `/api/kv/provider-env.*` (SEC2).
- Incohérence : les bots exigent déjà le jeton même en loopback (`bots_glue.rs:879-883`, `FONDATION_BOTS_LOCAL_TOKEN`), et le Mac sait déjà l'envoyer (`LocalDaemonAuth`). La règle n'est simplement pas générale.
- `is_local` considère aussi qu'un pair absent est local (`local_guard.rs:387`, `peer.is_none_or(...)`) : sûr aujourd'hui, fragile si un nouvel écouteur ne fournit pas `ConnectInfo`.
- Proposition : jeton exigé pour toutes les routes d'écriture et de secrets, y compris en loopback ; `GET /api/health` reste ouvert. Ne pas transmettre le jeton aux processus des agents. À faire avec la migration ARC3, sinon les écrans qui utilisent `URLSession.shared` cassent sur Mac.

### SEC2 (P1, M) : clés d'API en clair dans SQLite et servies par HTTP

- Les variables d'environnement des fournisseurs sont stockées dans `kv_settings` sous `provider-env.<instance>` ; une ligne `{"name", "value"}` garde la valeur en clair (`secret_providers.rs:165`, `:181-182`). Seules les lignes `secret` pointent vers 1Password.
- `GET /api/kv/{key}` (`lib.rs:3585-3606`) renvoie la valeur telle quelle à tout client admis : processus local sans jeton (SEC1), appareil appairé via le tunnel.
- Sur disque : `state.sqlite` est en `0644` (protégé seulement par le dossier en `0700`).
- Proposition : stocker les valeurs dans le trousseau (la crate `security-framework` est déjà une dépendance, `crates/fondation-remote/Cargo.toml:53`) avec une référence dans le kv ; masquer les valeurs à la lecture (`"value": "••••"`) ; refuser la lecture de `provider-env.*` hors jeton plein.

### SEC3 (P1, S) : iOS élève le mode d'exécution choisi

- `MobileShell.swift:1432` : `let mode = permission == "full_access" ? "full_access" : (permission == "supervised" ? "supervised" : "auto")`.
- Le sélecteur propose "Auto-accept edits" (`MobileShell.swift:859-863`) et le mode du fil peut valoir `auto_accept_edits` (`:337`). Dans ces deux cas, le message part en `auto`, qui donne plus de droits (`RuntimeMode`, `crates/fondation-protocol/src/lib.rs:89-95`, l'ordre des variantes est l'ordre d'accès).
- Le chemin du chat latéral (`:1362`) fait autrement (repli sur `parent.runtimeMode`).
- Proposition : envoyer `permission` tel quel après validation contre la liste des quatre modes ; une seule fonction dans FondationKit, testée.

### SEC4 (P1, M) : avis de sécurité ignorés

`cargo audit --no-fetch` (base locale, date non vérifiée) et `deny.toml:13-23` :

| Avis | Paquet | Nature | État |
|---|---|---|---|
| RUSTSEC-2026-0459 | libsqlite3-sys 0.30.1 (SQLite embarqué) | CVE du moteur SQLite | ignoré, "upgrade rusqlite to 0.44" |
| RUSTSEC-2025-0021 | gix-features 0.40 | collisions SHA-1 non détectées | ignoré |
| RUSTSEC-2025-0140 | gix-date 0.9.4 | chaîne non UTF-8 | ignoré |
| RUSTSEC-2026-0387 | crypto-bigint 0.5.5 (via p256) | variations de temps | ignoré |
| RUSTSEC-2026-0253, 2026-0002 | lru 0.12.5 | unsound | non listé dans `deny.toml` |
| RUSTSEC-2026-0306 | faster-hex 0.9.0 | unsound | non listé |

- Proposition : rusqlite d'abord (SQLite manipule tout l'état), puis gix (ou réduire gix aux 8 appels de lecture, cf. audit en cinq étapes), p256 0.14. Ajouter `cargo audit` ou `deny check advisories` avec `unsound = "deny"`.

### SEC5 (P2, S) : webhooks venant d'Internet

- Le relais expose `POST <relay>/v1/hooks/<host_id>/<token>` et le démon rejoue chaque requête sur `/api/hooks/<token>` (`cloud_webhooks.rs:4-10`).
- La signature HMAC est optionnelle (`schedule_options.rs:632`) ; sans elle, quiconque connaît l'URL déclenche un tour d'agent dont le prompt contient le corps de la requête, avec le mode d'exécution de la tâche.
- Le jeton est comparé avec `==` (`schedule_options.rs:605`), pas à temps constant.
- Proposition : signature obligatoire pour une tâche joignable par le relais, comparaison à temps constant (`local_guard::constant_eq` existe), et le corps marqué comme contenu non fiable dans le prompt.

### SEC6 (P3, S) : permissions des fichiers de données

- `FondationStore::open` crée le dossier avec l'umask par défaut (`crates/fondation-store/src/lib.rs:504-506`). Sur la machine auditée : `state.sqlite`, `logs/`, `fondationd.log`, `backups/`, `worktrees/` en `0644`/`0755`, le dossier racine en `0700`.
- Proposition : `0700` explicite à la création du dossier et `0600` sur la base, comme `api-token` (`local_guard.rs:432`).

### SEC7 (P3, S) : droits demandés plus larges que l'usage

- Mac : `audio-input`, `apple-events`, calendriers, contacts, localisation (`apple/Apps/FondationMac/Fondation.entitlements`). App non sandboxée (attendu pour un outil qui lance des agents), Hardened Runtime actif (`project.yml:47`).
- iOS : HealthKit (`apple/Apps/FondationMobile/Fondation.entitlements`) dans une app de pilotage d'agents : risque de refus à la revue App Store si la fonction n'est pas centrale.
- Proposition : retirer les droits des fonctions non livrées dans la première version.

Points forts : liste d'hôtes contre le DNS rebinding, contrôle d'`Origin`, jeton comparé à temps constant (`local_guard.rs:576`), secret de tunnel jamais écrit (`:66-72`), chemins de fichiers vérifiés (`media.rs:259-272`, `fondation-git/src/conflicts.rs:456`), aucune clé trouvée dans 14 Mo de traces locales (`logs/server.trace.ndjson*`), en-têtes de signature masqués dans le journal des livraisons (`webhook_deliveries.rs:254`), aucun secret réel dans les fichiers suivis (seulement des fixtures de test).

## 4. Performance

### PERF1 (P1, M) : une seule connexion SQLite, appelée depuis l'async

- `FondationStore { conn: Mutex<Connection> }` (`crates/fondation-store/src/lib.rs:217`). Point C2 de l'audit cœur, toujours ouvert.
- 348 appels `rt.store.` / `self.store.` dans `fondation-remote`, seulement 3 `spawn_blocking` qui enveloppent un appel au store. Exemple : `api_shell` (`lib.rs:2261-2268`) lit SQLite sur un thread du runtime tokio.
- Effet : une écriture longue (migration de fil, `reclaim_space`, gros tour) bloque toutes les lectures et des threads du runtime.
- Proposition : un petit pool de connexions en lecture seule (WAL le permet) et la connexion d'écriture derrière un acteur ou `spawn_blocking`.

### PERF2 (P1, M) : l'état complet de l'orchestrateur est cloné à chaque lecture

- `load_orchestrator_state` renvoie `st.clone()` du cache (`crates/fondation-store/src/lib.rs:591-599`), 208 appelants hors tests. Point C1, toujours ouvert.
- Le banc CI mesure 1 000 fils avec un tour chacun (`ci.yml:82`, budget `state_load_ms = 25`), pas des historiques longs.
- Proposition : `Arc<OrchestratorState>` avec copie à l'écriture, ou des accesseurs ciblés (un fil, un run) ; ajouter au banc un scénario 200 fils de 5 000 éléments.

### PERF3 (P2, S) : travail lourd sur le thread principal côté client

- Chaque trame WebSocket est décodée en `[String: Any]`, réencodée puis décodée sur l'acteur principal (`FondationAPI.swift:681-691`). Point C12, toujours ouvert.
- Chaque trame `shell` réencode tout le shell en JSON et l'écrit sur disque, sur le thread principal (`FondationAPI.swift:261-263`).
- Proposition : décodage `nonisolated` dans une tâche détachée, application sur le main ; écriture du cache regroupée et hors main.

### PERF4 (P2, M) : polling côté Swift

- En production : 102 boucles `while true` / `while !Task.isCancelled`, 351 `Task.sleep`, 59 `asyncAfter`, 43 minuteries (`Timer`, `TimelineView(.periodic)`).
- Point C15, toujours ouvert. Coût en batterie sur iPhone et en CPU au repos sur Mac.
- Proposition : inventaire des boucles, abonnement au flux d'événements quand il existe, arrêt en arrière-plan.

### PERF5 (P3, S) : budgets de performance peu représentatifs

- `perf-budgets.toml` : démarrage, chargement d'état, RSS et CPU au repos, taille du binaire. Rien sur la latence de frappe à l'affichage ni sur un historique long (voir PERF2).

## 5. Concurrence

### CONC1 (P2, S) : statiques mutables `nonisolated(unsafe)`

25 `nonisolated(unsafe)` en production, dont des dictionnaires et variables mutables sans verrou :

- `MarkdownView.swift:405` (`sizes`), `MarkdownThreadB2Links.swift:18-19`, `:56`, `MarkdownModelReferences.swift:17`, écrits depuis `FondationAPI.swift:1708` et `MobileThreadB2Support.swift:23`.
- `MobileChatsList.swift:1811-1812`, `MacChrome.swift:568`, `:623`, `MobileChrome.swift:512`, `AccountKeychain.swift:52`, `FondationAPI.swift:180`, `DaemonLauncher.swift:625`.

Le commentaire "Layout runs on the main thread" suffit aujourd'hui, mais `MarkdownView.parse` est déjà `nonisolated` (`MarkdownView.swift:79`) : le jour où le rendu ou la mesure part en arrière-plan (D17), la course devient un plantage. Proposition : `@MainActor static` ou `Mutex` (Synchronization) ; le compilateur fera alors le contrôle.

### CONC2 (P3, S) : `@unchecked Sendable` sans justification

- 64 en production. Ceux du helper (`DesktopCapture.swift:15`, `DesktopEncoder.swift:18`, `InputTap.swift:85`) ont un commentaire de justification ; ceux de FondationKit et des apps non : `UncheckedW4` (`SettingsAcp.swift:11`), `UncheckedBox` (`MarkdownMediaLoader.swift:417`), `BotGoCounter.swift:7`, `AccountRelayTunnel.swift:29`.
- Proposition : même règle partout, un commentaire "pourquoi c'est sûr" exigé en revue.

### CONC3 (P3, S) : tâches Rust et verrous

- 100 `tokio::spawn` hors tests, 55 mentions de `CancellationToken`. Les boucles signalées le 17/12 s'arrêtent maintenant (`widgets/mod.rs:341` passe par `until_shutdown`).
- 1 044 `.lock()` (surtout `parking_lot`), 45 verrous `tokio::sync` concentrés dans les bots. `clippy -D warnings` (`ci.yml:61`) couvre `await_holding_lock`.
- 46 blocs `unsafe` pour 38 commentaires `SAFETY`. `set_var` seulement avant le runtime (`login_path.rs:93`, `:103`).
- Proposition : à chaque nouvelle tâche de fond, un jeton d'annulation ou `until_shutdown` ; vérification en revue.

## 6. Tests et CI

### CI1 (P0, S) : CI rouge, `main` non protégée, dépôt public

- 42 dernières exécutions de `CI` : 13 succès, 26 échecs, 3 annulations. Depuis le 15/12, 2 succès sur 17.
- Dernier `main` : échec du build iOS, `MobileChatsList.swift:509: the compiler is unable to type-check this expression in reasonable time` (exécution 50312043127). Le job Rust précédent échouait sur `memory_backup_e2e.rs:201`.
- `gh api .../branches/main/protection` : "Branch not protected". Dépôt `PUBLIC`.
- Durée : job Rust environ 20 min, job Apple 16 à 20 min, 22 à 32 min de bout en bout.
- Proposition : corriger les deux échecs, protéger `main` avec les jobs `rust`, `apple`, `deny` obligatoires, et ajouter `-Xfrontend -warn-long-expression-type-checking=300` (aucun `OTHER_SWIFT_FLAGS` dans les `project.yml`) pour voir ces expressions en local avant la CI.

### CI2 (P1, M) : gates manquants

- Tests iOS jamais lancés en CI : la cible `FondationMobileTests` (2 fichiers) et `FondationMobileUITests` existent (`apple/Apps/FondationMobile/project.yml:63-142`), la CI ne fait que `build` (`ci.yml:157-162`).
- App Mac sans cible de test.
- Banc E2E (`scripts/e2e-user`, 43 scénarios, 56 min) seulement en local ; 4 scénarios bloqués faute de mode appairage.
- `scripts/check-debug-hooks.sh` n'est appelé nulle part (ni CI, ni hook).
- `scripts/check-core-deps.sh` informatif seulement (ARC1).
- Le hook `scripts/githooks/pre-commit` n'est pas actif : `git config core.hooksPath` est vide.
- Proposition : lancer `FondationMobileTests` sur simulateur en CI, ajouter `check-debug-hooks.sh` au job `meta`, une voie E2E nocturne sur un runner Mac dédié, et un script d'installation qui règle `core.hooksPath`.

### CI3 (P2, M) : couverture déséquilibrée

| Crate | Tests | Lignes |
|---|---|---|
| fondation-remote | 938 | 114 241 |
| fondation-bots | 871 | 52 072 |
| fondation-providers | 153 | 16 646 |
| fondation-store | 62 | 8 934 |
| fondation-orchestrator | 56 | 5 829 |
| fondation-git | 48 | 6 473 |
| fondation-protocol | 16 | 2 958 |
| fondation-auth | 5 | 400 |
| fondation-mcp | 1 | 811 |

- FondationKit : 819 tests dans 123 fichiers. Apps : 2 fichiers de tests iOS, 0 sur Mac.
- Le cœur (orchestrateur, protocole, authentification) a moins de tests que l'extension bots. `fondation-auth` porte les tickets et l'identité avec 5 tests.
- Proposition : tests de propriétés sur `decide` (orchestrateur), fixtures dorées du protocole (ARC4), tests de la garde locale avec les jetons par client (en cours).

### CI4 (P3, S) : temps de CI

- `brew install xcodegen` à chaque exécution, pas de cache DerivedData ni SPM (`ci.yml:139-162`).
- `target/` local à 374 Go (plafond fixé à 40 Go par le nettoyage quotidien).
- Proposition : cache `actions/cache` sur `~/Library/Developer/Xcode/DerivedData` et `.build`, binaire xcodegen épinglé.

## 7. Exploitation et livraison

### OPS1 (P1, M) : aucune version n'a jamais été publiée

- 0 tag, 0 release (`gh release list` vide), `CHANGELOG.md` uniquement en `[Unreleased]`, `VERSION` = `0.1.0`.
- `gh secret list` ne montre aucun secret : `APPLE_CERT_P12_BASE64`, `APPLE_API_KEY_*`, `UPDATE_SIGNING_KEY` attendus par `release.yml:115-117`, `:211` sont absents. Une release produirait des artefacts non signés et un manifeste de mise à jour non signé.
- iOS absent de `release.yml` ; seul `packaging/ios/ExportOptions-AppStore.plist` existe.
- 17 commits non poussés sur `feat/bots` : le travail n'existe que sur ce disque.
- Proposition : pousser, configurer les secrets, couper `v0.1.0-beta.1` pour exercer toute la chaîne (signature, notarisation, Sparkle, `fondationd update`), puis ajouter une voie TestFlight.

### OPS2 (P2, M) : peu d'observabilité côté client

- Swift production : 16 `Logger(`, 1 `os_log`, 4 `NSLog`, 15 `print(`, contre 1 980 `try?`.
- Rapports de plantage : MetricKit et `.ips` gardés sur l'appareil (`CrashDiagnostics.swift:1-3`), copiés à la main par l'utilisateur. Rien pour savoir qu'une version plante chez un testeur.
- Côté démon, c'est bien fait : traces NDJSON avec rotation à 10 Mo (`observability.rs:4`, `:630`), hook de panic (`panic_guard.rs:35`).
- Proposition : un `Logger` par domaine dans FondationKit (réseau, flux, composer, appairage), exporté avec les diagnostics ; envoi volontaire et anonymisé des rapports de plantage pour la bêta.

### OPS3 (P2, M) : configuration par variables d'environnement éparpillées

- 186 lectures `environment["FONDATION_...` en production Swift (Mac 130, iOS 30, FondationKit 27) et 401 `UserDefaults.standard`.
- Les sondes iOS (`MobileFrameProbe.swift`, `MobileThreadA11yDump.swift`) sont compilées en Release, activées par argument de lancement, sans `#if DEBUG`.
- Proposition : un registre unique des drapeaux de débogage sous `#if DEBUG`, et un registre typé des préférences (voir UX2).

### OPS4 (P3, S) : journaux launchd sans rotation

- Le plist de l'agent persistant écrit `fondationd.log` et `fondationd.err.log` (`crates/fondationd/src/main.rs:870-872`) sans rotation, en `0644`.
- Proposition : rediriger vers `/dev/null` (les traces structurées suffisent) ou faire tourner ces fichiers au démarrage.

### OPS5 (P3, S) : poids du dépôt et du poste

- Pack git : 529 Mo ; 202 références importées du dépôt amont toujours présentes ; `FondationClientCoreFFI` 163 Mo non suivi ; `target/` 374 Go.
- Proposition : élaguer ces références, `git gc`, supprimer le paquet FFI, `cargo clean -p` des profils inutilisés.

## 8. Cohérence produit Mac et iOS

Les audits UI couvrent le détail des écrans ; ici, seulement ce qui traverse les deux apps.

### UX1 (P2, S) : modes d'exécution différents selon l'appareil

- Mac : quatre modes (`SettingsPagesAgents.swift:222`). iOS, réglages : quatre (`MobileSettingsPages.swift:278`). iOS, composer : trois, sans "Auto" (`MobileShell.swift:859-863`), alors que "Auto" est le mode par défaut du protocole (`crates/fondation-protocol/src/lib.rs:92-93`).
- Un fil en "Auto" ouvert sur iPhone affiche un libellé qui n'est pas dans le menu. Avec SEC3, le même fil peut changer de mode sans que l'utilisateur le voie.

### UX2 (P2, M) : préférences locales à chaque appareil

- 4 clés `@AppStorage` communes sur environ 100. "Envoyer avec Retour", affichage, haptique, ordre des micros : chaque app a ses clés et ses valeurs par défaut.
- Proposition : registre typé dans FondationKit (`SharedPrefs` existe déjà pour quelques clés), et décision produit sur ce qui suit l'utilisateur (via le kv du démon) ou reste propre à l'appareil.

### UX3 (P2, L) : périmètre iPhone

- iPhone et Mac ont la même taille de code et presque les mêmes fonctions (terminal, navigateur, bureau à distance, revue de PR, réglages de modèles vocaux). Chaque fonction double le coût des corrections (voir les deux audits UI : 136 et plus de 140 constats).
- Proposition (déjà dans l'audit en cinq étapes) : un iPhone centré sur fils, lecture, approbation, réponse et notifications ; le reste sur Mac et iPad.

### UX4 (P3, S) : écrans de bots en double

- 22 fichiers Mac, 19 iOS, des helpers recopiés (`targetSummary`, `timeLabel`, `scheduleSummary`, cité par l'audit UI Mac). Une seule vue adaptative par écran.

## Déjà corrigé depuis les audits précédents

Vérifié dans le code ou l'historique :

- Protocole : variantes inconnues décodées (`dc996b5`), négociation de version au `Hello` (`be4d6c5`), portées du `Welcome` issues de l'autorisation (`181798a`). Points C6 et C7.
- Schéma SQLite versionné par `user_version`, migrations transactionnelles (`17aa50f`, `migrations.rs`). Point C5.
- Journal d'événements : instantanés de streaming non journalisés, une ligne par élément, rétention des reçus et de l'outbox, vacuum incrémental (`crates/fondation-store/src/lib.rs:736-760`, `:2146-2171`). Point C4.
- Écoute IPv6, boucles qui s'arrêtent, échantillonneur au repos (`806e4a9`). Points C10 et C14.
- Budgets de performance en CI et keep-awake unique (`9349cb7`).
- `cargo fmt` et `clippy -D warnings` bloquants (`5049d5e`), `cargo deny` (`bc8179c`), `cargo machete` (`ci.yml:86-96`), filtres `paths-ignore` (`f3a3e4d`).
- Outils MCP non implémentés : erreur `not_implemented` au lieu d'un faux succès (`crates/fondation-remote/src/mcp_bridge.rs:825-828`).
- Transport QUIC retiré du démon (`lib.rs:425`).
- Un seul exécuteur git (`bbec969`), un fichier par adaptateur de fournisseur (`1e8669b`), modules `pub(crate)` et code mort supprimé (`9a0baec`, `f42c478`).
- CLI qui passe par le démon vivant au lieu d'ouvrir un second store (`crates/fondationd/src/main.rs:904`). Point C9.
- Fils actifs paginés au-delà de 200 (`lib.rs:2276-2291`). Point C10 de la fiabilité.
- Fiabilité du chat, vérifications ponctuelles : lignes de sous-agents séparées (A5, `claude.rs:338`), fin de tour Codex filtrée par fil (A6, `codex.rs:843`), arrêt borné avant SIGKILL (A7, `acp.rs:649`), attente du worktree avant le premier tour (B6, `lib.rs:961-984`), `loadThread(select:)` (D1, `FondationAPI.swift:908`), décodage tolérant des pages (D13, `Models.swift:453-465`), suite de chaos (`3c834f4`).
- Audit UI Mac : les dix points prioritaires sont corrigés (section "Fix status" du document).
- Audit UI iOS : suppression groupée confirmée (`MobileChatsList.swift:883`), mode du composer initialisé depuis le fil (`MobileShell.swift:337`).
- Routes santé derrière le jeton ou le tunnel (`de41507`), pas de lien symbolique hors du projet (`089d00a`), lien Connect en https avec jeton (`4b4b249`).
- `*.orig` et captures de `design/` ignorés par git (`.gitignore`).

## Points ouverts des audits précédents, toujours valides

- **Cœur/extensions C1, C2** : clone complet de l'état, connexion SQLite unique. Voir PERF1, PERF2.
- **C3** : canal d'événements non borné, lignes de 64 Mo. Voir REL4.
- **C12** : décodage des trames sur le thread principal. Voir PERF3.
- **C13** : types recopiés, `[String: Any]`. Voir ARC4.
- **C15** : polling Swift. Voir PERF4.
- **Section 5 de l'audit cœur** : extraire `fondation-runtime`, trait `Extension`, découpage du store Swift, registres à la place des enums fermés (`RightSurface`, `SettingsPage`, `MainPage`). Rien n'a commencé. Voir ARC1, ARC2.
- **Audit en cinq étapes, étape 1** : décisions produit (parité, moteur natif, VM, équipes, canaux, périmètre iPhone, un seul mode d'UI). Voir ARC7, UX3.
- **Étape 2** : `FondationClientCoreFFI` (163 Mo) toujours sur le disque, les références importées toujours là. Fonctions mortes de `fondation-auth`. Voir ARC6, OPS5.
- **Étape 3** : `W3HTTP` (20 références) et 244 `URLSession.shared`. `MobileComposerLogic` recopié. Voir ARC3, ARC5.
- **Étape 4** : `fondation-remote` en une seule unité de compilation (114 241 lignes). Un seul `#Preview` dans tout le code Swift.
- **Étape 5** : 0 tag, release jamais exécutée ; app Mac sans cible de test ; `fondation-mcp` avec 1 test. Voir OPS1, CI2, CI3.
- **Consolidation E2E** : A4 (un lien "lecture seule" donne un accès complet) en cours avec les jetons par client ; A3 (route `FONDATION_SCREEN=pair`) ; C1 instable ; Dynamic Type sur iOS.
- **Audits UI** : iOS 3b, 6b, 7, 8a, 8b, 8c, 9, 10b, 10d ; Mac : tunnel d'aperçu, "Set as default" des profils de navigateur, lignes de réglages masquées en attente de leur fonction ; fenêtre "Surface" détachée à moitié câblée (voir aussi ARC6, `testSubagents`).
