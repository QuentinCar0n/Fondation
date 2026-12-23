# Portage Windows de `fondationd` : plan d'implémentation

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `fondationd` compile, passe ses tests et fait un tour Claude Code complet en natif sur Windows 10 22H2 et 11 (x86_64), sans régression sur Mac et Linux.

**Architecture:** Un crate `crates/fondation-platform` regroupe le code propre à l'OS (fichiers secrets, chemins, shell, arbre de processus, démarrage au logon). Les crates existants l'appellent au lieu de leurs helpers Unix dupliqués. Les fonctions qui dépendent du Mac (helper Computer, bureau à distance, simulateurs, iMessage, Apple Mail, app hôte) sont compilées seulement sur Unix ; sur Windows leurs routes répondent `501` et `EnvironmentDescriptor.capabilities` ne les annonce pas.

**Tech Stack:** Rust 2024, tokio, `windows-sys` (ACL, Job Objects), `same-file` (identité de fichier), `portable-pty` 0.9 (ConPTY), `schtasks.exe`, GitHub Actions `windows-latest`, C# .NET 9 (test de bout en bout via `Fondation.Core.Tests`).

**Spec:** `docs/superpowers/specs/2026-12-21-windows-daemon-design.md` (et le spec parent `2026-12-20-android-windows-core-design.md`).

## Écarts au spec, constatés dans le code

- **Pas de module `ipc`.** Le démon n'écoute sur aucun socket Unix : il sert HTTP et WS en TCP. Les deux seuls usages de sockets Unix sont des connexions vers `computer.sock` (helper Computer) et `desktop.sock` (bureau à distance), deux fonctions Mac. On les compile seulement sur Unix au lieu de les porter.
- **`cfg(unix)` au lieu d'une feature `macos-extras`.** Une feature Cargo ne se choisit pas par cible : il faudrait passer des drapeaux à chaque `cargo test` sous Windows. Le `cfg` donne le même résultat (code Mac absent sous Windows, Linux inchangé) sans drapeau.
- **`EnvironmentDescriptor` a déjà `os` et `capabilities`** (`crates/fondation-protocol/src/lib.rs:592`). On les remplit correctement au lieu d'ajouter des champs.

## Global Constraints

- Cibles : Windows 10 22H2 et Windows 11, `x86_64-pc-windows-msvc`. ARM64 hors périmètre.
- Données sous Windows : `%LOCALAPPDATA%\Fondation\{data,logs,cache}`. Mac et Linux gardent leurs chemins actuels (`~/.fondation/userdata`, etc.) sans changement.
- Fichiers secrets sous Windows : ACL avec un seul ACE, accès complet pour l'utilisateur courant, héritage coupé. Sous Unix : 0600 (fichiers) et 0700 (dossiers), comme aujourd'hui.
- Démarrage : tâche planifiée « au logon » de l'utilisateur, nom `Fondation\fondationd`, jamais un service SCM.
- Routes des fonctions absentes sous Windows : `501 Not Implemented`, corps JSON `{"error":"unsupported_on_platform","feature":"<nom>"}`.
- Aucun comportement ni chemin ne change sur Mac et Linux : la CI existante (`rust`, `linux`, `apple`, `client-core-*`) reste verte à chaque task.
- Tout le développement se fait sur `fondev-win` (build, tests) et en CI, jamais sur le Mac. `fondev-linux` peut servir pour vérifier la non-régression Linux.
- Règles d'écriture : jamais de tiret cadratin, jamais de ligne d'attribution Claude dans les commits. Commits : chemins explicites, jamais `git add -A`.
- Branche : `feat/windows-daemon`, créée depuis `origin/feat/client-core`.

## Review Focus

1. **Chemins avec espaces ou non ASCII** (`C:\Users\Jean Dupont\`, `C:\Users\Zoé\`) : données, logs, tâche planifiée et lancement des agents marchent. Test : `paths::tests::data_dir_with_space_and_accent` et `service::tests::task_xml_quotes_paths` (Tasks 1 et 7).
2. **Arrêt d'un tour pendant qu'un outil tourne** : tout l'arbre de processus meurt (outil, `node`, sous-shells), aucun processus orphelin ne garde un verrou sur un fichier du projet. Test : `process::tests::kill_tree_kills_grandchildren` (Task 2).
3. **Démon déjà lancé** (second démarrage, ou tâche au logon plus lancement manuel) : le second sort avec le code 75 et laisse le premier intact. Test : `data_dir_lock` `second_acquire_is_held` sous Windows (Task 7).
4. **Mise à jour pendant que le démon tourne** : l'exécutable en cours est renommé, le nouveau prend sa place, l'ancien est supprimé au démarrage suivant. Test : `install::tests::replace_running_exe_windows` (Task 9).
5. **Fichiers de projet en CRLF ou en lecture seule** : les outils locaux lisent et écrivent sans changer les fins de ligne ni échouer en silence. Test : `local_tools` `write_preserves_crlf` et `write_readonly_reports_error` (Task 3).

---

### Task 1: Crate `fondation-platform` : chemins, fichiers secrets, shell

**Files:**
- Create: `crates/fondation-platform/Cargo.toml`, `src/lib.rs`, `src/paths.rs`, `src/secret_file.rs`, `src/shell.rs`, `src/unix.rs`, `src/windows.rs`
- Modify: `Cargo.toml` (membre du workspace, dépendances `windows-sys` et `same-file` au niveau du workspace)

**Interfaces:**
- Produces: `fondation_platform::paths::{default_data_dir() -> PathBuf, logs_dir(data_dir: &Path) -> PathBuf}`. Unix : `~/.fondation/userdata` (valeur actuelle de `fondationd::default_data_dir`) ; Windows : `%LOCALAPPDATA%\Fondation\data`, logs dans `%LOCALAPPDATA%\Fondation\logs`.
- Produces: `fondation_platform::secret_file::{write_private(path: &Path, bytes: &[u8]) -> io::Result<()>, ensure_private_dir(path: &Path) -> io::Result<()>, restrict(path: &Path) -> io::Result<()>, is_private(path: &Path) -> io::Result<bool>}`. Écriture atomique (fichier temporaire dans le même dossier, puis rename). Unix : 0600 et 0700 avec `O_NOFOLLOW` ; Windows : ACL de l'utilisateur courant seul, refus si la cible est un lien symbolique.
- Produces: `fondation_platform::shell::{script_command(script: &str) -> std::process::Command, login_shell() -> PathBuf}`. Unix : `/bin/zsh -c` si présent, sinon `/bin/sh -c` (respecte le comportement actuel de chaque appelant via un paramètre si besoin) ; Windows : `powershell.exe -NoProfile -NonInteractive -Command`.
- Produces: `fondation_platform::path_list::{split(s: &OsStr) -> Vec<PathBuf>, join(parts) -> OsString}` (`:` ou `;`), pour remplacer les `as_bytes` de `local_tools.rs`.

- [ ] **Step 1:** Tests : `write_private_creates_owner_only` (Unix : mode 0600 ; Windows : `is_private` vrai, un seul ACE), `write_private_is_atomic` (fichier existant remplacé, aucun `.tmp` restant), `write_private_refuses_symlink`, `ensure_private_dir_tightens_existing`, `data_dir_with_space_and_accent`, `script_command_runs_echo` (sortie `hello`), `path_list_roundtrip`.
- [ ] **Step 2:** `cargo test -p fondation-platform` sur fondev-win et fondev-linux : FAIL.
- [ ] **Step 3:** Implémenter (Windows : `SetNamedSecurityInfoW` avec un DACL protégé, SID via `GetTokenInformation(TokenUser)`).
- [ ] **Step 4:** Même commande sur les deux VM : PASS.
- [ ] **Step 5:** Commit.

### Task 2: `fondation-platform::process` : arbre de processus

**Files:**
- Create: `crates/fondation-platform/src/process.rs`

**Interfaces:**
- Produces: `trait CommandExtTree { fn new_process_tree(&mut self) -> &mut Self; }` pour `std::process::Command` et `tokio::process::Command`. Unix : `process_group(0)` ; Windows : `CREATE_NEW_PROCESS_GROUP | CREATE_SUSPENDED` puis affectation à un Job Object.
- Produces: `struct ProcessTree` construit par `ProcessTree::attach(child: &tokio::process::Child) -> io::Result<ProcessTree>` (Windows : assigne au Job Object créé avec `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, puis reprend le thread ; Unix : garde le pgid), avec `fn interrupt(&self) -> io::Result<()>` (Unix `SIGTERM` au groupe ; Windows `GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT)`), `fn kill(&self) -> io::Result<()>` (Unix `SIGKILL` au groupe ; Windows `TerminateJobObject`), `fn is_alive(&self) -> bool`.
- Produces: `fn signal_pid(pid: u32, graceful: bool) -> io::Result<()>` pour les appelants qui n'ont qu'un PID (`settings_extras.rs`, `host_app.rs`).

- [ ] **Step 1:** Tests : `kill_tree_kills_grandchildren` (le script lance un petit-enfant qui dort, après `kill` aucun des deux n'est vivant), `interrupt_lets_child_exit`, `drop_of_tree_kills_children_windows` (cfg windows), `is_alive_false_after_exit`.
- [ ] **Step 2:** FAIL sur les deux VM. **Step 3:** implémenter. **Step 4:** PASS sur les deux VM. **Step 5:** Commit.

### Task 3: `fondation-bots` compile et teste sous Windows

**Files:**
- Modify: `crates/fondation-bots/src/engine_native/local_tools.rs`, `engine_native/native_policy.rs`, `policy.rs`, `computer/client.rs`, `computer/gateway.rs`, `api.rs`, `paths.rs`, `proactive/files.rs`, `helper_launcher.rs`, `channels/mod.rs`, `Cargo.toml` (`libc` passe sous `[target.'cfg(unix)'.dependencies]`)

**Interfaces:**
- Consumes: `secret_file::*`, `shell::script_command`, `path_list::*` (Task 1), `CommandExtTree`, `ProcessTree` (Task 2).
- `local_tools.rs` :
  - shell : `script_command` + `new_process_tree` + `ProcessTree` à la place de `process_group(0)` et de `libc::kill` ;
  - lecture de la sortie : `tokio::process` stdout piped à la place du `pipe::Receiver::from_owned_fd` ;
  - fichiers : garder la famille `openat` sous `cfg(unix)`. Sous Windows, version sans `openat` qui résout le chemin dans la racine du projet, refuse tout composant qui est un lien symbolique ou un point de jonction (`symlink_metadata` + `FILE_ATTRIBUTE_REPARSE_POINT`), puis lit et écrit avec `std::fs`. Même API publique, mêmes messages d'erreur.
- `native_policy.rs` : identité de fichier via `same_file::Handle` au lieu de `dev()`/`ino()` ; nombre de liens via `MetadataExt::nlink` sous Unix et `GetFileInformationByHandle.nNumberOfLinks` sous Windows, dans `fondation_platform::fs_identity::{same_file, link_count}` (ajouter ce module au crate de Task 1).
- `policy.rs` : test d'exécutable sous Windows = extension dans `PATHEXT`.
- Helper Computer (`computer/*`, `helper_launcher.rs`) et iMessage (`channels/imessage.rs`) : `#[cfg(unix)]`. Sous Windows, `helper_client_from_env` renvoie `None` et le canal iMessage n'est pas proposé.

- [ ] **Step 1:** Tests Windows : `write_preserves_crlf`, `write_readonly_reports_error`, `write_through_junction_is_refused`, `shell_tool_runs_powershell` (`Write-Output ok`), `shell_tool_timeout_kills_tree`, `policy_exe_detected_by_pathext`.
- [ ] **Step 2:** `cargo test -p fondation-bots` sur fondev-win : FAIL (compilation). **Step 3:** porter. **Step 4:** PASS sur fondev-win, et `cargo test -p fondation-bots` PASS sur fondev-linux. **Step 5:** Commit.

### Task 4: `fondation-pty` sous ConPTY

**Files:**
- Modify: `crates/fondation-pty/src/lib.rs`

**Interfaces:**
- `process_group_leader()` et le module `sig` restent sous `cfg(unix)`. Sous Windows, le statut du terminal lit seulement `try_wait` du child, et l'arrêt passe par `ProcessTree` (Task 2) via le PID du child.
- Shell par défaut sous Windows : `%COMSPEC%` si `FONDATION_PTY_SHELL` n'est pas défini, sinon `powershell.exe`. Préférer `pwsh.exe` s'il est dans le `PATH`.

- [ ] **Step 1:** Tests Windows : `pty_echo_roundtrip` (écrire `echo hi`, lire `hi`), `pty_resize_ok`, `pty_kill_ends_session`.
- [ ] **Step 2:** FAIL. **Step 3:** implémenter. **Step 4:** PASS sur fondev-win et fondev-linux. **Step 5:** Commit.

### Task 5: Fichiers secrets et liens partout ailleurs

**Files:**
- Modify (remplacer les helpers locaux par `fondation_platform::secret_file`) :
  - `crates/fondation-remote/src/{accounts/api.rs, accounts/mcp_copy.rs, cloud_relay.rs, device_connectors.rs, guest_share.rs, health/mod.rs, mcp_oauth.rs, schedule_options/webhook_auth.rs, secret_providers/env_values.rs}`
  - `crates/fondation-runtime/src/{server/local_guard.rs, server/local_guard/client_tokens.rs, server/panic_guard/store.rs, server/presence.rs, thread/secret_requests.rs}`
  - `crates/fondation-store/src/migrations/backup.rs`, `crates/fondation-ext-jumpspace/src/settings.rs`, `crates/fondation-update/src/bin/fondation-release.rs`
- Modify: `crates/fondation-remote/src/accounts/sharing.rs` (liens symboliques : `std::os::unix::fs::symlink` sous Unix ; sous Windows, point de jonction pour un dossier et copie pour un fichier, via `fondation_platform::fs_link::link_or_copy(src, dst) -> io::Result<LinkKind>`)

**Interfaces:**
- Consumes: `secret_file::*` (Task 1).
- Produces: `fondation_platform::fs_link::{link_or_copy(src: &Path, dst: &Path) -> io::Result<LinkKind>, enum LinkKind { Symlink, Junction, Copy }}`.
- Comportement Unix inchangé, octet pour octet (modes et noms de fichiers).

- [ ] **Step 1:** Tests : `api_token_is_private` (runtime, Windows : `is_private`), `client_tokens_private_after_save`, `link_or_copy_dir_makes_junction_windows`, `link_or_copy_unix_symlink`.
- [ ] **Step 2:** FAIL. **Step 3:** remplacer chaque helper. **Step 4:** `cargo test -p fondation-runtime -p fondation-store -p fondation-update` PASS sur les deux VM ; `cargo check -p fondation-remote` sur fondev-win n'a plus d'erreur liée aux permissions. **Step 5:** Commit.

### Task 6: Fonctions Mac seules, routes `501` et capacités

**Files:**
- Modify: `crates/fondation-remote/src/lib.rs` (`build_router`, autour de :1290-1622), `devices.rs`, `agent_devices.rs`, `sim_stream.rs`, `device_hosts.rs`, `host_app.rs`, `apple_mail*.rs`, `resource_telemetry*.rs`, `assembly.rs`, `bots_glue.rs`, `settings_extras.rs`, `restart_resume.rs`, `Cargo.toml` (`fondation-ext-jumpspace` sous `[target.'cfg(unix)'.dependencies]`)
- Modify: `crates/fondation-runtime/src/core.rs` (`descriptor()`, :268), `crates/fondation-store/src/lib.rs` (:2949)
- Create: `crates/fondation-remote/src/unsupported.rs`

**Interfaces:**
- Produces: `fn unsupported_router(feature: &'static str, paths: &[&'static str]) -> Router` qui répond `501` avec le corps des Global Constraints, pour toutes les méthodes.
- Sous `cfg(not(unix))` : simulateurs (`/api/devices*`, routes de `agent_devices_router`, `sim_stream`), bureau à distance (`/api/desktop/*`), Apple Mail, app hôte, `POST /mcp/computer/{thread_id}` sont servis par `unsupported_router`. Noms de feature : `simulators`, `remote_desktop`, `apple_mail`, `host_app`, `computer_use`.
- `EnvironmentDescriptor.os` : `std::env::consts::OS`. `capabilities` : retirer sous Windows les capacités ci-dessus (garder les noms déjà utilisés par les clients ; s'il n'y en a pas pour une fonction, utiliser le nom de feature).
- `settings_extras.rs` et `host_app.rs` : `fondation_platform::process::signal_pid` au lieu de `libc::kill` ; `reexec_self` et `arm_reopen_after_quit` sous `cfg(unix)`, et sous Windows le redémarrage relance l'exe puis sort.
- `restart_resume.rs` : signaux Unix sous `cfg(unix)`, `ctrl_c` seul sous Windows.

- [ ] **Step 1:** Tests : `unsupported_routes_return_501_json` (fondation-remote, s'exécute partout en appelant `unsupported_router` directement), `descriptor_os_matches_build`, `windows_descriptor_has_no_simulators` (cfg windows).
- [ ] **Step 2:** FAIL. **Step 3:** implémenter. **Step 4:** `cargo test -p fondation-remote` PASS sur fondev-linux ; `cargo check -p fondation-remote` PASS sur fondev-win. **Step 5:** Commit.

### Task 7: `fondationd` : verrou, logs, PATH, service au logon

**Files:**
- Modify: `crates/fondationd/src/{main.rs, data_dir_lock.rs, log_rotation.rs, login_path.rs}`, `crates/fondationd/Cargo.toml` (`libc` sous `cfg(unix)`)
- Create: `crates/fondation-platform/src/service.rs`

**Interfaces:**
- `data_dir_lock.rs` : `File::try_lock` (déjà portable) reste le verrou ; `set_posix_write_lock` et l'identité `dev`/`ino` restent sous `cfg(unix)` (le verrou POSIX ne sert qu'au helper iMessage). Sous Windows, identité via `fs_identity::same_file`.
- `log_rotation.rs` : `rotate_streams` reste Unix. Sous Windows, `start` lance la rotation par fichier (`rotate_file`) sur `logs_dir()` avec rouverture des fichiers de log par le subscriber tracing (`tracing_appender::rolling::never` sur un writer rouvrable), pas de `dup2`.
- `login_path.rs` : Unix inchangé. Windows : `enrich_process_path` ajoute `%APPDATA%\npm`, `%LOCALAPPDATA%\Programs\claude`, `%USERPROFILE%\.local\bin` et le `PATH` utilisateur lu dans `HKCU\Environment`, sans doublons (`merge_paths` avec `;`).
- `main.rs` : `default_data_dir` délègue à `fondation_platform::paths::default_data_dir()` (même valeur Unix) ; `user_data_dirs` sans `Library` sous Windows.
- Produces: `fondation_platform::service::{install(spec: &ServiceSpec) -> io::Result<()>, uninstall() -> io::Result<()>, status() -> io::Result<ServiceStatus>}` avec `ServiceSpec { exe: PathBuf, args: Vec<String>, data_dir: PathBuf }` et `enum ServiceStatus { NotInstalled, Installed { running: bool } }`. macOS : code launchd actuel déplacé tel quel (`~/Library/LaunchAgents/com.ultra.fondationd.plist`). Windows : XML de tâche (déclencheur `LogonTrigger` pour l'utilisateur courant, `RestartOnFailure` 3 fois à 1 min, pas de limite de durée, `Hidden`), enregistré par `schtasks /Create /TN "Fondation\fondationd" /XML <fichier> /F`, puis `schtasks /Run`. Linux : `io::ErrorKind::Unsupported` (comme aujourd'hui).
- `Commands::Service { Install | Uninstall | Status }` appelle ce module.

- [ ] **Step 1:** Tests : `second_acquire_is_held` (Windows), `task_xml_quotes_paths` (exe dans `C:\Users\Jean Dupont\`), `task_xml_has_logon_trigger_and_restart`, `windows_path_enrich_adds_npm_dir_once`, `launchd_plist_unchanged` (macOS, compare au texte actuel).
- [ ] **Step 2:** FAIL. **Step 3:** implémenter. **Step 4:** `cargo build -p fondationd` et `cargo test -p fondationd` PASS sur fondev-win et fondev-linux. Sur fondev-win : `fondationd service install`, déconnexion et reconnexion de session (ou `schtasks /Run`), puis `curl http://127.0.0.1:<port>/api/shell` répond. **Step 5:** Commit.

### Task 8: Lancement des agents et shells restants

**Files:**
- Modify: `crates/fondation-remote/src/{agent_devices.rs (find_node_uncached), scm_discovery.rs, schedule_options.rs, self_update.rs, widgets/resolve.rs}`, `crates/fondation-runtime/src/thread/worktree_layout.rs`, `crates/fondation-providers/src/codex_approvals.rs`, `crates/fondation-bots/src/policy.rs` (liste de shells), `crates/fondation-browser/src/lib.rs` (`stop_browsers_on_exit_signals`)
- Modify: découverte des binaires d'agents dans `fondation-providers` (là où `claude` et `codex` sont résolus)

**Interfaces:**
- Consumes: `shell::script_command` (Task 1).
- Tous les `/bin/sh -c`, `/bin/sh -lc` et `/bin/zsh -lc` passent par `script_command`.
- Listes de shells : ajouter `powershell`, `pwsh`, `cmd` aux listes de `policy.rs` et `codex_approvals.rs`.
- Résolution de `claude`, `codex`, `node` : sous Windows, chercher `<nom>.exe` puis `<nom>.cmd` dans le `PATH` enrichi (Task 7). Un `.cmd` se lance via `cmd /C`.
- `fondation-browser` : signaux Unix sous `cfg(unix)`, `ctrl_c` sous Windows.

- [ ] **Step 1:** Tests : `resolves_claude_cmd_shim_windows`, `resolves_exe_before_cmd`, `powershell_counts_as_shell`, `worktree_layout_runs_script_windows`.
- [ ] **Step 2:** FAIL. **Step 3:** implémenter. **Step 4:** `cargo check --workspace --all-targets` PASS sur fondev-win (premier check propre de tout le workspace) et `cargo test -p fondation-providers -p fondation-runtime` PASS sur les deux VM. **Step 5:** Commit.

### Task 9: `fondation-update` sous Windows et release

**Files:**
- Modify: `crates/fondation-update/src/install.rs`, `.github/workflows/release.yml`, `scripts/release/build-daemon.sh`

**Interfaces:**
- `install_binary` sous Windows : renommer l'exe en cours en `fondationd.old.exe`, copier le nouveau à sa place, et au démarrage suivant supprimer `fondationd.old.exe` s'il existe (`fn cleanup_previous(exe_dir: &Path)` appelée tôt dans `main`). `write_executable` sans mode sous Windows.
- `build-daemon.sh windows dist` : `cargo build --release --locked -p fondationd --target x86_64-pc-windows-msvc`, sortie `dist/fondationd-x86_64-windows.zip` (contenant `fondationd.exe`).
- `release.yml` : job `daemon-windows` sur `windows-latest` (bash), artefact publié ; le job `publish` ajoute `--artifact "x86_64-windows=fondationd-x86_64-windows.zip"`. Clé de cible : `platform_target()` donne déjà `x86_64-windows`.
- `fondation-update` sait extraire le `.zip` pour la cible Windows (les autres cibles restent inchangées).

- [ ] **Step 1:** Tests : `replace_running_exe_windows` (copie d'un exe qui tourne, remplacé, `.old.exe` présent puis supprimé par `cleanup_previous`), `manifest_accepts_windows_target`, `zip_artifact_extracts_exe`.
- [ ] **Step 2:** FAIL. **Step 3:** implémenter. **Step 4:** `cargo test -p fondation-update` PASS sur les deux VM ; `bash scripts/release/build-daemon.sh windows dist` sur fondev-win produit le zip. **Step 5:** Commit.

### Task 10: CI `windows-daemon`

**Files:**
- Modify: `.github/workflows/ci.yml` (job `windows-daemon`)
- Modify: tests qui supposent Unix (chemins `/tmp`, `/bin/sh`, permissions) révélés par ce job : `#[cfg(unix)]` si le test porte sur une fonction Unix, sinon correction du test.

**Interfaces:**
- Job `windows-daemon` (windows-latest, 60 min) : checkout avec la même relance que les autres jobs, `dtolnay/rust-toolchain@stable`, `Swatinem/rust-cache@v2`, `cargo build --locked -p fondationd`, `cargo test --locked --workspace`. Ajouté à la liste des jobs requis de `meta` si cette liste existe.

- [ ] **Step 1:** Ajouter le job, pousser.
- [ ] **Step 2:** Pour chaque test en échec : reproduire sur fondev-win, corriger (pas de `#[ignore]` sans raison écrite dans le ledger).
- [ ] **Step 3:** Job vert, et tous les autres jobs verts sur le même commit.
- [ ] **Step 4:** Commit des corrections, par crate.

### Task 11: Bout en bout sur fondev-win

**Files:**
- Create: `scripts/windows/daemon-e2e.ps1`
- Create: `windows/Fondation.Core.Tests/DaemonE2ETest.cs`

**Interfaces:**
- `daemon-e2e.ps1` : construit `fondationd` (release), le lance sur un dossier de données temporaire et un port libre, obtient un lien d'appairage par `POST /api/pair/scoped`, lance `dotnet test --filter DaemonE2E` avec `FONDATION_E2E_PAIR_LINK`, approuve la demande par `/api/pair/requests/{id}/approve`, arrête le démon et vérifie qu'aucun processus enfant ne reste.
- `DaemonE2ETest` (sauté si `FONDATION_E2E_PAIR_LINK` est absent) : `pair`, `start`, `createThread` avec « Réponds juste OK », attend un élément `Assistant` non `streaming` dans `timeline`, en 5 min max.
- Prérequis sur fondev-win : Claude Code installé et connecté pour l'utilisateur `fondev` (étape restante de la Task 5 du plan des VM).

- [ ] **Step 1:** Écrire le test et le script.
- [ ] **Step 2:** Lancer `scripts/windows/daemon-e2e.ps1` sur fondev-win : PASS.
- [ ] **Step 3:** Mesurer l'effet de Defender (durée du test avec et sans exclusion du dossier de données) et l'écrire dans `docs/windows-daemon.md` avec les exclusions conseillées et la commande `fondationd service install`.
- [ ] **Step 4:** Commit.

## Departures (écarts au plan et au spec)

Ce que la branche fait autrement que ce plan ou que le spec, et pourquoi.

**Écarts au spec**

- **Pas de module `ipc`** et **`cfg` au lieu d'une feature `macos-extras`** : voir « Écarts au spec » au début de ce plan.
- **Le verrou du dossier de données n'est pas dans `fondation-platform`** : il reste dans `crates/fondationd/src/data_dir_lock.rs`, et utilise `File::try_lock` sous Windows. Sous Unix, le verrou POSIX ne change pas.
- **Pas de dossier `cache`** : rien n'en a besoin. Les données et les journaux sont dans `%LOCALAPPDATA%\Fondation`. Les dossiers des bots, des modèles de dictée et des fils sans projet restent dans `%USERPROFILE%\.fondation`, comme sur Mac et Linux.

**Décisions prises en route**

- **Lanceur.** La tâche planifiée ne lance pas `fondationd.exe` mais `fondationd-launcher.exe`, un petit programme posé à côté : pas de fenêtre, les erreurs dans `fondationd.err.log`, une relance après un arrêt imprévu, et tout ce que le démon a lancé s'arrête avec lui. C'est le rôle de launchd sur Mac.
- **Codes de sortie.** Le lanceur s'arrête sur 0, sur 75 (dossier de données déjà pris, après deux nouveaux essais) et sur 77 (d'autres comptes peuvent écrire dans le dossier de données). 76 demande une relance immédiate : un démon qui se relancerait lui-même mourrait avec le lanceur.
- **Mise à jour.** Les deux programmes sont remplacés et remis comme un tout. Un programme manquant après une mise à jour interrompue est remis en place par l'autre.
- **Zip.** `fondationd-x86_64-pc-windows-msvc.zip`, le nom du spec, et non `fondationd-x86_64-windows.zip`. Il contient les deux programmes, `LICENSE`, `NOTICE` et `README.md`. La clé du manifeste reste `x86_64-windows`.
- **Runtime C statique** dans les programmes publiés : un Windows 10 neuf peut ne pas avoir `vcruntime140.dll`. `build-daemon.sh` le vérifie. Pas de signature Authenticode pour l'instant.
- **Serveur MCP des bots.** `/mcp/computer/{thread_id}` reste servi sous Windows, sans ses outils de contrôle de l'ordinateur : les outils d'équipe passent par lui. Les autres fonctions du Mac répondent `501`, comme prévu.
- **Tests.** Le test de bout en bout part du zip publié et passe par le lanceur, avec Claude Code installé en natif puis par npm. Il couvre aussi une carte d'approbation acceptée puis refusée, un tour arrêté et un démon tué. Il se lance à la main. En CI, le job Windows construit le zip et essaie Ctrl+C dans un terminal du démon lancé par le lanceur, et un job Linux passe tous les tests Rust. Un test qui ne trouve pas ce que les machines de CI ont (un navigateur, par exemple) y échoue au lieu d'être sauté.
