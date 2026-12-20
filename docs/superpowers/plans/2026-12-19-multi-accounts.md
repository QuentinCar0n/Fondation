# Multi-account Claude and Codex Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run several Claude and several Codex accounts side by side, each in its own config folder under `<data_dir>/accounts/<id>/`, sharing the main folder's items through links, chosen per new thread, with a Settings choice for what happens when an account reaches its limit.

**Architecture:** One account is one row in a new store table `accounts` plus one provider instance whose args carry `CLAUDE_CONFIG_DIR=<dir>` or `CODEX_HOME=<dir>` (the Claude part exists today; Codex gets the same). A new `fondation-remote::accounts` module owns the folder layout, the links, the MCP copy, the HTTP API and the limit policy. Resuming a limited thread on another account is a new orchestrator command, `ContinueWithAccount`, which reuses the `SendTurn` provider-switch path and keeps the provider session when both accounts share the history folder.

**Tech Stack:** Rust (axum, rusqlite, tokio), SwiftUI (FondationKit, Mac and iOS apps), Node E2E bench (`scripts/e2e-user`).

**Spec:** `docs/superpowers/specs/2026-12-18-multi-accounts-design.md` (approved by the maintainer). Read it before any task.

## Global Constraints

- Work in the main checkout on `feat/bots`. Never `git worktree`, never `git stash`, never push.
- Stage files by name (`git add <paths>`), never `git add -A`. Several agents may share the checkout: commit only the files of your task.
- Every commit builds on its own (`scripts/install-hooks.sh` once per clone). Source files stay under 1500 lines; files already over it may not grow (`scripts/check-file-size.sh`). Headroom today: `crates/fondation-remote/src/usage_limits.rs` 0 lines, `crates/fondation-protocol/src/lib.rs` 17, `crates/fondation-orchestrator/src/lib.rs` 80, `crates/fondation-store/src/lib.rs` 70. New code goes in new files.
- Run `cargo fmt --all` and `cargo clippy -p <crate> --all-targets` on the Rust you touch.
- Logs: `tracing` events in snake_case, never a path to a credential, never a token, never an email.
- User-facing text: English, short, no third-party product names. Never the em dash character.
- Commit messages: `Area: imperative sentence`, no attribution line of any kind.
- Account ids: `acc_<uuid v7 simple>`. The account's provider instance uses the same string as `instance_id`.
- Account folder mode `0700`. Credentials (`.credentials.json`, `auth.json`, Keychain entries, MCP OAuth tokens) are never linked, copied, read or logged by the accounts code.
- The main folders (`~/.claude`, `~/.claude.json`, `$CODEX_HOME` or `~/.codex`) are never moved, rewritten or deleted. The only writes allowed there: creating a missing shared item (empty folder, empty `CLAUDE.md` / `AGENTS.md` / `config.toml`, `{}` for `settings.json`).
- Server setting `account_limit_action`: `offer` (default), `switch`, `wait`.
- Safety values: one automatic switch per thread per hour; a limited account is skipped until its reset time, or for one hour when the provider gives none.
- Color palette for new accounts, first unused for that provider wins: `#3b82f6`, `#22c55e`, `#f59e0b`, `#ef4444`, `#a855f7`, `#14b8a6`, `#ec4899`, `#64748b`.

## Decisions taken while reading the code

These follow from code facts the spec did not know. Each is flagged again under "Open questions" at the end.

1. **Claude MCP servers live in `.claude.json`, not in `settings.json`.** With `CLAUDE_CONFIG_DIR` set, Claude reads `<dir>/.claude.json`; the main one is `~/.claude.json` (see `claude_json()` in `usage_limits.rs`). That file also holds the account identity (`oauthAccount`), so it is never linked. For Claude, "MCP servers" is always the one-way copy of the `mcpServers` key, whatever "Settings and hooks" says.
2. **Codex usage limits list instances, not only `~/.fondation/codex-accounts.json`.** Writing that file from a daemon with another data dir (the E2E bench) would touch the user's real home. The limits reader adds every Codex instance with a `CODEX_HOME` argument instead; the profiles file stays readable.
3. **Sign in opens Terminal on the Mac.** `POST /api/accounts/{id}/login` returns the exact command (env quoted); the Mac runs it with `SettingsShell.runInTerminal`, the path today's provider rows use. The CLIs' login flows are interactive.
4. **Codex `usage_limit` failures pause the thread.** Today the Codex adapter reports `TurnFailed { code: "usage_limit" }`, so a Codex thread never reaches "Limited". It now sends `ProviderEvent::UsageLimited` with a reset one hour ahead.
5. **Existing extra accounts stay as they are.** Instances seeded by the settings import (`claude-augura` on `~/.claude-augura`) or added by hand appear in the list as `external` accounts: usable, renamable, deletable (instance only), but their folder and sharing are never managed.
6. **The per-turn account record already exists**: `usage_ledger.provider_instance_id` per turn and `provider_instance_id` on error rows. No new column.
7. **Account deletion runs the provider logout first** (best effort, `provider_sign_out::sign_out_command`), so the Claude Keychain entry of the deleted folder does not linger.

## Review Focus

1. **A path with spaces or an odd data dir.** `ProviderRecipes.withInstanceEnv` only accepts `KEY=\S*`. The login command built by the daemon quotes values; Task 12 tests a data dir with a space.
2. **The main folder lacks an item, or holds a real file where the account should link.** Creating `settings.json` empty would break Claude: it must be `{}`. Task 6 tests both.
3. **Deleting an account whose folder contains links.** Removal must unlink first and never follow a link into `~/.claude`. Task 12 asserts every main file is byte-identical after a delete.
4. **Limit reported with no reset time (`reset_at_ms == 0`).** `resume_due` would resume at once and loop. Tasks 3 and 14 use now + 1 h.
5. **A thread on a deleted account.** The picker and header must show "Deleted account", and a send must give the existing readable "missing provider" error. Tasks 16, 17 and 18 cover it.

---

## Parallel groups

| Group | Tasks | Starts after |
|---|---|---|
| A | 1, 2, 3 | nothing |
| B | 4, 5, 6, 7, 8, 9, 10 | 1 (9 also needs 2) |
| C | 11 | 2, 5, 6, 7 |
| D | 12, 13, 14 | 11 (14 also needs 4, 8) |
| E | 15, 16, 17 | 10 (run against a daemon with 12 and 14 for manual checks) |
| F | 18 | 12, 14, 16, 17 |

Tasks of one group touch disjoint files. Task 1 creates every new module file of `fondation-remote::accounts` empty so that group B tasks never edit the same file.

---

### Task 1: Shared types, settings field, module skeleton

**Files:**
- Create: `crates/fondation-protocol/src/accounts.rs`
- Modify: `crates/fondation-protocol/src/lib.rs` (module line, re-export, `ServerSettings.account_limit_action` and its `Default`)
- Modify: `crates/fondation-protocol/src/settings_patch.rs` (only if `with_patch` lists keys explicitly)
- Create: `crates/fondation-remote/src/accounts.rs` (module root, doc comment, `pub mod api; pub mod continue_with; pub mod limit_policy; pub mod mcp_copy; pub mod paths; pub mod sharing; pub mod watch;`)
- Create: `crates/fondation-remote/src/accounts/{limit_policy,mcp_copy,sharing}.rs` (one doc comment line each)
- Create: `crates/fondation-remote/src/accounts/api.rs` and `continue_with.rs`, each with a doc comment and `pub fn router() -> Router<Arc<FondationRuntime>> { Router::new() }`
- Create: `crates/fondation-remote/src/accounts/watch.rs` with a doc comment and `pub fn spawn(_rt: Arc<FondationRuntime>) {}`
- Create: `crates/fondation-remote/src/accounts/paths.rs`
- Modify: `crates/fondation-remote/src/lib.rs` (`pub mod accounts;`)

**Interfaces:**
- Produces (protocol):
  - `enum AccountLimitAction { Offer, Switch, Wait }`, serde `snake_case`, `Default = Offer`.
  - `enum SharedItem { Instructions, Memory, Mcp, Skills, Settings }`, serde `snake_case`, `SharedItem::ALL: [SharedItem; 5]`.
  - `enum AccountKind { Main, Managed, External }`, serde `snake_case`.
  - `ServerSettings.account_limit_action: AccountLimitAction` with `#[serde(default)]`.
- Produces (remote): `pub struct AccountPaths { pub data_dir: PathBuf, pub home: PathBuf, pub codex_home: Option<PathBuf> }` with
  - `fn from_env(data_dir: &Path) -> AccountPaths` (`HOME`, `CODEX_HOME`),
  - `fn accounts_root(&self) -> PathBuf` = `<data_dir>/accounts`,
  - `fn account_dir(&self, id: &str) -> PathBuf`,
  - `fn main_dir(&self, provider: &str) -> PathBuf`: `claude` gives `<home>/.claude`, `codex` gives `codex_home` or `<home>/.codex`, `replay` gives `<data_dir>/replay-main` (bench only),
  - `fn main_claude_json(&self) -> PathBuf` = `<home>/.claude.json`,
  - `fn is_managed_dir(&self, dir: &Path) -> bool`: true only for a direct child of `accounts_root()` whose name starts with `acc_` (no `..`, compared after joining, never by canonicalizing through links).

- [ ] **Step 1: Write the failing tests**

In `crates/fondation-protocol/src/accounts.rs`:
```rust
#[test]
fn settings_without_the_key_default_to_offer() {
    let s: ServerSettings = serde_json::from_str("{}").unwrap();
    assert_eq!(s.account_limit_action, AccountLimitAction::Offer);
    let s: ServerSettings = serde_json::from_value(json!({"account_limit_action": "switch"})).unwrap();
    assert_eq!(s.account_limit_action, AccountLimitAction::Switch);
    assert_eq!(serde_json::to_value(SharedItem::Mcp).unwrap(), json!("mcp"));
}
```
In `crates/fondation-remote/src/accounts/paths.rs`:
```rust
#[test]
fn managed_dirs_are_direct_acc_children_only() {
    let p = AccountPaths { data_dir: "/d".into(), home: "/h".into(), codex_home: None };
    assert!(p.is_managed_dir(Path::new("/d/accounts/acc_1")));
    assert!(!p.is_managed_dir(Path::new("/d/accounts/acc_1/x")));
    assert!(!p.is_managed_dir(Path::new("/d/accounts/../x")));
    assert!(!p.is_managed_dir(Path::new("/h/.claude")));
    assert_eq!(p.main_dir("codex"), PathBuf::from("/h/.codex"));
    assert_eq!(p.main_dir("replay"), PathBuf::from("/d/replay-main"));
}
```
Also add `account_limit_action` to the settings patch test in `settings_patch.rs`: a patch `{"account_limit_action":"wait"}` keeps every other key.

- [ ] **Step 2: Run them, expect compile failures**

Run: `cargo test -p fondation-protocol accounts && cargo test -p fondation-remote accounts::paths`
Expected: FAIL, `AccountLimitAction` and `AccountPaths` not found.

- [ ] **Step 3: Implement the types, the field and `AccountPaths`**

Keep `lib.rs` growth under 17 lines: the enums live in `accounts.rs`, `lib.rs` gets `mod accounts; pub use accounts::*;`, the field, and one line in `Default`.

- [ ] **Step 4: Run tests and checks**

Run: `cargo test -p fondation-protocol && cargo test -p fondation-remote accounts:: && scripts/check-file-size.sh`
Expected: PASS, no file over its baseline.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-protocol/src/accounts.rs crates/fondation-protocol/src/lib.rs crates/fondation-protocol/src/settings_patch.rs crates/fondation-remote/src/accounts.rs crates/fondation-remote/src/accounts crates/fondation-remote/src/lib.rs
git commit -m "Accounts: shared types, limit setting and module skeleton"
```

---

### Task 2: Codex adapter honors `CODEX_HOME`

**Files:**
- Modify: `crates/fondation-providers/src/codex.rs` (field `codex_home: Option<PathBuf>`, builder, env on the three `Command::new(exe(&self.binary))` sites at lines 57, 101, 572, `subscription_sharing`)
- Modify: `crates/fondation-providers/src/registry.rs` (`register_from_config` for `"codex"`, display `config_dir` for Codex)
- Modify: `crates/fondation-providers/src/lib.rs` (export `codex_home_from_args`)
- Test: `crates/fondation-providers/tests/codex_home_env.rs`

**Interfaces:**
- Produces: `pub fn codex_home_from_args(args: &[String]) -> Option<PathBuf>` (same rules as `claude_config_dir_from_args`: `CODEX_HOME=<path>`, `~/` expanded, empty ignored).
- Produces: `CodexAppServerAdapter::with_home_from_args(self, args: &[String]) -> Self`.
- Produces: `ProviderInstanceStatus.config_dir` is `Some(<CODEX_HOME>)` or `Some("~/.codex")` for Codex instances.

- [ ] **Step 1: Write the failing test**

`codex_home_env.rs` uses a fake `codex` script (copy the recording pattern from `tests/model_routing_args.rs`) that writes `os.environ.get("CODEX_HOME")` to a file and answers `app-server` with a completed turn.
```rust
#[tokio::test]
async fn codex_account_runs_with_its_home() {
    // adapter built through the registry from a config with args ["CODEX_HOME=<tmp>/acct"]
    // run one turn, then:
    assert_eq!(recorded_env("CODEX_HOME"), Some(format!("{tmp}/acct")));
}
#[tokio::test]
async fn default_codex_instance_sets_no_home() {
    assert_eq!(recorded_env("CODEX_HOME"), None);
}
#[test]
fn codex_home_from_args_expands_and_ignores_empty() {
    assert_eq!(codex_home_from_args(&["CODEX_HOME=".into()]), None);
    assert!(codex_home_from_args(&["CODEX_HOME=~/.codex-work".into()]).unwrap().ends_with(".codex-work"));
}
```

- [ ] **Step 2: Run it**

Run: `cargo test -p fondation-providers --test codex_home_env`
Expected: FAIL, `codex_home_from_args` not found.

- [ ] **Step 3: Implement**

Set `CODEX_HOME` only when configured (the default instance keeps today's inherited behavior). `req.env` is applied after it, as for Claude. `subscription_sharing` reads `auth.json` under the instance's home when set. Keep `codex.rs` under 1500 lines.

- [ ] **Step 4: Run the provider tests**

Run: `cargo test -p fondation-providers`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-providers/src/codex.rs crates/fondation-providers/src/registry.rs crates/fondation-providers/src/lib.rs crates/fondation-providers/tests/codex_home_env.rs
git commit -m "Codex: an instance runs with its own CODEX_HOME"
```

---

### Task 3: A Codex usage limit pauses the thread

**Files:**
- Modify: `crates/fondation-providers/src/codex.rs` (`run_turn`, where `end.failure` becomes `TurnFailed`, around line 498)
- Test: `crates/fondation-providers/tests/codex_failures_and_handoff.rs`

**Interfaces:**
- Produces: a Codex failure with `code == "usage_limit"` sends `ProviderEvent::UsageLimited { thread_id, run_id, reset_at_ms }` instead of `TurnFailed`. `reset_at_ms` = now + 3_600_000.

- [ ] **Step 1: Write the failing test**

```rust
#[tokio::test]
async fn usage_limit_exceeded_pauses_instead_of_failing() {
    // fake codex answers turn/completed status "failed", error.codexErrorInfo "usageLimitExceeded"
    let events = run_fake_turn(...).await;
    let limited = events.iter().find_map(|e| match e {
        ProviderEvent::UsageLimited { reset_at_ms, .. } => Some(*reset_at_ms), _ => None });
    let now = now_ms();
    assert!(limited.unwrap() > now + 3_500_000 && limited.unwrap() <= now + 3_600_000);
    assert!(!events.iter().any(|e| matches!(e, ProviderEvent::TurnFailed { .. })));
}
```

- [ ] **Step 2: Run it**

Run: `cargo test -p fondation-providers --test codex_failures_and_handoff usage_limit_exceeded`
Expected: FAIL, a `TurnFailed` with code `usage_limit` is sent.

- [ ] **Step 3: Implement the mapping in `run_turn`**

- [ ] **Step 4: Run the file**

Run: `cargo test -p fondation-providers --test codex_failures_and_handoff`
Expected: PASS (update any older assertion that expected `TurnFailed` for `usageLimitExceeded`).

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-providers/src/codex.rs crates/fondation-providers/tests/codex_failures_and_handoff.rs
git commit -m "Codex: a usage limit pauses the thread until its reset"
```

---

### Task 4: Orchestrator command `ContinueWithAccount`

**Files:**
- Modify: `crates/fondation-protocol/src/lib.rs` (variant in `OrchestrationCommand`)
- Create: `crates/fondation-orchestrator/src/account_switch.rs`
- Modify: `crates/fondation-orchestrator/src/lib.rs` (one `mod` line and one match arm delegating to `account_switch::decide_continue_with`)
- Modify: `crates/fondation-orchestrator/src/error.rs` (`NotLimited`)
- Modify: `crates/fondation-remote/src/connection_scopes.rs` (scope `OrchestrationOperate`, like `SendTurn`)
- Modify: any other exhaustive `match` on `OrchestrationCommand` the compiler lists (for example `thread_bulk.rs`)

**Interfaces:**
- Produces:
```rust
ContinueWithAccount {
    thread_id: String,
    run_id: String,
    provider_instance_id: String,
    /// Both accounts share the history folder: the provider session is kept.
    keep_session: bool,
    /// Line shown in the thread, for example "Continued with Work (Main reached its limit)".
    note: String,
}
```
- Produces: `OrchestratorError::NotLimited` ("This thread is not paused on a usage limit.").
- Behavior: refused unless the thread is `RunState::PausedUsageLimit`. Otherwise the decision equals `decide(SendTurn { text: "Continue", provider_instance_id: Some(new), .. })` with these changes: a `TurnItemKind::SystemNotice { level: "info", message: note }` item is added; when `keep_session`, the `ContextHandoffCreated` event and the `Handoff` item are dropped, the thread keeps its `provider_session_id`, and the `StartProviderTurn` effect carries that session id and `handoff_context: None`. Same instance as the thread's: `NotLimited` is not the error, the command behaves like a plain resume.

- [ ] **Step 1: Write the failing tests in `account_switch.rs`**

Use `crate::tests::base_state()` (line 2830 of `lib.rs`) and a helper that pauses `t1`.
```rust
#[test]
fn continue_with_keeps_the_session_when_history_is_shared() {
    let s = paused_with_session("sess-1");
    let d = decide(&s, cmd("acc_b", true, "Continued with B (Main reached its limit)"), 10).unwrap();
    assert!(d.effects.iter().any(|e| matches!(e, OutboxEffect::StartProviderTurn {
        provider_instance_id, provider_session_id: Some(sid), handoff_context: None, .. }
        if provider_instance_id == "acc_b" && sid == "sess-1")));
    assert!(!d.events.iter().any(|e| matches!(e, DomainEvent::ContextHandoffCreated { .. })));
    assert!(notice(&d) == Some("Continued with B (Main reached its limit)".into()));
}
#[test]
fn continue_with_starts_fresh_with_the_handoff_when_history_is_not_shared() {
    // provider_session_id: None, handoff_context: Some(_), a Handoff item, and the notice
}
#[test]
fn continue_with_is_refused_unless_paused_on_a_limit() {
    assert_eq!(decide(&base_state(), cmd("acc_b", true, "x"), 10).unwrap_err(), OrchestratorError::NotLimited);
}
```
Add one round-trip in `crates/fondation-protocol/src/compat_tests.rs` for the new variant (JSON and msgpack, as the other variants).

- [ ] **Step 2: Run them**

Run: `cargo test -p fondation-orchestrator account_switch && cargo test -p fondation-protocol compat`
Expected: FAIL, variant missing.

- [ ] **Step 3: Implement `pub(crate) fn decide_continue_with(state: &OrchestratorState, cmd fields..., now_ms: i64) -> Result<Decision, OrchestratorError>`**

- [ ] **Step 4: Run the workspace tests that match on commands**

Run: `cargo test -p fondation-orchestrator && cargo test -p fondation-protocol && cargo test -p fondation-remote connection_scopes && scripts/check-file-size.sh`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-protocol/src/lib.rs crates/fondation-protocol/src/compat_tests.rs crates/fondation-orchestrator/src crates/fondation-remote/src/connection_scopes.rs
git commit -m "Orchestrator: continue a limited thread on another account"
```
(Add any other file the compiler made you touch, by name.)

---

### Task 5: Store table `accounts` (migration 3)

**Files:**
- Create: `crates/fondation-store/src/accounts.rs`
- Modify: `crates/fondation-store/src/migrations.rs` (`v3_accounts`, appended to `MIGRATIONS`)
- Modify: `crates/fondation-store/src/lib.rs` (`mod accounts; pub use accounts::AccountRow;`)
- Test: `crates/fondation-store/tests/schema_upgrade.rs` (version 3 reached from version 2)

**Interfaces:**
- Produces:
```rust
pub struct AccountRow {
    pub id: String, pub provider: String, pub label: String, pub color: Option<String>,
    pub config_dir: String, pub shared: Vec<SharedItem>, pub instance_id: String,
    pub created_at_ms: i64, pub last_used_at_ms: Option<i64>,
}
impl FondationStore {
    pub fn list_accounts(&self) -> Result<Vec<AccountRow>, StoreError>;      // created_at ASC
    pub fn get_account(&self, id: &str) -> Result<Option<AccountRow>, StoreError>;
    pub fn upsert_account(&self, row: &AccountRow) -> Result<(), StoreError>;
    pub fn delete_account(&self, id: &str) -> Result<bool, StoreError>;
    pub fn touch_account_instance(&self, instance_id: &str, now_ms: i64) -> Result<(), StoreError>;
}
```
- Table: `accounts(id TEXT PRIMARY KEY, provider TEXT NOT NULL, label TEXT NOT NULL, color TEXT, config_dir TEXT NOT NULL, shared_json TEXT NOT NULL, instance_id TEXT NOT NULL UNIQUE, created_at INTEGER NOT NULL, last_used_at INTEGER)`.
- Main accounts are never stored (Task 11 synthesizes them), so "Main cannot be deleted" is enforced by the API.

- [ ] **Step 1: Write the failing tests**

```rust
#[test]
fn account_rows_round_trip_and_delete() {
    let (store, _dir) = temp_store();
    let row = sample("acc_1", vec![SharedItem::Memory, SharedItem::Mcp]);
    store.upsert_account(&row).unwrap();
    assert_eq!(store.get_account("acc_1").unwrap(), Some(row.clone()));
    store.touch_account_instance("acc_1", 99).unwrap();
    assert_eq!(store.get_account("acc_1").unwrap().unwrap().last_used_at_ms, Some(99));
    assert!(store.delete_account("acc_1").unwrap());
    assert!(!store.delete_account("acc_1").unwrap());
}
```
In `schema_upgrade.rs`: a version 2 fixture opens at `SCHEMA_VERSION == 3` with an empty `accounts` table and every other row intact.

- [ ] **Step 2: Run them**

Run: `cargo test -p fondation-store accounts && cargo test -p fondation-store --test schema_upgrade`
Expected: FAIL.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run the store tests**

Run: `cargo test -p fondation-store && scripts/check-file-size.sh`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-store/src/accounts.rs crates/fondation-store/src/migrations.rs crates/fondation-store/src/lib.rs crates/fondation-store/tests/schema_upgrade.rs
git commit -m "Store: accounts table (schema version 3)"
```

---

### Task 6: Sharing engine (links, unshare, reshare, health check)

**Files:**
- Modify: `crates/fondation-remote/src/accounts/sharing.rs`

**Interfaces:**
- Consumes: `SharedItem` (Task 1).
- Produces:
```rust
pub enum Entry { Dir(&'static str), File { name: &'static str, empty: &'static str } }
impl Entry { pub fn name(&self) -> &'static str; }
/// Linked entries of an item. Claude and replay: Instructions [CLAUDE.md], Memory [projects/],
/// Skills [skills/, agents/, commands/, plugins/], Settings [settings.json ("{}"), hooks/], Mcp [].
/// Codex: Instructions [AGENTS.md], Memory [sessions/, archived_sessions/], Skills [prompts/],
/// Settings [config.toml], Mcp [].
pub fn entries(provider: &str, item: SharedItem) -> &'static [Entry];
pub struct Problem { pub item: SharedItem, pub path: String, pub issue: &'static str } // "real_file_kept" | "relinked"
pub fn link_item(main: &Path, account: &Path, provider: &str, item: SharedItem) -> io::Result<Vec<Problem>>;
pub fn unshare_item(account: &Path, provider: &str, item: SharedItem) -> io::Result<()>;
pub fn reshare_item(main: &Path, account: &Path, provider: &str, item: SharedItem, confirmed: bool) -> Result<(), ReshareError>; // ReshareError::NeedsConfirmation | Io
pub fn health_check(main: &Path, account: &Path, provider: &str, shared: &[SharedItem]) -> io::Result<Vec<Problem>>;
```
- Rules: a missing main entry is created (`Dir`: empty folder, `File`: the `empty` content). An account entry that is already a correct link is left alone. A real file or folder where a link should be is kept and reported (`real_file_kept`), never deleted. A broken or wrong link is replaced (`relinked`). Unsharing replaces the link with a recursive copy of the target's current content (symlinks inside are copied as links, never followed). Resharing over a real copy needs `confirmed == true`, then moves the copy aside to `<entry>.unshared-<ms>` inside the account folder and links. Credentials names (`.credentials.json`, `auth.json`) are never in any entry list: a unit test asserts it.

- [ ] **Step 1: Write the failing tests** (temp main and account folders)

```rust
#[test] fn link_creates_missing_main_items_with_valid_content() {
    // empty main: after link_item(Settings) main/settings.json == "{}" and account/settings.json is a link to it
}
#[test] fn unshare_makes_an_owned_copy() { /* write main/CLAUDE.md "a"; unshare; edit main to "b"; account copy still "a"; not a link */ }
#[test] fn reshare_needs_confirmation_then_links() { /* NeedsConfirmation first, then link + backup present */ }
#[test] fn health_check_repairs_broken_links_and_keeps_real_files() {
    // account/projects is a dangling link -> relinked; account/skills is a real dir -> real_file_kept, content intact
}
#[test] fn credentials_are_never_shared() {
    for p in ["claude", "codex"] { for i in SharedItem::ALL { for e in entries(p, i) {
        assert!(![".credentials.json", "auth.json", ".claude.json"].contains(&e.name()));
    }}}
}
#[test] fn main_files_are_untouched_by_unshare_and_health_check() { /* hash main tree before/after */ }
```

- [ ] **Step 2: Run them**

Run: `cargo test -p fondation-remote accounts::sharing`
Expected: FAIL.

- [ ] **Step 3: Implement with `std::os::unix::fs::symlink` and `symlink_metadata`** (never `metadata` on an account entry).

- [ ] **Step 4: Run them**

Run: `cargo test -p fondation-remote accounts::sharing`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-remote/src/accounts/sharing.rs
git commit -m "Accounts: share folders by link, unshare to a copy, repair links"
```

---

### Task 7: MCP-only copy (Claude JSON, Codex TOML sections)

**Files:**
- Modify: `crates/fondation-remote/src/accounts/mcp_copy.rs`

**Interfaces:**
- Produces:
```rust
/// Account `.claude.json` with its `mcpServers` replaced by the main file's. Other keys kept.
/// Missing account file: `{"mcpServers": ...}`. Missing main key: `mcpServers` removed.
pub fn claude_mcp(main_json: Option<&str>, account_json: Option<&str>) -> Result<String, String>;
/// Account `config.toml` with every `[mcp_servers.*]` table (and sub-tables such as
/// `[mcp_servers.x.env]`) replaced by the main file's, in main order. Other lines kept.
/// An inline `mcp_servers = {...}` in main is refused with an error (reported, nothing written).
pub fn codex_mcp(main_toml: Option<&str>, account_toml: Option<&str>) -> Result<String, String>;
pub fn write_if_changed(path: &Path, content: &str) -> io::Result<bool>; // 0600 for a new file
```
- No new crate dependency (no TOML parser in the workspace): line-based table split on headers matching `^\s*\[\s*mcp_servers(\.|\])`.

- [ ] **Step 1: Write the failing tests**

```rust
#[test] fn claude_copy_replaces_only_mcp_servers() {
    let out = claude_mcp(Some(r#"{"mcpServers":{"a":{"command":"x"}},"oauthAccount":{"e":"main"}}"#),
                         Some(r#"{"oauthAccount":{"e":"acct"},"mcpServers":{"old":{}}}"#)).unwrap();
    let v: Value = serde_json::from_str(&out).unwrap();
    assert_eq!(v["mcpServers"], json!({"a":{"command":"x"}}));
    assert_eq!(v["oauthAccount"]["e"], "acct");
}
#[test] fn codex_copy_moves_mcp_tables_and_keeps_the_rest() {
    let main = "model = \"m\"\n[mcp_servers.a]\ncommand = \"x\"\n[mcp_servers.a.env]\nK = \"v\"\n";
    let acct = "model = \"other\"\n[mcp_servers.old]\ncommand = \"y\"\n[profiles.p]\nmodel = \"z\"\n";
    let out = codex_mcp(Some(main), Some(acct)).unwrap();
    assert!(out.contains("model = \"other\"") && out.contains("[profiles.p]"));
    assert!(out.contains("[mcp_servers.a.env]") && !out.contains("mcp_servers.old"));
    assert!(!out.contains("model = \"m\""));
}
#[test] fn codex_inline_mcp_table_is_refused() { assert!(codex_mcp(Some("mcp_servers = { a = {} }"), None).is_err()); }
```

- [ ] **Step 2: Run them**

Run: `cargo test -p fondation-remote accounts::mcp_copy`
Expected: FAIL.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run them**

Run: `cargo test -p fondation-remote accounts::mcp_copy`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-remote/src/accounts/mcp_copy.rs
git commit -m "Accounts: copy MCP servers one way from the main config"
```

---

### Task 8: Limit policy (pure)

**Files:**
- Modify: `crates/fondation-remote/src/accounts/limit_policy.rs`

**Interfaces:**
- Consumes: `AccountLimitAction` (Task 1).
- Produces:
```rust
#[derive(Default, Serialize, Deserialize)]
pub struct LimitBook { /* instance_id -> { limited_until_ms, last_limited_at_ms } */ }
impl LimitBook {
    pub const NO_RESET_MS: i64 = 3_600_000;
    pub fn record(&mut self, instance: &str, reset_at_ms: i64, now_ms: i64); // reset <= now -> now + NO_RESET_MS
    pub fn limited_until(&self, instance: &str, now_ms: i64) -> Option<i64>;
}
pub struct Candidate { pub instance_id: String, pub provider: String, pub signed_in: bool, pub usage_full: bool, pub created_at_ms: i64 }
/// Same provider, not `from`, signed in, not limited, not full; ordered by least recently
/// limited (never limited first), then created_at.
pub fn candidates(book: &LimitBook, from: &str, provider: &str, all: &[Candidate], now_ms: i64) -> Vec<String>;
#[derive(Default, Serialize, Deserialize)]
pub struct SwitchGuard { /* thread_id -> last auto switch ms */ }
impl SwitchGuard {
    pub const WINDOW_MS: i64 = 3_600_000;
    pub fn allow(&self, thread_id: &str, now_ms: i64) -> bool;
    pub fn note(&mut self, thread_id: &str, now_ms: i64);
}
pub enum LimitReaction { Nothing, Offer, Switch(String) }
/// `Switch` only when the action is `Switch`, the guard allows it and a candidate exists;
/// a `Switch` setting that cannot switch falls back to `Offer`.
pub fn react(action: AccountLimitAction, guard: &SwitchGuard, thread_id: &str, cands: &[String], now_ms: i64) -> LimitReaction;
```

- [ ] **Step 1: Write the failing tests**

```rust
#[test] fn no_reset_time_means_one_hour() { let mut b = LimitBook::default(); b.record("a", 0, 1000);
    assert_eq!(b.limited_until("a", 1000), Some(1000 + 3_600_000)); assert_eq!(b.limited_until("a", 1000 + 3_600_001), None); }
#[test] fn candidates_skip_limited_signed_out_full_and_other_providers() { /* ... */ }
#[test] fn least_recently_limited_comes_first() { /* never-limited c before b limited long ago before ... */ }
#[test] fn one_automatic_switch_per_thread_per_hour() {
    let mut g = SwitchGuard::default(); g.note("t", 0);
    assert_eq!(react(AccountLimitAction::Switch, &g, "t", &["b".into()], 10), LimitReaction::Offer);
    assert_eq!(react(AccountLimitAction::Switch, &g, "t", &["b".into()], 3_600_001), LimitReaction::Switch("b".into()));
}
#[test] fn wait_never_offers() { assert_eq!(react(AccountLimitAction::Wait, &SwitchGuard::default(), "t", &["b".into()], 0), LimitReaction::Nothing); }
```

- [ ] **Step 2: Run them**

Run: `cargo test -p fondation-remote accounts::limit_policy`
Expected: FAIL.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run them**

Run: `cargo test -p fondation-remote accounts::limit_policy`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-remote/src/accounts/limit_policy.rs
git commit -m "Accounts: limit book, switch guard and limit reaction"
```

---

### Task 9: Codex accounts in the limits report

**Files:**
- Create: `crates/fondation-remote/src/usage_limit_codex_targets.rs`
- Modify: `crates/fondation-remote/src/usage_limits.rs` (replace the inline profile loop in `read_limits`, lines 1167-1180, by one call; net line count must not grow)
- Modify: `crates/fondation-remote/src/lib.rs` (`mod usage_limit_codex_targets;`)

**Interfaces:**
- Consumes: `codex_home_from_args` (Task 2).
- Produces: `pub(crate) fn codex_targets(home: &Path, configs: &[ProviderInstanceConfig], profiles: Vec<(String, String, PathBuf)>) -> Vec<(String, String, Option<PathBuf>)>`: `("codex", "Codex", None)` first, then every enabled Codex instance with `CODEX_HOME` (key = instance id, label = instance label), then profiles whose key and folder are not already listed.
- Produces: Codex cards keyed by instance id, so `apply_instance_appearance` and Task 11 match them by `instance_id`.

- [ ] **Step 1: Write the failing test** (in the new file)

```rust
#[test] fn codex_instances_with_a_home_get_their_own_card_once() {
    let cfgs = vec![codex_cfg("acc_w", "Work", Some("/x/acc_w")), codex_cfg("codex-default", "Codex", None)];
    let t = codex_targets(Path::new("/h"), &cfgs, vec![("codex-work".into(), "W".into(), "/x/acc_w".into())]);
    assert_eq!(t.iter().map(|x| x.0.as_str()).collect::<Vec<_>>(), vec!["codex", "acc_w"]);
}
```

- [ ] **Step 2: Run it**

Run: `cargo test -p fondation-remote usage_limit_codex_targets`
Expected: FAIL.

- [ ] **Step 3: Implement and call it from `read_limits`** (make `read_codex_profiles` return the tuple list it needs).

- [ ] **Step 4: Run**

Run: `cargo test -p fondation-remote usage_limit && scripts/check-file-size.sh`
Expected: PASS, `usage_limits.rs` at or below 2178 lines.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-remote/src/usage_limit_codex_targets.rs crates/fondation-remote/src/usage_limits.rs crates/fondation-remote/src/lib.rs
git commit -m "Limits: every Codex account instance gets its own card"
```

---

### Task 10: FondationKit models and API client

**Files:**
- Create: `apple/Packages/FondationKit/Sources/FondationKit/ProviderAccounts.swift` (models and pure helpers)
- Create: `apple/Packages/FondationKit/Sources/FondationKit/FondationAPI+ProviderAccounts.swift`
- Modify: `apple/Packages/FondationKit/Sources/FondationKit/Models.swift` (`ServerSettings.accountLimitAction: String?`, key `account_limit_action`, computed `limitAction` defaulting to `"offer"`)
- Modify: `apple/Packages/FondationKit/Sources/FondationKit/FondationAPI.swift` (`FondationStoreViewModel.providerAccounts: [ProviderAccount] = []`)
- Modify: `apple/Packages/FondationKit/Sources/FondationKit/AccountStore.swift` (`loadProviders()`, line 616, also refreshes `providerAccounts`; a failure keeps the old list)
- Test: `apple/Packages/FondationKit/Tests/FondationKitTests/ProviderAccountListTests.swift`

Naming: `ProviderAccount`, never `Account` (that name belongs to the Fondation account service, `AccountAPI.swift`).

**Interfaces:**
- JSON contract of one element of `GET /api/accounts` (Task 11 serves exactly this):
```json
{"id":"acc_x","provider":"claude","label":"Work","color":"#3b82f6","kind":"managed",
 "config_dir":"/Users/q/.fondation/userdata/accounts/acc_x","shared":["instructions","memory","mcp","skills","settings"],
 "instance_id":"acc_x","created_at_ms":1,"last_used_at_ms":null,"signed_in":true,"plan":"Max",
 "limited_until_ms":null,"usage":[{"id":"five_hour","label":"Session","used_percent":42.0,"window_minutes":300,"resets_at_ms":2}],
 "same_account_as":null,"problems":[{"item":"skills","path":"skills","issue":"real_file_kept"}]}
```
Main: `"kind":"main"`, `"id":"main-claude"` / `"main-codex"` / `"main-replay"`, `"label":"Main"`. External: `"kind":"external"`.
- Produces (Swift):
  - `struct ProviderAccount: Codable, Identifiable, Sendable, Equatable` mirroring the JSON, plus `struct ProviderAccountProblem`.
  - `enum ProviderAccountLookup { static func label(instanceId: String, providers: [ProviderInstanceStatus]) -> String }`: the instance label, or `"Deleted account"` when the id starts with `acc_` and no provider has it.
  - `enum ContinueOptions { static func accounts(threadInstance: String, accounts: [ProviderAccount], now: Date) -> [ProviderAccount] }`: same provider as the thread's account, not that account, signed in, not limited at `now`, sorted like the daemon (never limited first, then `created_at_ms`).
  - `ContinueOptions.showsOffers(limitAction: String) -> Bool`: false for `"wait"`, true otherwise (a `switch` setting falls back to offers after the hourly switch).
  - `enum ProviderRecipesQuoting { static func isEnvAssignment(_ s: String) -> Bool }`: `KEY=value` with `value` either `\S*` or single-quoted (`'...'`, with `'\''` escapes); the Mac `withInstanceEnv` uses it (Task 15).
  - `FondationAPI`: `listProviderAccounts(check: Bool) async throws -> [ProviderAccount]` (`GET /api/accounts?check=1` when `check`), `createProviderAccount(provider:label:color:shared:)`, `updateProviderAccount(id:label:color:shared:confirmReshare:)`, `deleteProviderAccount(id:)`, `providerAccountLoginCommand(id:) async throws -> String`, `continueThread(threadId:accountId:) async throws`. All through `DaemonClient.shared` (never `URLSession.shared`).

- [ ] **Step 1: Write the failing tests**

```swift
@Test func decodesMainManagedAndExternal() throws { /* three elements, kind and problems decoded */ }
@Test func deletedAccountLabel() {
    #expect(ProviderAccountLookup.label(instanceId: "acc_gone", providers: []) == "Deleted account")
    #expect(ProviderAccountLookup.label(instanceId: "claude-default", providers: []) == "claude-default")
}
@Test func continueOptionsSkipLimitedSignedOutAndOtherProvider() { /* ... */ }
@Test func bannerOffersOnlyWhenNotWaiting() {
    #expect(ContinueOptions.showsOffers(limitAction: "wait") == false)
    #expect(ContinueOptions.showsOffers(limitAction: "switch") == true)
}
@Test func quotedEnvAssignmentIsAccepted() {
    #expect(ProviderRecipesQuoting.isEnvAssignment("CLAUDE_CONFIG_DIR='/a b/acc_1'"))
    #expect(!ProviderRecipesQuoting.isEnvAssignment("CLAUDE_CONFIG_DIR=/a b"))
}
@Test func settingsWithoutLimitActionReadOffer() throws {
    let s = try JSONDecoder().decode(ServerSettings.self, from: minimalSettingsJSON)
    #expect(s.limitAction == "offer")
}
```

- [ ] **Step 2: Run them**

Run: `cd apple/Packages/FondationKit && swift test --filter ProviderAccountListTests`
Expected: FAIL, types missing.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run the package tests and the HTTP guard**

Run: `cd apple/Packages/FondationKit && swift test --filter "ProviderAccountListTests|ProviderAccountsTests" && cd - && scripts/check-daemon-http.sh`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add apple/Packages/FondationKit/Sources/FondationKit/ProviderAccounts.swift apple/Packages/FondationKit/Sources/FondationKit/FondationAPI+ProviderAccounts.swift apple/Packages/FondationKit/Sources/FondationKit/Models.swift apple/Packages/FondationKit/Sources/FondationKit/FondationAPI.swift apple/Packages/FondationKit/Sources/FondationKit/AccountStore.swift apple/Packages/FondationKit/Tests/FondationKitTests/ProviderAccountListTests.swift
git commit -m "FondationKit: provider account models and API client"
```

---

### Task 11: Accounts API: list, create, rename and sharing (with migration)

**Files:**
- Modify: `crates/fondation-remote/src/accounts/api.rs`
- Modify: `crates/fondation-remote/src/accounts.rs` (`pub fn accounts_router(rt: Arc<FondationRuntime>) -> Router<Arc<FondationRuntime>>`: merges `api::router()` and `continue_with::router()`, and calls `watch::spawn(rt)` inside a Tokio runtime, the way `usage_limit_router` starts its ticker. Tasks 13 and 14 then fill `watch.rs` and `continue_with.rs` without touching this file.)
- Modify: `crates/fondation-remote/src/provider_accounts.rs` (move the body of `api_upsert_provider` here as `pub(crate) async fn save_provider_config(rt: &FondationRuntime, cfg: ProviderInstanceConfig) -> Result<String, (StatusCode, String)>`)
- Modify: `crates/fondation-remote/src/lib.rs` (`api_upsert_provider` calls it; merge `accounts::accounts_router(Arc::clone(&rt))`)
- Modify: `crates/fondation-remote/src/local_guard/client_routes.rs` (mapping below, with tests)
- Test: `crates/fondation-remote/tests/accounts_api.rs`

**Interfaces:**
- Consumes: Tasks 1, 2, 5, 6, 7; `usage_limits` cached report (`limits_report(rt, false)`, make it `pub(crate)`); `LimitBook` stored in KV `accounts.limit_book.v1` (Task 14 writes it; here read only, empty when absent).
- Routes:
  - `GET /api/accounts[?check=1]`: Main per registered default instance (`claude-default`, `codex-default`, or `replay` in replay-only mode), then stored accounts, then `external` ones (enabled `claude` instances with `CLAUDE_CONFIG_DIR` or `codex` instances with `CODEX_HOME`, not in the table). `check=1` runs `sharing::health_check` on managed accounts and fills `problems`. `signed_in`: Claude = `<dir>/.claude.json` has `oauthAccount` (Main: `~/.claude.json`); Codex = `<dir>/auth.json` exists (existence only, never read); replay = true. `usage`, `plan`, `same_account_as` from the cached report by `instance_id`.
  - `POST /api/accounts {provider, label, color?, shared?}`: `provider` in `claude`, `codex`; `replay` only when `FONDATION_REPLAY_ONLY=1`; else 400. Label trimmed, 1 to 64 chars. Creates the folder (0700), links every shared item (Task 6), writes the MCP copy when `mcp` is shared and the settings file is not linked (always for Claude; for Codex only without `settings`), saves the instance (`driver_kind` = provider, `args` = `["CLAUDE_CONFIG_DIR=<dir>"]` or `["CODEX_HOME=<dir>"]`, none for replay, `appearance.accent_color` = color), then the row. Any failure removes what it created. Answers the new element (201).
  - `PATCH /api/accounts/{id} {label?, color?, shared?, confirm_reshare?}`: Main and external accept `label` and `color` only (written to the instance appearance); managed also `shared`: items removed are unshared (copy), items added are reshared; a reshare over an owned copy without `confirm_reshare: true` answers 409 `{"needs_confirmation": ["<item>"]}` and changes nothing.
- `client_routes.rs`: `PATCH /api/accounts/{id}` needs `Scope(SettingsWrite)` (iPhone rename and recolor); `POST`/`DELETE` under `/api/accounts` need `Full`; `POST /api/threads/{id}/continue-with` falls under the existing thread rule (`OrchestrationOperate`).
- Migration rule: a data dir with no account rows lists only Main and external entries, creates no `<data_dir>/accounts` folder, and writes nothing.

- [ ] **Step 1: Write the failing tests** (`tests/accounts_api.rs`, a runtime on a temp data dir and a temp `HOME`, replay-only like the other `fondation-remote` integration tests)

```rust
#[tokio::test] async fn a_new_data_dir_lists_main_only_and_writes_nothing() {
    let list = get_accounts(&rt).await;
    assert_eq!(list.iter().map(|a| a["kind"].as_str().unwrap()).collect::<Vec<_>>(), vec!["main"]);
    assert!(!data_dir.join("accounts").exists());
}
#[tokio::test] async fn create_links_shared_items_and_registers_the_instance() {
    let a = post_account(&rt, json!({"provider":"replay","label":"B"})).await;
    let dir = PathBuf::from(a["config_dir"].as_str().unwrap());
    assert_eq!(fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
    assert!(fs::symlink_metadata(dir.join("projects")).unwrap().file_type().is_symlink());
    assert!(rt.providers.get(a["instance_id"].as_str().unwrap()).is_some());
    assert_eq!(a["color"], "#3b82f6");
}
#[tokio::test] async fn claude_accounts_get_their_config_dir_arg() { /* replay-only off in this test: provider "claude", cfg.args == ["CLAUDE_CONFIG_DIR=<dir>"] ; no real CLI is run */ }
#[tokio::test] async fn existing_extra_instances_are_listed_as_external() { /* stored claude-augura with CLAUDE_CONFIG_DIR=~/.claude-augura -> kind external, folder untouched */ }
#[tokio::test] async fn unshare_then_reshare_needs_confirmation() { /* PATCH shared without memory -> real dir; PATCH with memory -> 409; with confirm_reshare -> link */ }
#[tokio::test] async fn main_accepts_rename_and_color_only() { /* PATCH main-replay {shared: []} -> 400 ; {label:"Home"} -> 200 */ }
```
In `client_routes.rs` tests: `need(&Method::PATCH, "/api/accounts/acc_1") == Need::Scope(AuthScope::SettingsWrite)`, `need(&Method::POST, "/api/accounts") == Need::Full`.

- [ ] **Step 2: Run them**

Run: `cargo test -p fondation-remote --test accounts_api && cargo test -p fondation-remote client_routes`
Expected: FAIL.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run the crate**

Run: `cargo test -p fondation-remote && scripts/check-file-size.sh`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-remote/src/accounts/api.rs crates/fondation-remote/src/accounts.rs crates/fondation-remote/src/provider_accounts.rs crates/fondation-remote/src/lib.rs crates/fondation-remote/src/local_guard/client_routes.rs crates/fondation-remote/tests/accounts_api.rs
git commit -m "Accounts: list, create, rename and sharing API"
```

---

### Task 12: Account removal and sign in

**Files:**
- Modify: `crates/fondation-remote/src/accounts/api.rs` (`DELETE /api/accounts/{id}`, `POST /api/accounts/{id}/login`)
- Modify: `crates/fondation-remote/src/provider_sign_out.rs` (make `sign_out_command` and the runner reusable as `pub(crate)` if not already)
- Test: `crates/fondation-remote/tests/accounts_api.rs`

**Interfaces:**
- `DELETE /api/accounts/{id}`:
  - Main: 400 "The main account cannot be deleted.".
  - A thread on this instance whose run state is working (`Starting`, `Running`, `AwaitingInput`, `Compacting`, `AwaitingCheckpoint`): 409 "Stop the running threads of this account first.".
  - Managed: run the logout command (`sign_out_command(provider, None, &instance_args, env override)`, best effort, 30 s timeout, failure logged as `account_logout_failed` without paths), remove the instance from the registry and `provider_configs`, delete the row, then remove the folder only if `AccountPaths::is_managed_dir` holds: unlink every top-level symlink first, then `remove_dir_all`.
  - External: remove the instance and its config only; the folder is never touched.
  - Threads keep their `provider_instance_id`; apps show "Deleted account" (Task 10).
- `POST /api/accounts/{id}/login` answers `{"command": "<env> <cli> <args>"}`: Claude `CLAUDE_CONFIG_DIR='<dir>' claude auth login`, Codex `CODEX_HOME='<dir>' codex login`, values single-quoted with `'` escaped as `'\''`. Main: the same command without env. Replay: 400 "This provider has no sign-in.".

- [ ] **Step 1: Write the failing tests**

```rust
#[tokio::test] async fn delete_removes_folder_and_instance_and_never_touches_main() {
    let before = hash_tree(&main_dir); let a = post_account(&rt, json!({"provider":"replay","label":"B"})).await;
    delete_account(&rt, id(&a)).await.assert_status(200);
    assert!(!PathBuf::from(a["config_dir"].as_str().unwrap()).exists());
    assert!(rt.providers.get(id(&a)).is_none());
    assert_eq!(hash_tree(&main_dir), before);
}
#[tokio::test] async fn main_cannot_be_deleted() { delete_account(&rt, "main-replay").await.assert_status(400); }
#[tokio::test] async fn delete_is_refused_while_a_thread_runs_on_the_account() { /* /longturn 20 on the account -> 409 */ }
#[tokio::test] async fn deleting_an_external_account_keeps_its_folder() { /* ... */ }
#[tokio::test] async fn login_command_quotes_the_folder() {
    // data dir with a space: "/tmp/x y/data"
    assert_eq!(cmd, format!("CLAUDE_CONFIG_DIR='{dir}' claude auth login"));
}
#[tokio::test] async fn a_thread_on_a_deleted_account_fails_readably() {
    // send on that thread -> run ends failed with an error item, as B7 "missing-provider"
}
```

- [ ] **Step 2: Run them**

Run: `cargo test -p fondation-remote --test accounts_api delete login`
Expected: FAIL.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run the file**

Run: `cargo test -p fondation-remote --test accounts_api`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-remote/src/accounts/api.rs crates/fondation-remote/src/provider_sign_out.rs crates/fondation-remote/tests/accounts_api.rs
git commit -m "Accounts: delete an account safely, sign-in command"
```

---

### Task 13: Health check at start and MCP copy watcher

**Files:**
- Modify: `crates/fondation-remote/src/accounts/watch.rs` (already started by `accounts_router`, Task 11)

**Interfaces:**
- Produces: `pub fn run_health_checks(rt: &FondationRuntime, paths: &AccountPaths) -> Vec<(String, Problem)>` (every managed account, logs `account_link_repaired` / `account_real_file_kept` with account id and item only).
- Produces: `pub fn sync_mcp_once(rt: &FondationRuntime, paths: &AccountPaths, seen: &mut HashMap<PathBuf, SystemTime>) -> usize` (accounts copied). Watches `~/.claude.json` for Claude and `<main codex>/config.toml` for Codex accounts without `settings` shared. Polls mtimes every 10 s (no file-watch crate in the workspace); copies only when the main mtime changed or the account file is missing.
- Produces: `pub fn spawn(rt: Arc<FondationRuntime>)`: health check once at start, then the MCP poll loop.

- [ ] **Step 1: Write the failing tests** (in `watch.rs`, temp dirs, a store with one managed Claude-layout replay account)

```rust
#[test] fn start_check_relinks_a_deleted_link() { /* remove account/projects link, run_health_checks -> relinked, link back */ }
#[test] fn mcp_copy_follows_main_changes_only() {
    // first sync copies; second sync without change copies 0; touch main with a new server -> 1 and account has it
}
```

- [ ] **Step 2: Run them**

Run: `cargo test -p fondation-remote accounts::watch`
Expected: FAIL.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run**

Run: `cargo test -p fondation-remote accounts::`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-remote/src/accounts/watch.rs
git commit -m "Accounts: repair links at start, keep MCP copies in step"
```

---

### Task 14: Continue-with and the limit reaction

**Files:**
- Modify: `crates/fondation-remote/src/accounts/continue_with.rs`
- Modify: `crates/fondation-remote/src/lib.rs` (after the `ProviderUsageLimited` report around line 1180, call `accounts::continue_with::on_usage_limited(&rt_feed, &thread_id, reset_at_ms).await`; the route goes in `continue_with::router()`, already merged by Task 11)
- Modify: `crates/fondation-remote/src/turn_effects.rs` (on `StartProviderTurn`, `store.touch_account_instance(instance, now)`)
- Test: `crates/fondation-remote/tests/accounts_limits.rs`

**Interfaces:**
- Consumes: `ContinueWithAccount` (Task 4), `LimitBook`, `SwitchGuard`, `react`, `candidates` (Task 8), `GET /api/accounts` builders (Task 11).
- KV rows: `accounts.limit_book.v1` (`LimitBook`), `accounts.switch_guard.v1` (`SwitchGuard`).
- `POST /api/threads/{id}/continue-with {account_id}`: 404 unknown thread or account; 409 when the thread is not `PausedUsageLimit` (orchestrator `NotLimited`); 400 when the account's provider differs from the thread's account provider, or the account is the thread's. `keep_session` = both accounts are Main or managed and both share `Memory` (Main counts as sharing). `note` = `"Continued with <to> (<from> reached its limit)"`, or `"Continued with <to> in a new session with a summary (<from> reached its limit)"` when `keep_session` is false. Idempotency key `continue_with_<paused run id>_<account id>`. Answers 202 with the new run id.
- `on_usage_limited`: records the limit in the book (all actions), skips bot home threads (`fondation_orchestrator::is_bot_home_thread`), then by `account_limit_action`: `wait` and `offer` change nothing on the daemon (apps compute offers from `GET /api/accounts`); `switch` dispatches continue-with on the first candidate and notes the guard; without a candidate it behaves like `offer`.
- Running threads: never interrupted or moved. A thread on the limited account that is mid-turn keeps running; it reacts only when its own turn reports the limit. Queued messages of a paused thread stay queued and drain on the new account after the "Continue" turn. Auto-resume at reset keeps working on whatever account the thread is on.

- [ ] **Step 1: Write the failing tests** (replay-only runtime, two replay accounts A and B created through the API)

```rust
#[tokio::test] async fn offer_leaves_the_thread_paused_and_marks_the_account_limited() {
    // thread on A sends "/usagelimit"; wait PausedUsageLimit
    // GET /api/accounts -> A.limited_until_ms > now ; thread still on A
}
#[tokio::test] async fn continue_with_moves_the_thread_and_runs_the_next_turn_on_b() {
    // POST continue-with B -> thread.provider_instance_id == B ; a run completes ; usage_ledger last row instance == B
    // notice item "Continued with B (A reached its limit)"
}
#[tokio::test] async fn switch_continues_automatically_once_per_hour() {
    // settings account_limit_action=switch ; limit on A -> continues on B ; B then limits -> stays paused (guard) and A is skipped
}
#[tokio::test] async fn wait_resumes_on_the_same_account() { /* thread stays on A, auto_resume true */ }
#[tokio::test] async fn continue_with_refuses_a_running_thread_and_another_provider() { /* 409, 400 */ }
#[tokio::test] async fn a_running_thread_on_the_limited_account_is_not_touched() {
    // thread T1 on A runs /longturn 10 while T2 on A hits /usagelimit with switch on: T1 stays Running on A
}
```

- [ ] **Step 2: Run them**

Run: `cargo test -p fondation-remote --test accounts_limits`
Expected: FAIL.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Run the crate**

Run: `cargo test -p fondation-remote && scripts/check-file-size.sh`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add crates/fondation-remote/src/accounts/continue_with.rs crates/fondation-remote/src/lib.rs crates/fondation-remote/src/turn_effects.rs crates/fondation-remote/tests/accounts_limits.rs
git commit -m "Accounts: continue a limited thread on another account, by hand or automatically"
```

---

### Task 15: Mac Settings > Accounts

**Files:**
- Create: `apple/Apps/FondationMac/Sources/SettingsAccounts.swift` (list, add sheet, row detail with sharing switches, limit setting, delete confirmation)
- Modify: `apple/Apps/FondationMac/Sources/SettingsRootView.swift` (new section `accounts = "Accounts"` next to Providers)
- Modify: `apple/Apps/FondationMac/Sources/SettingsNavCards.swift` (row "Accounts", "Claude and Codex accounts, what they share, and what happens at a limit.")
- Modify: `apple/Apps/FondationMac/Sources/SettingsProviders.swift` (`withInstanceEnv` accepts single-quoted values, so provider rows of accounts sign in too)
- Modify: `CHANGELOG.md` (`## [Unreleased]`: "Several Claude and Codex accounts, chosen per thread, with a limit setting.")

**Interfaces:**
- Consumes: Task 10 API and `ProviderRecipesQuoting`. Any new pure helper goes to FondationKit in a follow-up commit of its own, test first; this task only touches the Mac app.
- Copy (exact): page title "Accounts"; button "Add account"; sheet fields "Provider" (Claude, Codex), "Name", "Color"; row states "Signed in", "Not signed in"; button "Sign in" (confirm dialog "Opens Terminal and runs:\n\n<command>", confirm "Open Terminal"); switches "Instructions", "Memory and history", "MCP servers", "Skills, agents and commands", "Settings and hooks"; reshare confirmation "Replace this account's copy with the shared one?"; problem line "Kept a file where a shared link was expected: <path>"; picker "When an account reaches its limit": "Offer another account", "Switch automatically", "Wait"; delete confirmation "Delete <name>? Its folder is removed. Threads keep their history."; no Delete on Main; no sharing switches on Main or external rows.
- The page loads with `listProviderAccounts(check: true)`.
- Accessibility ids (documented in `CONTRACT.md` by Task 18): `fd.settings.accounts.add`, `fd.settings.accounts.row.<id>` (value: `signed_in` or `signed_out`), `fd.settings.accounts.limitAction` (value: `offer|switch|wait`).

- [ ] **Step 1: Confirm the FondationKit tests this page relies on pass**

Run: `cd apple/Packages/FondationKit && swift test --filter ProviderAccountListTests`
Expected: PASS (written in Task 10).

- [ ] **Step 2: Note the manual checks before coding**: list with Main plus two replay accounts, a sharing switch toggled off and on (confirmation shown), the limit picker saved and read back through `/api/settings`.

- [ ] **Step 3: Implement the page and the nav entries; `withInstanceEnv` filters with `ProviderRecipesQuoting.isEnvAssignment`**

- [ ] **Step 4: Build and look**

Run: `cd apple/Apps/FondationMac && xcodegen generate && xcodebuild -project FondationMac.xcodeproj -scheme FondationMac -destination 'platform=macOS,arch=arm64' -configuration Debug build`
Expected: `** BUILD SUCCEEDED **`. Then open Settings > Accounts against a dev daemon with two replay accounts and check the list, the switches and the limit picker.

- [ ] **Step 5: Commit**

```bash
git add apple/Apps/FondationMac/Sources/SettingsAccounts.swift apple/Apps/FondationMac/Sources/SettingsRootView.swift apple/Apps/FondationMac/Sources/SettingsNavCards.swift apple/Apps/FondationMac/Sources/SettingsProviders.swift CHANGELOG.md
git commit -m "Mac: Settings page for accounts and the limit setting"
```

---

### Task 16: Mac thread: "Continue with", account in the header, limited accounts in the picker

**Files:**
- Modify: `apple/Apps/FondationMac/Sources/ShellViews.swift` (usage-limit banner near line 346: one action "Continue with <name>" per `ContinueOptions.accounts`, when the setting is not `wait`)
- Modify: `apple/Apps/FondationMac/Sources/TimelineThreadHeader.swift` (`ProviderAccountBadge` with `ProviderAccountLookup.label` when more than one account exists for the thread's provider, or when the account is deleted)
- Modify: `apple/Apps/FondationMac/Sources/ComposerControls.swift` (section header of a limited account reads "<name> · Limited until <time>"; still selectable)

**Interfaces:**
- Consumes: Task 10 (`store.providerAccounts`, `ContinueOptions.accounts`, `ContinueOptions.showsOffers`, `ProviderAccountLookup`).
- Accessibility ids (documented by Task 18): `fd.limit.continueWith.<accountId>` (button), `fd.thread.account` (value: thread's `provider_instance_id`).
- `ShellViews.swift` is at 1085 lines; if the banner grows past 1500, move the banner into `UsageLimitBanner.swift`.
- New thread default account: unchanged, the composer already reuses the last picked `"<instance>|<model>"` key (`ComposerSendTarget`, covered by `ProviderAccountsTests`).

- [ ] **Step 1: Confirm the FondationKit helpers pass**

Run: `cd apple/Packages/FondationKit && swift test --filter ProviderAccountListTests`
Expected: PASS (written in Task 10).

- [ ] **Step 2: Note the manual checks**: a thread paused on A shows "Continue with B" and not A; after the tap the header badge reads B; with `wait` no button shows; a deleted account reads "Deleted account".

- [ ] **Step 3: Implement**

- [ ] **Step 4: Build**

Run: `cd apple/Apps/FondationMac && xcodegen generate && xcodebuild -project FondationMac.xcodeproj -scheme FondationMac -destination 'platform=macOS,arch=arm64' -configuration Debug build && cd - && scripts/check-file-size.sh`
Expected: `** BUILD SUCCEEDED **`, size check passes.

- [ ] **Step 5: Commit**

```bash
git add apple/Apps/FondationMac/Sources/ShellViews.swift apple/Apps/FondationMac/Sources/TimelineThreadHeader.swift apple/Apps/FondationMac/Sources/ComposerControls.swift
git commit -m "Mac: continue a limited thread with another account"
```
(Add `UsageLimitBanner.swift` by name if you created it.)

---

### Task 17: iPhone and iPad

**Files:**
- Modify: `apple/Apps/FondationMobile/Sources/MobileSettingsProviders.swift` (section "Accounts": read-only list with sign-in state and usage, rename and recolor through `ProviderAppearanceEditor`, footer "Add accounts and sign in on your Mac.")
- Modify: `apple/Apps/FondationMobile/Sources/MobileBanners.swift` (usage-limit banner: one "Continue with <name>" link per option, id `fd.limit.continueWith.<accountId>`)
- Modify: `apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift` (thread header: account badge with id `fd.thread.account`, same rule as the Mac)
- Modify: `apple/Apps/FondationMobile/Sources/MobileComposerViews.swift` (limited account section header, same copy as the Mac)

**Interfaces:**
- Consumes: Task 10 (`ContinueOptions`, `ProviderAccountLookup`, API).
- Rename and recolor call `updateProviderAccount(id:label:color:shared: nil, confirmReshare: false)`; no other write from iOS.

- [ ] **Step 1: Reuse the FondationKit tests of Task 10** (the iOS code holds no new logic).

- [ ] **Step 2: Run them**

Run: `cd apple/Packages/FondationKit && swift test --filter ProviderAccountListTests`
Expected: PASS before and after this task.

- [ ] **Step 3: Implement**

- [ ] **Step 4: Build**

Run: `cd apple/Apps/FondationMobile && xcodegen generate && xcodebuild -project FondationMobile.xcodeproj -scheme FondationMobile -destination 'generic/platform=iOS Simulator' -configuration Debug build && cd - && scripts/check-file-size.sh`
Expected: `** BUILD SUCCEEDED **`. Check the screens on the "iPhone" simulator (boot it by name, shut it down after).

- [ ] **Step 5: Commit**

```bash
git add apple/Apps/FondationMobile/Sources/MobileSettingsProviders.swift apple/Apps/FondationMobile/Sources/MobileBanners.swift apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift apple/Apps/FondationMobile/Sources/MobileComposerViews.swift
git commit -m "iOS: account list, account in the thread, continue with another account"
```

---

### Task 18: E2E bench scenarios

**Files:**
- Modify: `scripts/e2e-user/lib/daemon.mjs` (`addAccount({provider, label})`, `updateAccount(id, patch)`, `deleteAccount(id)`, `continueWith(thread, accountId)`, `accounts()`)
- Modify: `scripts/e2e-user/run.mjs` (`daemonStep` ops `add_account` with `as`, `delete_account`, `continue_with`; oracle context gains `thread.provider_instance_id` if absent, and `accounts`)
- Create: `scripts/e2e-user/scenarios/I1.yaml` to `I5.yaml`
- Modify: `scripts/e2e-user/CONTRACT.md` (new daemon ops, and the ids of Tasks 15, 16 and 17: `fd.settings.accounts.*`, `fd.limit.continueWith.<accountId>`, `fd.thread.account`)

**Interfaces:**
- Consumes: Tasks 11, 12, 14 (API), 16 and 17 (ids). The bench daemon runs replay-only, so accounts use `provider: replay` and the fake main `<data>/replay-main`; the user's home is never touched.

Scenarios (all `lane: [nightly]`, persona P5 unless said):

- **I1 Offer, Mac and iPhone.** `add_account {provider: replay, label: "A"} as: accA`, same for B; `create_thread {provider: "${accA}"}`; `send: "/usagelimit"`; wait `run.state == 'paused_usage_limit'`; `both: { visible: "Continue with B" }`; `mac: { tap: "fd.limit.continueWith.${accB}" }`; wait `thread.provider_instance_id == '${accB}' && run.state == 'completed'`; `both: { visible: "Continued with B" }`.
- **I2 Switch automatically.** `settings: { account_limit_action: switch }`; thread on A; `/usagelimit`; wait the thread on B and completed with no UI action; `both: { visible: "Continued with B (A reached its limit)" }`; second `/usagelimit` on B: wait `paused_usage_limit` and check the thread stays on B (guard) and `both: { visible: "Continue with A" }` is absent (A limited).
- **I3 Wait.** `settings: { account_limit_action: wait }`; thread on A; `/usagelimit`; check no `fd.limit.continueWith.*` on both; thread stays on A with auto-resume on.
- **I4 Delete an account.** Thread on B completes a turn; `delete_account: "${accB}"`; `both: { visible: "Deleted account" }`; `send: "hello"`; wait an error item (as B7); check `<data>/replay-main` unchanged (`sh` step hashing it before and after).
- **I5 Single account, no change.** No account added; thread on `replay`; `/usagelimit`; `both: { visible: "Usage limit reached" }`; no `fd.limit.continueWith.*` and no `fd.thread.account` badge.

- [ ] **Step 1: Write the five scenario files** (they fail until the ops exist)

- [ ] **Step 2: Run them**

Run: `node scripts/e2e-user/run.mjs --only I1,I2,I3,I4,I5`
Expected: FAIL with "unknown" op for `add_account`.

- [ ] **Step 3: Add the daemon helpers and ops**

- [ ] **Step 4: Run them and an existing neighbor**

Run: `node scripts/e2e-user/run.mjs --only I1,I2,I3,I4,I5,B7`
Expected: all PASS. Shut the "iPhone" simulator down afterwards.

- [ ] **Step 5: Commit**

```bash
git add scripts/e2e-user/lib/daemon.mjs scripts/e2e-user/run.mjs scripts/e2e-user/scenarios/I1.yaml scripts/e2e-user/scenarios/I2.yaml scripts/e2e-user/scenarios/I3.yaml scripts/e2e-user/scenarios/I4.yaml scripts/e2e-user/scenarios/I5.yaml scripts/e2e-user/CONTRACT.md
git commit -m "E2E bench: accounts, continue with another account, limit settings"
```

---

## Spec coverage

| Spec section | Tasks |
|---|---|
| 3 Approach (one instance per folder) | 2, 11 |
| 4 Data model, Main, Codex `config_dir` | 1, 2, 5, 9, 11 |
| 5 Sharing, MCP-only copy, health check | 6, 7, 11, 13 |
| 6 Add account, sign in, delete | 11, 12, 15 |
| 6 Account of a new thread, header | 16, 17 (picker already grouped by instance) |
| 6 Limit reached (offer, switch, wait) | 3, 4, 8, 14, 16, 17 |
| 7 Safety | 6, 8, 11, 12, 14 |
| 8 API and setting | 1, 11, 12, 14 |
| 9 Apps | 10, 15, 16, 17 |
| 10 Tests and E2E | every task, 18 |
| Migration of single-account users | 11 (test), 18 (I5) |

## Open questions raised by the code

1. **Claude MCP location.** The spec puts Claude MCP servers in `settings.json`; Claude keeps user MCP servers in `.claude.json`, next to the signed-in identity. The plan always copies the `mcpServers` key one way and never links that file (decision 1). OK?
2. **Credentials rule versus usage limits.** Spec section 7 says Fondation never reads credentials, but `usage_limits.rs` already reads each Claude account's OAuth token from the Keychain to show usage. The plan keeps that reader as is, and the accounts code itself never reads credentials. OK?
3. **`codex-accounts.json`.** The plan reads Codex instances directly instead of writing that file (decision 2), so a bench daemon never writes the real home.
4. **Sign in from the daemon.** The plan returns the command and the Mac opens Terminal (decision 3), as provider rows do today. A headless login run by the daemon would need a pseudo-terminal for Claude.
5. **Existing extra accounts** (`claude-augura` seeded by the settings import): listed as `external`, not moved into `<data_dir>/accounts`, no sharing management (decision 5). Should they be adoptable later?
6. **Codex history sharing.** Codex keeps more than `sessions/` in `CODEX_HOME` in recent versions (for example a local state database). If resume on a second account fails with shared `sessions/` only, the continue-with falls back to a new session with a summary; the plan's tests use the replay provider and cannot prove real Codex resume.
