# Fondation Windows : portage natif de `fondationd`

Date : 2026-12-21. Statut : design validé en conversation, spec à relire.
Sous-projet 3 du spec `2026-12-20-android-windows-core-design.md`. Dépend du sous-projet 0 (VM `fondev-win`). Prérequis du sous-projet 4 (app Windows).

## 1. Objectif

`fondationd` tourne en natif sur Windows, sans WSL2, avec les mêmes routes, le même protocole et les mêmes agents que sur Mac. Un client (le cœur client en C#, l'iPhone, Android) s'appaire à une machine Windows comme à un Mac.

### Décisions prises

| Sujet | Décision |
|---|---|
| Versions | Windows 10 22H2 et Windows 11, x86_64 |
| Isolation du code propre à l'OS | Nouveau crate `crates/fondation-platform` |
| Démarrage | Tâche planifiée « au logon » de l'utilisateur, pas de service SCM |
| Fonctions Mac seules | Derrière une feature `macos-extras`, désactivée sur Windows |
| Développement | Uniquement sur `fondev-win` et en CI, jamais sur le Mac |

### Critères de réussite

- `cargo test --workspace` passe sur `windows-latest` en CI.
- Sur `fondev-win`, `fondationd` démarre, le cœur client en C# s'appaire, et un tour Claude Code complet aboutit (message, texte en direct, approbation, réponse).
- Le démon redémarre seul à l'ouverture de session après `fondationd service install`.
- Mac et Linux ne régressent pas : la CI existante reste verte.

## 2. Constat de départ

`cargo check -p fondationd` en cible Windows (fondev-win, 2026-12-21) donne 52 erreurs : 49 dans `fondation-bots` (surtout `engine_native/local_tools.rs` et `computer/client.rs`), 1 dans `fondation-pty`. Les crates qui en dépendent (`fondation-remote`, `fondationd`) n'ont pas encore été compilés. Environ 40 fichiers de `crates/` utilisent des API Unix : sockets Unix, `PermissionsExt`, `libc`, signaux, launchd.

## 3. Crate `fondation-platform`

Une API commune, deux implémentations (`unix.rs`, `windows.rs`) choisies par `cfg`. Les autres crates n'ont plus de `cfg(unix)` pour ces sujets.

| Module | Unix | Windows |
|---|---|---|
| `ipc` | Socket Unix | Named pipe `\\.\pipe\fondation-<user>-<nom>`, via le crate `interprocess` |
| `paths` | Chemins actuels (`~/Library/...` sur Mac) | `%LOCALAPPDATA%\Fondation\{data,logs,cache}` |
| `secret_file` | Écriture atomique, mode 0600 | Écriture atomique, ACL réservée à l'utilisateur courant (crate `windows`) |
| `process` | Groupe de processus, `SIGTERM` puis `SIGKILL` | Job Object, `CTRL_BREAK_EVENT` puis `TerminateJobObject` |
| `service` | launchd (code actuel déplacé ici) | Tâche planifiée au logon, via `schtasks` ou l'API Task Scheduler |
| `lock` | `flock` sur le dossier de données | `LockFileEx` |
| `shell` | `sh -c` | `powershell -NoProfile -Command` |

Fichiers secrets concernés : `api-token`, `client-tokens.json`, `cloud_noise.key`, et les autres fichiers écrits aujourd'hui en 0600.

Pourquoi une tâche au logon plutôt qu'un service Windows : le démon lance Claude Code, Codex et des outils qui ont besoin de la session de l'utilisateur, de son `PATH` et de ses identifiants. Un service SCM tourne dans une autre session et compliquerait tout cela.

## 4. Changements dans les crates existants

- **Tous les crates** : les usages Unix listés au §2 passent par `fondation-platform`.
- **`fondation-bots`** : les outils locaux lancent la commande via `fondation_platform::shell`. `computer/client.rs` parle au helper par `fondation_platform::ipc`. La partie `FondationComputerHelper` est derrière `macos-extras`.
- **`fondation-pty`** : ConPTY via `portable-pty`. Le code qui dépend de `libc` passe derrière `cfg(unix)` ou dans `fondation-platform`.
- **`fondation-remote`** : `computer.sock` et `desktop.sock` deviennent des endpoints `ipc`. Simulateurs, iMessage et bureau à distance sont derrière `macos-extras`.
- **`fondationd`** : verrou du dossier de données, rotation des logs, chemin de login et `service install` passent par `fondation-platform`. Sur Windows, les routes des fonctions désactivées répondent `501 Not Implemented` avec un message clair au lieu de disparaître, pour que les clients affichent « indisponible sur cette machine ».
- **Découverte des agents** : `claude.exe`, `codex.exe` et `node` sont cherchés dans le `PATH` de la session et dans les dossiers d'installation usuels (`%APPDATA%\npm`, `%LOCALAPPDATA%\Programs`).
- **Capacités** : `/api/shell` annonce le système d'exploitation de la machine et la liste des fonctions disponibles, pour que les clients masquent ce qui manque.

## 5. Tests

- **Unitaires** : chaque module de `fondation-platform` a ses tests sur les deux systèmes (ACL lue et vérifiée sur Windows, mode 0600 sur Unix, aller-retour `ipc`, verrou exclusif).
- **CI** : nouveau job `windows-daemon` sur `windows-latest` qui lance `cargo test --workspace`. Les tests qui demandent une fonction Mac seule sont marqués `cfg(feature = "macos-extras")`. Cela clôt le point « `cargo test` sur la CI Windows » reporté par le sous-projet 1.
- **Bout en bout sur `fondev-win`** : script `scripts/windows/daemon-e2e.ps1` qui démarre `fondationd`, appaire le cœur client en C# (test dans `Fondation.Core.Tests`) et lance un tour Claude Code réel. Lancé à la main sur la VM à la fin de chaque tâche qui touche au démarrage, à l'IPC ou aux agents.

## 6. Release

- `release.yml` produit un artefact `fondationd-x86_64-pc-windows-msvc.zip`.
- Le manifeste de mise à jour gagne une entrée `windows-x86_64`. `fondation-update` sait remplacer le binaire sous Windows (renommer l'exécutable en cours, puis relancer).
- La signature (Azure Trusted Signing) arrive au sous-projet 4, avec l'app. D'ici là l'artefact n'est pas signé et sert aux tests.

## 7. Hors périmètre

App WinUI et icône de notification (sous-projet 4), bureau à distance sous Windows, simulateurs, iMessage, `FondationComputerHelper` sous Windows, ARM64.

## 8. Risques

- **Hypothèses Unix cachées** : chemins avec `/`, fins de ligne, noms de fichiers interdits sous Windows, sensibilité à la casse. Les tests du workspace en CI Windows les feront remonter ; on les corrige au fil des tâches.
- **Agents sous Windows** : Claude Code et Codex en natif Windows peuvent se comporter différemment (shell, chemins). Le test de bout en bout sur `fondev-win` sert de garde-fou.
- **Antivirus** : Defender peut ralentir ou bloquer les écritures fréquentes. On le mesure sur `fondev-win` et on documente les exclusions conseillées.
