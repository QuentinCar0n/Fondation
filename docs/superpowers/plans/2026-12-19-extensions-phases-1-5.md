# Extension System, Phases 1 to 5: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Split the core out of `fondation-remote`, give the daemon and the apps an extension API (tier A in process, tier B out of process with declarative native UI), and ship Jumpspace as a bundled extension that is enabled by default on macOS and iOS.

**Architecture:** A new `fondation-runtime` crate holds the core (runtime, HTTP/WS server, thread lifecycle). It knows no extension by name: it calls hook traits from a new `fondation-ext-api` crate and an `ExtensionRegistry`. `fondation-remote` stays as the assembly crate that registers the frontier features and bundled extensions, so `fondationd` and every existing integration test keep compiling. On Apple, contribution registries replace the closed enums, and Jumpspace moves into its own Swift library target that registers its contributions.

**Tech Stack:** Rust 2024 (axum 0.8, tokio, rusqlite, serde, toml), Swift 6 / SwiftUI (FondationKit SPM package, xcodegen), Node e2e bench (`scripts/e2e-user`).

**Spec:** `docs/audits/2026-12-17-core-extensions-audit.md` (sections 3, 5, 6, 9). Phase 0: `docs/superpowers/plans/2026-12-17-phase-0-garde-fous.md`, commits `dc996b56`, `be4d6c51`, `17aa50f8`, `9349cb7a`, `806e4a9a` (plus `181798a1`, which added `EnvironmentDescriptor.extensions: [{id, version}]`).

## Global Constraints

- Never remove a feature. Every task leaves the Mac app, the iOS app and `fondationd` fully working. Existing routes (`/api/desktop/*`, `/api/automations`, `/api/bots`...) keep their paths and payloads.
- Frontier (ships with the app, built on the extension API, outside the core crates): GitHub, Simulators, SnapShots, Voice, detailed Usage, Bots.
- Jumpspace (`crates/fondation-remote/src/desktop/`, `apple/Tools/FondationComputerHelper`) is a bundled extension, preinstalled and enabled by default on macOS and iOS. The user never installs it. No uninstall, no store, no library in phases 1 to 5.
- Extensions page: list, enable or disable, permissions. Nothing else.
- Tier B (out of process, declarative native UI) from phase 2. No VLCKit.
- The core never names an extension: `cargo tree -p fondation-runtime` contains none of `fondation-bots`, `fondation-automations`, `fondation-usage`, `fondation-browser`, `fondation-stream`, `fondation-ext-jumpspace`, `jumpspace-policy` (blocking from task 1.10).
- Protocol stays additive: every new wire enum has `#[serde(other)] Unknown`, every new field has `#[serde(default)]`.
- Files stay under 1500 lines (`scripts/check-file-size.sh`); a file in `scripts/file-size-baseline.txt` may only shrink.
- Logs: `tracing`, snake_case event names, never a frame, key, clipboard, secret or health datum.
- No git worktree. Commit only the task's files, never `git add -A`. No Claude attribution, no em dash, in code, docs and commits.
- Simulators: reuse `"iPhone"` (`E2E_SIM` for a second lane), never `simctl create`; shut down at the end.

## Conventions used by every task

**Gate R (Rust):**
```bash
cargo fmt --all --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked --no-fail-fast
scripts/check-file-size.sh
scripts/check-core-deps.sh            # --strict from task 1.10 on
```
Expected: all exit 0.

**Gate A (Apple):**
```bash
(cd apple/Packages/FondationKit && swift test)
(cd apple/Apps/FondationMac && xcodegen generate && xcodebuild -project FondationMac.xcodeproj -scheme FondationMac -configuration Debug -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO build)
(cd apple/Apps/FondationMobile && xcodegen generate && xcodebuild -project FondationMobile.xcodeproj -scheme FondationMobile -configuration Debug -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build)
scripts/check-daemon-http.sh
```
Expected: `** BUILD SUCCEEDED **` twice, tests pass. Add `(cd apple/Tools/FondationComputerHelper && swift test)` when the helper is touched.

**Gate E (e2e):** `node scripts/e2e-user/run.mjs --only <ids>`; quick lane = `--lane quick` (A1, A5, B1-B5, B8, C1-C3, D1, F1, G3, H2). Expected: every listed scenario `PASS` in `design/e2e/<date>-*/report`. Run `--lane nightly` at the end of each phase. Another agent runs the nightly and commits fixes: run your own lane on another port (`--port 47960`, `E2E_SIM="iPhone Duo"` for iOS) and do not edit `scripts/e2e-user/lib/mac.mjs` while it has uncommitted changes.

**Perf:** `cargo build --release -p fondationd && target/release/fondationd bench --threads 1000 --idle-secs 30 --budgets perf-budgets.toml` exits 0 at the end of phases 1, 2 and 5.

**Parallel work:** tasks in the same wave touch disjoint files. One exception is allowed: a one-line `members = [...]` entry in the root `Cargo.toml`, a `mod x;` line, and the resulting `Cargo.lock`. The second committer rebases and reruns `cargo check`.

## Review Focus

1. **Old iOS app, new daemon.** An iOS build from before phase 5 calls `GET /api/desktop/status` and shows the Jumpspace button when `enabled` is true. When the Jumpspace extension is disabled, that route must still answer 200 with `enabled: false` (stub), not 404, so the old button hides instead of erroring. Test in task 5.3: `disabled_extension_serves_legacy_status_stub`.
2. **New iOS app, old daemon.** A daemon without `/api/extensions` sends no `extensions` list (decodes as `nil` in Swift). The app must treat Jumpspace as available when `/api/desktop/status` answers, as it does today. Test in task 3.1: `catalogFallsBackToLegacyProbeWithoutExtensionsList`.
3. **Disabling Jumpspace must not stop the helper.** `FondationComputerHelper` also serves bot computer use (`/mcp/computer/{thread_id}`). Disabling ends desktop sessions and stops opening the helper for the desktop. It never quits the helper or breaks bot computer use. Test in task 5.3: `disable_ends_sessions_but_keeps_helper_socket`.
4. **Extension switch vs remote control switch.** Extension `enabled` (feature present, default on) is not the same as `desktop.json` `enabled` (security consent, off unless the Mac is linked to Connect, and only the Mac app can turn it on). Enabling the extension must never turn remote control on, and the tunnel/token rules of `PUT /api/desktop/settings` stay. Test in task 5.3: `extension_enable_does_not_grant_remote_control`.
5. **Persisted UI ids survive the enum to registry change.** Saved panel tabs and shortcuts use `RightSurface.key` (`"browser"`, `"mdevice"`, `"agents"`...) and letters (`R`, `G`...). They must be byte-identical after the change, or users lose their panel layout. Test in task 3.3: `builtinSurfaceKeysAndLettersAreStable`.

---

## File structure (new units)

| Path | Responsibility | Phase |
|---|---|---|
| `crates/fondation-ext-api/` | Hook traits, `Manifest`, `Extension` trait, `Breaker`. Depends on protocol, orchestrator, providers only | 1, 2 |
| `crates/fondation-runtime/` | `FondationRuntime`, server cluster, thread cluster, `ext_host/` (registry, routes, tier B process adapter) | 1, 2 |
| `crates/fondation-usage/` | Usage summary and ledger (moved from store and remote), written after commit | 1 |
| `crates/fondation-remote/src/assembly.rs` | Registers frontier hooks and bundled extensions in a fixed order | 1, 2, 5 |
| `crates/fondation-ext-echo/` | Test-only tier B extension binary (never bundled in release) | 2 |
| `crates/fondation-stream/` | Shared video packet types and encoder rules (from `sim_stream.rs`), used by Simulators and Jumpspace | 5 |
| `crates/fondation-ext-jumpspace/` | Jumpspace daemon part (moved `desktop/`), `manifest.toml` | 5 |
| `crates/fondationd/src/bundled.rs` | The list of bundled extensions and their default state | 4, 5 |
| `apple/Packages/FondationKit/Sources/FondationKit/Extensions/` | `ExtensionCatalog`, `ContributionRegistry`, providers, `ExtensionStore` | 3 |
| `apple/Packages/FondationKit/Sources/FondationKit/Declarative/` | Declarative renderer (tier B UI) | 3 |
| `apple/Packages/FondationKit/Sources/FondationJumpspace/` | Jumpspace Swift target (viewer, stream, input, store, contributions) | 5 |

---

## Phase 1: Rust core (`fondation-runtime`)

Already done since the audit, do not redo: C1 (shared cached state, `16271283`), C2 (read connections, `71854282`), C4 (lagging `/ws` gets a fresh shell, `recv_or_lag` in `remote/src/lib.rs`), C8 and C14 (`806e4a9a`), C12 (`5550c660`). Left: C3 and C9, plus the extraction.

Result: `scripts/check-core-deps.sh --strict` passes on `fondation-runtime`.

### Task 1.1: `fondation-ext-api` hook traits

**Files:**
- Create: `crates/fondation-ext-api/Cargo.toml`, `crates/fondation-ext-api/src/lib.rs`, `src/hooks.rs`, `src/slots.rs`
- Modify: `Cargo.toml` (members)

**Interfaces (produces):**
```rust
pub struct TurnCtx { pub thread_id: String, pub project_id: String, pub link_origin: Option<String>, pub http_port: u16, pub data_dir: PathBuf, pub native: bool }
pub enum GuardDecision { Allow, Deny(String) }
pub trait CommandGuard: Send + Sync { fn guard(&self, state: &OrchestratorState, cmd: &OrchestrationCommand) -> GuardDecision; }
pub enum Intercept { Pass, Handled }
pub trait MessageInterceptor: Send + Sync { fn intercept(&self, thread_id: &str, text: &str) -> Intercept; }
pub struct TurnDecoration { pub mcp_endpoint_url: Option<String>, pub session: SessionMcp, pub exclusive: bool }
pub trait TurnDecorator: Send + Sync { fn decorate(&self, ctx: &TurnCtx) -> Option<TurnDecoration>; }
pub trait SessionMcpProvider: Send + Sync { fn id(&self) -> &str; fn session_mcp(&self, ctx: &TurnCtx) -> SessionMcp; }
pub trait KvGuard: Send + Sync { fn refuses_client_write(&self, key: &str) -> bool; }
pub trait Namespaces: Send + Sync { fn reserved_project_prefixes(&self) -> &[&'static str] { &[] } fn reserved_card_prefixes(&self) -> &[&'static str] { &[] } }
pub trait EventListener: Send + Sync { fn on_event(&self, seq: u64, ev: &DomainEvent) {} fn on_effect(&self, eff: &OutboxEffect) {} }
#[derive(Default)] pub struct Hooks { /* Vec<Arc<dyn ...>> per trait, registration order kept */ }
impl Hooks { pub fn guard(&self, s: &OrchestratorState, c: &OrchestrationCommand) -> GuardDecision; pub fn session_mcp(&self, ctx: &TurnCtx) -> (Option<String>, SessionMcp); pub fn kv_refused(&self, key: &str) -> bool; pub fn intercept(&self, thread_id: &str, text: &str) -> Intercept; pub fn is_reserved_project(&self, id: &str) -> bool; }
pub struct Slots; // type-keyed set-once map: fn set<T: Any+Send+Sync>(&self, v: Arc<T>) -> Result<(), Arc<T>>; fn get<T: Any+Send+Sync>(&self) -> Option<Arc<T>>
```
Dependencies: `fondation-protocol`, `fondation-orchestrator`, `fondation-providers` only.

- [ ] **Step 1: Write the failing tests** in `src/hooks.rs` / `src/slots.rs`:
```rust
#[test] fn first_deny_wins_in_registration_order() { /* guards [Allow, Deny("a"), Deny("b")] -> Deny("a") */ }
#[test] fn exclusive_decoration_drops_other_providers() { /* decorator exclusive=true + 2 providers -> only decorator servers */ }
#[test] fn providers_merge_in_registration_order() { /* servers ids == ["p1","p2"] */ }
#[test] fn slot_is_set_once() { /* second set returns Err, get returns first */ }
```
- [ ] **Step 2:** `cargo test -p fondation-ext-api` fails (crate does not exist).
- [ ] **Step 3:** Implement. `Hooks::session_mcp`: the first decorator that returns `Some` gives the endpoint URL; if `exclusive`, return its session alone, else providers' sessions first, then the decorator's servers and notes appended (same order as `remote/src/lib.rs` turn code today: browser, devices, bot, connectors, onepass, memory, widgets, health).
- [ ] **Step 4:** `cargo test -p fondation-ext-api` passes. Gate R.
- [ ] **Step 5:** `git add crates/fondation-ext-api Cargo.toml Cargo.lock && git commit -m "Extensions: hook traits crate (phase 1)"`

### Task 1.2: Store, extension schema API

**Files:**
- Create: `crates/fondation-store/src/ext_schema.rs`, `crates/fondation-store/src/ext_schema_tests.rs`
- Modify: `crates/fondation-store/src/migrations.rs` (migration 2: `CREATE TABLE ext_schema(ext_id TEXT PRIMARY KEY, version INTEGER NOT NULL)`), `crates/fondation-store/src/lib.rs` (`mod` line, two methods)

**Interfaces (produces):**
```rust
impl FondationStore {
    pub fn migrate_ext(&self, ext_id: &str, steps: &[(u32, &str)]) -> Result<u32, StoreError>;
    pub fn with_ext_writer<R>(&self, ext_id: &str, f: impl FnOnce(&rusqlite::Transaction) -> rusqlite::Result<R>) -> Result<R, StoreError>;
    pub fn with_ext_reader<R>(&self, ext_id: &str, f: impl FnOnce(&rusqlite::Connection) -> rusqlite::Result<R>) -> Result<R, StoreError>;
}
```
Tables an extension creates are prefixed `ext_<id>_`, except the legacy table names listed in `LEGACY_EXT_TABLES` (bots, bot team, automations, usage ledger), which keep their names so no data moves.

- [ ] **Step 1: Tests** in `ext_schema_tests.rs`: `migrate_ext_runs_steps_once_and_records_version` (run twice, version 2, step bodies ran once); `migrate_ext_refuses_newer_version` (stored 3, steps up to 2: `StoreError::NewerSchema`); `migration_2_is_idempotent_on_a_phase0_copy` (open the phase 0 test fixture twice, `user_version == 2`, item and event counts unchanged).
- [ ] **Step 2:** `cargo test -p fondation-store ext_schema` fails.
- [ ] **Step 3:** Implement. Each ext step runs in one transaction with its version bump, like `migrations.rs`. Readers use the read pool (`read_pool.rs`).
- [ ] **Step 4:** Tests pass. Gate R. Manual: copy the real `state.sqlite` to `$TMPDIR`, open with `fondationd --data-dir`, check `PRAGMA user_version` = 2 and `PRAGMA integrity_check` = ok.
- [ ] **Step 5:** Commit `Store: extension schema versions (phase 1)`.

### Task 1.3: Bots tables move to `fondation-bots`

**Files:**
- Move: `crates/fondation-store/src/bots.rs`, `bot_team.rs` to `crates/fondation-bots/src/store_tables.rs`, `store_team.rs`
- Modify: `crates/fondation-store/src/lib.rs` (drop `mod bot_team`, `pub use bot_team::BotChainLink`, bots mod), `crates/fondation-bots/src/lib.rs` (mod lines, `pub const EXT_ID: &str = "bots"`, `MIGRATIONS`), every `fondation_store::...Bot*` call site (`grep -rn "BotChainLink\|store.*bot" crates/fondation-remote/src`)

- [ ] **Step 1: Test** `bots_tables_survive_move` in `crates/fondation-bots/src/store_tables.rs`: open a store fixture written by migration 1 with one bot row, run `migrate_ext("bots", MIGRATIONS)`, read the bot back with the moved API, row equal.
- [ ] **Step 2:** fails (module missing).
- [ ] **Step 3:** Move the code; its SQL runs through `with_ext_writer("bots", ..)` / `with_ext_reader`. Migration 1 of the core keeps creating these tables (history is immutable); the bots step 1 is `CREATE TABLE IF NOT EXISTS`.
- [ ] **Step 4:** `cargo test -p fondation-bots -p fondation-remote --test bots_e2e --test bots_team_e2e --test bots_native_e2e` passes. Gate R. Gate A not needed (no Swift change). Gate E: nightly bot scenarios are not in the bench; run `node scripts/perf/bench_bots.mjs` once.
- [ ] **Step 5:** Commit `Bots: own their tables through the extension schema API (phase 1)`.

### Task 1.4: Automations tables move to `fondation-automations`

**Files:** Move `crates/fondation-store/src/automations.rs` to `crates/fondation-automations/src/store_tables.rs`; modify `crates/fondation-store/src/lib.rs` (mod line), `crates/fondation-automations/src/lib.rs`, `crates/fondation-remote/src/automations_glue.rs`.

- [ ] **Step 1: Test** `automations_tables_survive_move` (same shape as 1.3, one automation and one run row).
- [ ] **Step 2:** fails. **Step 3:** move, `EXT_ID = "automations"`. **Step 4:** `cargo test -p fondation-automations` and Gate R. **Step 5:** Commit `Automations: own their tables (phase 1)`.

### Task 1.5: `fondation-usage`, ledger written after commit (C9 part 1)

**Files:**
- Create: `crates/fondation-usage/` (`Cargo.toml`, `src/lib.rs`, `src/ledger.rs` from `fondation-store/src/usage_ledger.rs`, `src/scan.rs` from `fondation-store/src/usage.rs`, `src/listener.rs`)
- Move from remote: `usage_summary.rs`, `usage_limit.rs`, `usage_limits.rs`, `usage_limit_sources.rs`, `usage_prices.rs` stay in `fondation-remote` for now (they need the runtime); only the store part moves here.
- Modify: `crates/fondation-store/src/lib.rs` (remove the backfill at `FondationStore::open` and the two ledger writes inside the event transaction, around `usage_ledger::on_thread_upserted` and `usage_ledger::on_checkpoint`), `crates/fondationd/src/main.rs` (`fondation_remote::usage_summary::*` imports), `crates/fondation-remote/tests/usage_ledger_e2e.rs`

**Interfaces (produces):** `pub struct UsageListener { store: Arc<FondationStore> }` implementing `EventListener`; `pub fn backfill_once(store: &FondationStore) -> Result<usize, StoreError>` run with `spawn_blocking` after the runtime is ready; cursor in kv `ext/usage/cursor` (last applied event seq).

- [ ] **Step 1: Tests** in `listener.rs`: `ledger_failure_does_not_roll_back_event` (listener returns error, event still in `events`), `ledger_catches_up_from_cursor_after_restart` (apply 5 events, cursor 3, new listener replays 4..5, no duplicate rows: ledger key is `turn_id`), `backfill_runs_off_boot_path` (store `open` returns before backfill: no ledger rows right after open).
- [ ] **Step 2:** fail. **Step 3:** implement; the runtime calls listeners after commit (task 1.7a wires it; until then, `fondation-remote` calls `UsageListener::on_event` right after `append` in its event path).
- [ ] **Step 4:** `cargo test -p fondation-usage -p fondation-remote --test usage_ledger_e2e`, Gate R, perf (boot_ms must not grow). Gate A + Gate E: Mac `UsagePage` and iOS `MobileUsage` show the same totals as before on a copy of the real data dir (manual, screenshot both).
- [ ] **Step 5:** Commit `Usage: ledger leaves the core transaction (phase 1)`.

### Task 1.6: Bot guards leave the orchestrator

**Files:**
- Modify: `crates/fondation-orchestrator/src/lib.rs` (remove `is_bot_home_thread`, `is_bot_project`, `guard_bot_home_thread` and their call in `decide`; the default-project picker takes `reserved: &dyn Fn(&str) -> bool`), `crates/fondation-orchestrator/src/error.rs` (keep the error variants: wire strings must not change)
- Create: `crates/fondation-bots/src/guard.rs` (`pub struct BotHomeGuard; impl CommandGuard`, `impl Namespaces` with `"prj_bot_"` and the bot card prefix)
- Modify: dispatch site in `crates/fondation-remote/src/lib.rs` (`api_dispatch` and the WS dispatch: run `hooks.guard` before `decide`), tests that used the orchestrator functions

- [ ] **Step 1: Tests:** move the existing bot-home guard tests to `guard.rs` unchanged in assertions; add `decide_has_no_bot_knowledge` in orchestrator (`grep`-style test: `include_str!("lib.rs")` contains neither `"bot:"` nor `"prj_bot_"`).
- [ ] **Step 2:** fail. **Step 3:** implement. The refusal message strings stay byte-identical (`BotHomeThreadDelete`...), so clients show the same text.
- [ ] **Step 4:** `cargo test -p fondation-orchestrator -p fondation-bots -p fondation-remote --test bots_e2e`, Gate R.
- [ ] **Step 5:** Commit `Orchestrator: bot guards move to fondation-bots (phase 1)`.

### Task 1.7a: `fondation-runtime` crate with `FondationRuntime`

**Files:**
- Create: `crates/fondation-runtime/Cargo.toml` (deps: protocol, auth, orchestrator, store, git, pty, providers, mcp, update, ext-api; never bots, automations, usage, browser, jumpspace-policy), `src/lib.rs`, `src/runtime.rs`
- Move from `crates/fondation-remote/src/lib.rs`: `FondationRuntime` (struct, `new`, `until_shutdown`, `descriptor`, `pairing_payload`), `CommandOutputHub`, `LocationIndex`, `now_ms`, `current_rss_kb`, `detect_tailscale_ip_passive`, `environment_capabilities`
- Modify: `crates/fondation-remote/src/lib.rs` (`pub use fondation_runtime::{FondationRuntime, now_ms, ...}` so `crate::FondationRuntime` resolves everywhere), `crates/fondation-remote/src/bots_glue.rs` (bots runtime and bot host read from `rt.slots.get::<BotsRuntime>()` instead of the `bots` / `bot_host` fields)

**Interfaces (produces):** `FondationRuntime` gains `pub hooks: fondation_ext_api::Hooks` (registered before `serve_http`) and `pub slots: fondation_ext_api::Slots`; loses `bots` and `bot_host`. Inherent `impl FondationRuntime` blocks in `worktree_repositories.rs`, `worktree_repositories/ensure.rs`, `checkpoint_revert.rs`, `turn_effects.rs` become extension traits (`pub(crate) trait WorktreeOps`) or move with 1.7c.

- [ ] **Step 1: Test** `runtime_has_no_extension_deps` in `crates/fondation-runtime/tests/deps.rs`: parse `Cargo.toml` with `toml`, assert none of the forbidden crate names (Global Constraints list) appears.
- [ ] **Step 2:** fails. **Step 3:** move; `descriptor()` unchanged in output (golden test: `descriptor_json_is_unchanged` against a JSON snapshot taken before the move, ignoring `idle_rss_kb`).
- [ ] **Step 4:** Gate R (all `crates/fondation-remote/tests/*` must pass unchanged). Gate E quick lane.
- [ ] **Step 5:** Commit `Runtime: fondation-runtime holds FondationRuntime (phase 1)`.

### Task 1.7b: Server cluster moves to the runtime

**Files:** move `local_guard.rs` (+ `local_guard/`), `panic_guard.rs` (+ dir), `long_poll.rs`, `faults.rs`, `managed_policy.rs`, `observability.rs`, `wire_frames.rs`, `ws_outbound.rs`, `stream_deltas.rs`, `connection_scopes.rs`, `presence.rs`, and from `lib.rs`: `handle_ws`, `ws_binary_upgrade`, `ws_json_upgrade`, `recv_or_lag`, `serve_http`, `page_compression`, the core `api_*` handlers (health, diagnostics, pair, dispatch, threads, page, diff, search, project files, git status/refs, terminals, kv, settings, assets). Into `crates/fondation-runtime/src/server/`.

**Interfaces (produces):** `pub fn core_router(rt: Arc<FondationRuntime>) -> Router` (core routes only); `pub async fn serve_http(rt: Arc<FondationRuntime>, app: Router, addr: SocketAddr) -> io::Result<()>`; `fondation_remote::build_router(rt)` = `core_router(rt) + assembly merges + the same layer stack in the same order` (no_store, managed_policy, faults, trace, local_guard, panic_guard). `api_put_kv` asks `rt.hooks.kv_refused(key)` instead of naming bots.

- [ ] **Step 1: Test** `route_table_is_unchanged` in `crates/fondation-remote/tests/route_table.rs`: for a fixed list of ~60 paths (every `.route(` in today's `build_router` plus one per merged router), a request without token from loopback gets the same status as before the move (record the table first, commit the test before moving).
- [ ] **Step 2:** the test passes before the move (it is a characterization test). **Step 3:** move. **Step 4:** test still passes; Gate R; Gate E quick lane plus A2, A3, A4 (pairing, `local_guard`), E2, E2b (restart), E3 (network cut, `/ws` lag).
- [ ] **Step 5:** Commit `Runtime: HTTP/WS server cluster moves out of fondation-remote (phase 1)`.

### Task 1.7c: Thread cluster moves to the runtime

**Files:** move `turn_effects.rs`, `turn_queue.rs`, `turn_retry.rs`, `turn_watchdog.rs`, `turn_options.rs`, `thread_*.rs` (all but `thread_remote_agents.rs`), `timeline.rs`, `composer.rs`, `requests.rs`, `restart_resume.rs`, `boot_recovery.rs`, `store_reads.rs`, `store_unavailable.rs`, `item_ordinal.rs`, `command_ring.rs`, `checkpoint_revert.rs`, `force_stop.rs`, `child_approvals.rs`, `native_child_work.rs`, `agent_tokens.rs`, `mcp_bridge.rs` (+ dir), `mcp_tools_threads.rs` (+ dir), `worktree_*.rs`, `workspace_folder.rs`, `secret_requests.rs`, and the turn start code in `lib.rs` (session MCP block around `session_mcp: 'session:`).
Create: `crates/fondation-remote/src/assembly.rs`.

**Gate for every moved file:** `grep -n "fondation_bots\|bots_glue\|automations\|usage_\|agent_browser\|agent_devices\|device_connectors\|memory_backup\|widgets\|health::\|desktop\|sim_stream" <file>` prints nothing. Anything it prints becomes a hook call.

**Interfaces (produces):** `assembly::install(rt: &Arc<FondationRuntime>)` registers, in this order: `TurnDecorator` bots (from `bots_glue::session_for_turn`, `exclusive` when the bot turn is a webhook turn, Ruling I10), `SessionMcpProvider`s `browser`, `devices`, `device-connectors`, `onepass`, `memory`, `widgets`, `health`, `MessageInterceptor` bots, `KvGuard` bots, `Namespaces` bots, `CommandGuard` `BotHomeGuard`, `EventListener` `UsageListener`, automations listener. `fondationd/src/main.rs` calls it once before `serve_http`.

- [ ] **Step 1: Test** `session_mcp_order_is_unchanged` in `crates/fondation-remote/tests/session_mcp_order.rs`: a normal thread with every provider on lists server names in the order of today's code; a bot webhook turn lists only the bot's servers; a native turn lists none. Write it against the current code first (characterization), commit it, then move.
- [ ] **Step 2:** passes before the move. **Step 3:** move. **Step 4:** test passes; Gate R; Gate E nightly lane (all scenarios: the turn path is under every one).
- [ ] **Step 5:** Commit `Runtime: thread lifecycle moves out, extensions plug in through hooks (phase 1)`.

**Reste (2026-12-19, stopped here for v1 by decision: moving effect execution and the turn core right before production is high risk for no user-visible gain):**

- Done. The characterization tests `session_mcp_order` (f38aaa61) and `route_table` (5cc98e0f) pass after every step. The steps were:
  - Session MCP from hooks (14578c24, `session_hooks.rs`).
  - Bot guards as hooks (1b19970f, task 1.6).
  - Leaf modules (cbb25650).
  - Dispatch in the core (30880b16). `CoreRuntime::dispatch_command`: interceptors, then under the core `dispatch_lock` the managed policy, guards, decide, commit and event publish. The assembly's `DispatchExecutor` is `RemoteDispatch` in `dispatch_hooks.rs`. `MessageInterceptor::intercept_command` carries the room refusal and the bot inbox.
  - Moved to `fondation_runtime::thread`, as `CoreRuntime` methods or with `CoreRuntime` routers. Remote keeps one-line shims.
    - dc905cd0: timeline, retry, links, secret requests, child approvals, native child work.
    - 41afe027: `commit_projection`, `report`, requests, force stop, watchdog.
    - 555226a6: no-project, worktree setup and layout, workspace folder.
    - c8588a95: worktree gates, project and worktree repositories, task folder, worktree migration.
- Still in `fondation-remote`. These files depend on each other and on `FondationRuntime::execute_effect` (lib.rs):
  - `turn_effects.rs`, `turn_queue.rs`, `restart_resume.rs` (the `lifecycle` field), `boot_recovery.rs`.
  - `thread_goals.rs` (`bots_team_host`), `thread_merge_back.rs`, `thread_titles.rs` (`secret_providers` reads `device_connectors`), `thread_handoff.rs` (`peer_tokens`), `thread_bulk.rs`.
  - `checkpoint_revert.rs` (`git_scope` calls the `api_git_*` handlers of lib.rs), `composer.rs` (its test merges the activity router), `agent_tokens.rs`, `mcp_bridge.rs`, `mcp_tools_threads.rs`, `turn_options.rs` (tests only).
  - In lib.rs: the turn start, `execute_effect`, `wire_frames`, the WS handlers, `serve_http` and the core `api_*` handlers.
  - `assembly::install` was not created. Hooks are registered from `FondationRuntime::new` through `ExtensionRegistry::add_hooks`: `session_hooks::install`, `fondation_bots::guard::install`, `dispatch_hooks::install`.
- Next step: effect execution moves to the core, and `RemoteDispatch::after` shrinks to the post-hooks. It needs these hooks (ext-api, additive):
  - **Native bot turn.** A `TurnRunner` hook (`fn runs(&self, provider_instance_id) -> bool`, `async fn run(&self, effect)`) lets `bots_native` own `StartProviderTurn` for `NATIVE_INSTANCE_ID`. The core then skips its panic guard and orphaned-run end for those turns, as `RemoteDispatch::after` does today.
  - **Linked threads.** An item hook on provider reports (`fn on_provider_item(&self, item: &TurnItem)`, called before `report_provider_item` dispatches) for `linked_threads::ensure_link_targets`.
  - The settle, closed-run rows and title post-hooks move with `auto_settle`, `boot_recovery` and `thread_titles`. `restart_resume::Lifecycle` becomes a core field.
  - Gate per moved file: the grep above stays empty. Before the commit: `route_table`, `session_mcp_order`, the runtime, remote and fondationd suites, then the Gate E nightly lane.

### Task 1.8: Bounded provider events (C3)

**Files:** `crates/fondation-providers/src/{lib.rs,acp.rs,claude.rs,codex.rs,replay.rs}` (`mpsc::UnboundedSender<ProviderEvent>` to `mpsc::Sender<ProviderEvent>`), the channel creation site (`grep -rn "unbounded_channel" crates/fondation-remote/src`).

- [ ] **Step 1: Test** `slow_consumer_backpressures_without_loss` in `crates/fondation-providers/src/replay.rs` tests: capacity 8, replay adapter emits 1000 events, consumer sleeps 1 ms every 100; received count == 1000, order kept.
- [ ] **Step 2:** fails (type mismatch). **Step 3:** capacity `PROVIDER_EVENT_CAPACITY = 1024`, `send().await`; the stdout reader awaits, so the CLI blocks on its pipe instead of the daemon growing memory. Keep `MAX_LINE_BYTES`.
- [ ] **Step 4:** Gate R; `cargo test -p fondation-remote --test chat_chaos_e2e --test stream_deltas_ws`; Gate E B2, B4, B6, H3.
- [ ] **Step 5:** Commit `Providers: bounded event channel (phase 1, C3)`.

### Task 1.9: Heavy boot work off the async runtime (C9 part 2)

**Files:** `crates/fondationd/src/main.rs` (index rebuild, worktree migration, provider account seeding, `migrate_clear_values` move to `spawn_blocking` after the listener is bound), `crates/fondationd/src/bench.rs` (unchanged measure).

- [ ] **Step 1: Test** `listener_answers_health_before_index_rebuild_ends` in `crates/fondationd/tests/boot_order.rs`: data dir with a deleted `search_index`, start daemon, `GET /api/health` answers 200 within 500 ms while `search_index` rebuild is still running (diagnostics `search_rebuilding: true`).
- [ ] **Step 2:** fails. **Step 3:** implement. **Step 4:** Gate R, perf (`boot_ms` <= 160). **Step 5:** Commit `Daemon: boot work leaves the async runtime (phase 1, C9)`.

### Task 1.10: Core dependency gate becomes blocking

**Files:** `scripts/check-core-deps.sh` (check `cargo tree -p fondation-runtime -p fondation-store -p fondation-orchestrator -p fondation-protocol`; `fondationd` is allowed to link bundled extensions), `perf-budgets.toml` (`[core] forbidden_crates = [...]` as in Global Constraints, replaces `extension_crates`), `.github/workflows/ci.yml` (`scripts/check-core-deps.sh --strict` in the Rust job).

- [ ] **Step 1: Test:** add `fondation-bots` to `fondation-runtime/Cargo.toml` locally, `scripts/check-core-deps.sh --strict` exits 1; remove it, exits 0.
- [ ] **Step 2-4:** implement, Gate R. **Step 5:** Commit `CI: core dependency check is blocking (phase 1)`.

**Phase 1 parallel waves:**
- Wave A: 1.1, 1.2, 1.8, 1.9 (disjoint crates).
- Wave B (after 1.1 and 1.2): 1.3, 1.4, 1.6 (1.3 and 1.6 both add a `mod` line to `fondation-bots/src/lib.rs`, the allowed exception).
- Wave C: 1.5 (edits the store's event transaction body).
- Wave D: 1.7a, then 1.7b, then 1.7c (sequential: all edit `remote/src/lib.rs`).
- Wave E: 1.10.

---

## Phase 2: Daemon extension host (tier A and tier B)

Result: Automations runs as a tier A extension, `fondation-ext-echo` runs as a tier B extension, both listed by `GET /api/extensions`.

### Task 2.1: `Manifest`

**Files:** Create `crates/fondation-ext-api/src/manifest.rs`, `crates/fondation-ext-api/tests/fixtures/{jumpspace,echo,bad_tier}.toml`; modify `crates/fondation-ext-api/Cargo.toml` (`toml`, `semver`).

**Interfaces (produces):**
```rust
pub struct Manifest { pub id: String, pub name: String, pub version: semver::Version, pub summary: String, pub publisher: String, pub min_core: semver::VersionReq, pub tier: Tier, pub default_enabled: bool, pub removable: bool, pub legacy_routes: Vec<String>, pub permissions: Permissions, pub resources: Resources, pub daemon: Option<DaemonPart>, pub contributes: Contributions }
pub enum Tier { Builtin, Declarative, Web }
pub struct Permissions { pub screen_capture: bool, pub input_injection: bool, pub network: Vec<String>, pub filesystem: Vec<String>, pub processes: bool, pub agent_tools: bool }
pub struct Resources { pub max_memory_mb: u32, pub max_cpu_percent: u32, pub idle_shutdown_s: u32 }
pub struct DaemonPart { pub command: String, pub activation: Vec<String> }
pub struct Contribution { pub id: String, pub title: String, pub platforms: Vec<String>, pub placement: Option<String> }
pub struct Contributions { pub surface: Vec<Contribution>, pub settings: Vec<Contribution>, pub main_page: Vec<Contribution>, pub launcher: Vec<Contribution>, pub notice: Vec<Contribution> }
impl Manifest { pub fn parse(toml: &str) -> Result<Manifest, ManifestError>; }
```
Fields and defaults: audit section 6.3, plus `default_enabled` (default `false`), `removable` (default `true`), `legacy_routes` (default empty).

- [ ] **Step 1: Tests:** `parses_jumpspace_manifest` (id `dev.fondation.jumpspace`, tier Builtin, `screen_capture` and `input_injection` true, surface `remote-desktop` on `["ios","ipados"]`), `rejects_unknown_tier`, `legacy_routes_only_for_builtin` (declarative + legacy_routes: `ManifestError::LegacyRoutesNotAllowed`), `id_must_be_reverse_dns` (`"jumpspace"` refused).
- [ ] **Step 2-4:** fail, implement, `cargo test -p fondation-ext-api`, Gate R. **Step 5:** Commit `Extensions: manifest (phase 2)`.

### Task 2.2: `Extension` trait, registry, `HostHandle`

**Files:** Create `crates/fondation-ext-api/src/extension.rs`; create `crates/fondation-runtime/src/ext_host/{mod.rs,registry.rs,host_handle.rs,tests.rs}`.

**Interfaces (produces):**
```rust
pub trait Extension: Send + Sync {
    fn manifest(&self) -> &Manifest;
    fn router(&self, host: HostHandle) -> Option<axum::Router>;          // mounted at /ext/{id} and at each legacy route
    fn legacy_status_stub(&self) -> Option<(String, serde_json::Value)> { None } // (path, body) served while disabled
    fn hooks(&self, host: &HostHandle, hooks: &mut Hooks) {}            // guards, session MCP, listeners
    fn start(&self, host: HostHandle, cancel: CancellationToken) {}
    fn stop(&self) {}
}
pub struct HostHandle { /* ext id, Arc<FondationRuntime> */ }
impl HostHandle { pub fn kv_get(&self, key: &str) -> Result<Option<Value>>; pub fn kv_put(&self, key: &str, v: &Value) -> Result<()>; /* keys under ext/{id}/ only */ pub fn dispatch(&self, cmd: OrchestrationCommand) -> Result<..>; pub fn emit_timeline_item(&self, thread_id: &str, item: DynamicToolItem) -> Result<()>; pub fn data_dir(&self) -> PathBuf; pub fn services(&self) -> &Slots; }
pub struct ExtensionRegistry;
impl ExtensionRegistry { pub fn register(&self, ext: Arc<dyn Extension>) -> Result<(), RegistryError>; pub fn set_enabled(&self, id: &str, on: bool) -> Result<(), RegistryError>; pub fn is_enabled(&self, id: &str) -> bool; pub fn list(&self) -> Vec<ExtensionState>; pub fn router(&self) -> Router; }
```
Enabled state: kv `core/ext/{id}/enabled`, missing means `manifest.default_enabled`. Disabled: `stop()`, child `CancellationToken` cancelled, every route of the extension answers 404 `{"error":"extension_disabled","extension":"<id>"}` except the `legacy_status_stub` path, which answers 200 with its body. `FondationRuntime` gains `pub extensions: ExtensionRegistry`.

- [ ] **Step 1: Tests** in `ext_host/tests.rs` with a `FakeExt`: `default_enabled_follows_manifest`, `disable_cancels_start_token_and_404s_routes`, `legacy_route_and_ext_route_reach_same_handler`, `disabled_serves_status_stub_only`, `enabled_state_survives_restart` (reopen store), `kv_outside_prefix_is_refused`, `duplicate_id_refused`.
- [ ] **Step 2-4:** fail, implement, Gate R. **Step 5:** Commit `Extensions: registry and host handle (phase 2)`.

### Task 2.3: `/api/extensions` and the descriptor

**Files:** Create `crates/fondation-runtime/src/ext_host/routes.rs`; modify `crates/fondation-protocol/src/lib.rs` (`ExtensionDescriptor` gains `#[serde(default = "yes")] enabled: bool`, `#[serde(default)] builtin: bool`), `crates/fondation-protocol/src/compat_tests.rs`, `crates/fondation-runtime/src/runtime.rs` (`descriptor().extensions` from the registry), `crates/fondation-runtime/src/server/managed_policy.rs` (`extensions.allow` / `extensions.deny`), `apple/Packages/FondationKit/Sources/FondationKit/Models.swift` (`ExtensionDescriptor.enabled: Bool?`, `builtin: Bool?`).

**Interfaces (produces):**
- `GET /api/extensions` -> `{"extensions":[{"id","name","version","summary","tier","builtin","removable","enabled","can_toggle","policy":"allowed"|"forced_on"|"forced_off","permissions":{...},"contributes":{...},"state":"running"|"stopped"|"tripped"}]}`
- `PUT /api/extensions/{id}` `{"enabled": bool}` -> 200 with the entry, 403 `extension_toggle_mac_only` through the Connect tunnel or without the API token when the manifest asks `screen_capture` or `input_injection`, 409 `extension_policy` when managed policy forces it, 404 unknown id. `can_toggle` reflects these rules for the caller.

- [ ] **Step 1: Tests:** protocol `extension_enabled_defaults_true_for_old_peers`; runtime `put_toggle_refused_through_tunnel_for_screen_capture`, `policy_deny_forces_off_and_409s`, `descriptor_lists_registered_extensions`; Swift `ExtensionDescriptorTests.decodesWithoutEnabled` in `apple/Packages/FondationKit/Tests/FondationKitTests/`.
- [ ] **Step 2-4:** fail, implement, Gate R, Gate A. **Step 5:** Commit `Extensions: list and toggle API, enabled flag in the descriptor (phase 2)`.

### Task 2.4: Circuit breaker

**Files:** Create `crates/fondation-ext-api/src/breaker.rs`.

**Interfaces:** `pub struct Breaker { window: Duration, max: u32 }` with `Breaker::default()` = 3 failures in 5 min; `fn record_failure(&mut self, now: Instant) -> Trip { Ok | Tripped }`; `fn reset(&mut self)`.

- [ ] **Step 1: Tests:** `three_failures_in_five_minutes_trip`, `failures_spread_over_six_minutes_do_not_trip`, `reset_clears`. **Step 2-4:** fail, implement, Gate R. **Step 5:** Commit `Extensions: circuit breaker (phase 2)`.

### Task 2.5: Tier B process adapter and `fondation-ext-echo`

**Files:** Create `crates/fondation-runtime/src/ext_host/{process.rs,rpc.rs,limits.rs}`, `crates/fondation-ext-echo/` (bin + `manifest.toml`, `publish = false`, excluded from release packaging), `crates/fondation-runtime/tests/tier_b_echo.rs`.

**Interfaces (produces):** JSON-RPC 2.0, one JSON object per line over stdio. Host to extension: `initialize {core_version, ext_id, data_dir}`, `ui.render {contribution_id, platform}` -> `UINode` (task 3.7a), `action.invoke {contribution_id, action_id, values}`, `event {seq, event}`, `shutdown`. Extension to host: `kv.get`, `kv.put`, `timeline.emit`, `approval.request {title, detail}` (same approval card path as agents). `ProcessExtension::from_manifest(dir) -> Arc<dyn Extension>`; spawn on first activation (`on_ui_open:<id>`), stop after `idle_shutdown_s`, kill and count a failure when RSS > `max_memory_mb` (sampled every 5 s with `proc_pid_rusage`, only while running), breaker from 2.4, `state: "tripped"` and an `AppNotice` source `extension_tripped`. Requests to the extension time out after 5 s.

- [ ] **Step 1: Tests** in `tier_b_echo.rs`: `echo_renders_surface` (`ui.render` returns a `text` node with `"hello from echo"`), `echo_kv_roundtrip_stays_in_prefix`, `idle_shutdown_stops_process` (idle 1 s), `crash_three_times_trips_breaker` (`ECHO_CRASH=1`), `memory_limit_kills` (`ECHO_ALLOC_MB=200`, limit 50), `approval_request_creates_card`.
- [ ] **Step 2-4:** fail, implement, Gate R, perf (`idle_cpu_pct` unchanged: no sampling without a running tier B process). **Step 5:** Commit `Extensions: out-of-process tier B host and echo test extension (phase 2)`.

### Task 2.6: Automations becomes a tier A extension

**Files:** Create `crates/fondation-automations/src/extension.rs`, `crates/fondation-automations/manifest.toml` (`id = "dev.fondation.automations"`, tier builtin, `default_enabled = true`, `removable = false`, `legacy_routes = ["/api/automations"]`, main page contribution `automations` on macos and ios); move `crates/fondation-remote/src/automations_glue.rs` into it (it now depends on `fondation-runtime`, never the reverse); modify `crates/fondation-remote/src/{lib.rs,activity.rs,schedule_options.rs}` (drop the direct calls; activity and schedules read automations through an `EventListener` or the HTTP route), `crates/fondation-remote/src/assembly.rs`, `crates/fondationd/src/bundled.rs` (create: `pub fn bundled() -> Vec<Arc<dyn Extension>>`).

- [ ] **Step 1: Tests:** existing automations tests pass unchanged; new `automations_routes_identical_through_extension` (GET `/api/automations` before and after: same JSON); `disabled_automations_stop_scheduler` (no run fires while disabled, resumes after enable).
- [ ] **Step 2-4:** fail, implement, Gate R, Gate A (Mac `AutomationPage`, iOS `MobileAutomations` build and load), Gate E quick lane. **Step 5:** Commit `Automations: first tier A extension (phase 2)`.

**Phase 2 parallel waves:**
- Wave A: 2.1, 2.4 (separate new files in `fondation-ext-api`).
- Wave B: 2.2.
- Wave C: 2.3, 2.5, 2.6 (2.3: protocol, routes, policy, Swift model; 2.5: process adapter, echo crate; 2.6: automations crate, remote assembly, `fondationd/src/bundled.rs`).

---

## Phase 3: UI registries, declarative renderer, store split

Result: no `enum RightSurface`, no `enum MobileSurface`, no `enum SettingsPage`, no `enum MainPage`, no `enum MobilePage` in the apps; the echo extension's surface renders natively on Mac and iPhone with no echo-specific Swift code.

### Task 3.1: `ExtensionCatalog`

**Files:** Create `apple/Packages/FondationKit/Sources/FondationKit/Extensions/ExtensionCatalog.swift`, `Extensions/ExtensionAPI.swift`; test `apple/Packages/FondationKit/Tests/FondationKitTests/ExtensionCatalogTests.swift`.

**Interfaces (produces):**
```swift
public struct ExtensionInfo: Codable, Sendable, Identifiable, Equatable { public let id, name, version, summary, tier: String; public let builtin, removable, enabled, canToggle: Bool; public let policy, state: String; public let permissions: ExtensionPermissions; public let contributes: ExtensionContributions }
@MainActor @Observable public final class ExtensionCatalog {
    public static let shared: ExtensionCatalog
    public weak var api: FondationStoreViewModel?   // reset on baseURL change, like AutomationsStore
    public private(set) var extensions: [ExtensionInfo]
    public private(set) var legacy: Bool             // daemon has no /api/extensions
    public func reload() async
    public func isEnabled(_ id: String) -> Bool      // legacy: true for ids in LegacyExtensions.assumedPresent
    public func setEnabled(_ id: String, _ on: Bool) async throws
}
```
Reload on connect, on `environment` change and on the live `extension.*` notice; no polling timer.

- [ ] **Step 1: Tests:** `decodesExtensionsList`, `catalogFallsBackToLegacyProbeWithoutExtensionsList` (404 on `/api/extensions`: `legacy == true`, `isEnabled("dev.fondation.jumpspace") == true`), `resetsOnEnvironmentSwitch`, `setEnabledSurfaces403AsMacOnly`.
- [ ] **Step 2:** `swift test --filter ExtensionCatalogTests` fails. **Step 3:** implement through `daemonData(for:)` (no `URLSession.shared`). **Step 4:** passes; Gate A. **Step 5:** Commit `FondationKit: extension catalog (phase 3)`.

### Task 3.2: Contribution registry

**Files:** Create `apple/Packages/FondationKit/Sources/FondationKit/Extensions/{ContributionRegistry.swift,SurfaceDescriptor.swift,SettingsPageDescriptor.swift,MainPageDescriptor.swift,LauncherDescriptor.swift}`; test `ContributionRegistryTests.swift`.

**Interfaces (produces):**
```swift
public enum UIPlatform: String, Sendable { case macos, ios, ipados }
public struct SurfaceDescriptor: Hashable, Identifiable, Sendable { public let id: String /* persisted key */; public let title: String; public let shortcutLetter: String?; public let fIcon: String; public let sfSymbol: String; public let extensionId: String? /* nil = core */; public let platforms: Set<UIPlatform>; public let order: Int }
public struct SettingsPageDescriptor { id, title, navTitle, symbol, destination: String, advancedOnly: Bool, extensionId: String?, keywords: [String], order: Int }
public struct MainPageDescriptor { id, title, symbol, extensionId: String?, platforms, order }
public enum LauncherPlacement: String, Sendable { case chatsHeader, chatsList, computersRow, macMenuBar }
public struct LauncherDescriptor { id, title, symbol, placement: LauncherPlacement, extensionId: String?, platforms }
@MainActor public final class ContributionRegistry {
    public static let shared: ContributionRegistry
    public func register(surface: SurfaceDescriptor, view: @escaping @MainActor (SurfaceContext) -> AnyView)
    public func register(settingsPage: SettingsPageDescriptor, view: @escaping @MainActor (SettingsContext) -> AnyView)
    public func register(mainPage: MainPageDescriptor, view: @escaping @MainActor (PageContext) -> AnyView)
    public func register(launcher: LauncherDescriptor, view: @escaping @MainActor (LauncherContext) -> AnyView)
    public func surfaces(_ p: UIPlatform, catalog: ExtensionCatalog) -> [SurfaceDescriptor]   // core + enabled extensions, sorted by order
    // same for settingsPages / mainPages / launchers(placement:)
}
```
Duplicate id: `assertionFailure` in debug, first registration kept.

- [ ] **Step 1: Tests:** `disabledExtensionContributionsAreHidden`, `coreContributionsAlwaysListed`, `orderIsStable`, `platformFilter`, `duplicateIdKeepsFirst`.
- [ ] **Step 2-4:** fail, implement, Gate A. **Step 5:** Commit `FondationKit: contribution registry (phase 3)`.

### Task 3.3: Mac `RightSurface` becomes registry data

**Files:** Modify `apple/Apps/FondationMac/Sources/RightSurface.swift` (becomes `typealias RightSurface = SurfaceDescriptor` plus `extension SurfaceDescriptor { static let browser = ..., terminal, files, diff, pullRequest, linkedItems, device, sideChat, subagents }` and `static func registerMacCore()`), `PanelTabStrip.swift`, `PanelSurfaceLauncher.swift`, `ProactivePanelOpener.swift`, `FondationMacApp.swift` (each `switch` on `RightSurface` becomes a registry lookup; `CaseIterable` uses become `ContributionRegistry.shared.surfaces(.macos, catalog:)`); test `apple/Packages/FondationKit/Tests/FondationKitTests/MacSurfaceKeysTests.swift` (the static descriptors live in Kit under `Extensions/CoreSurfaces.swift` so they are testable; move them there).

- [ ] **Step 1: Test** `builtinSurfaceKeysAndLettersAreStable`: keys `["browser","terminal","files","diff","pr","linked","mdevice","sidechat","agents"]`, letters `R,T,F,D,P,L,M,S,G`, titles equal today's `rawValue`s.
- [ ] **Step 2-4:** fail, implement, Gate A. Gate E: D1 (diff panel), D4 (terminal), D5 (files), G4 (keyboard only: ⌥⌘ letters). Manual: an existing Mac profile reopens with the same panel tabs.
- [ ] **Step 5:** Commit `Mac: right panel surfaces come from the registry (phase 3)`.

### Task 3.4: iOS `MobileSurface` becomes registry data

**Files:** `apple/Apps/FondationMobile/Sources/FondationMobileApp.swift` (enum at line 5), `MobilePanels.swift`, `MobileShell.swift` (the `extension MobileSurface` near `enum MobilePage`), `Pad/PadNavigationModel.swift`; core descriptors in `apple/Packages/FondationKit/Sources/FondationKit/Extensions/CoreSurfaces.swift` (shared with 3.3: 3.3 creates the file, 3.4 appends the iOS block; see waves); test `apple/Apps/FondationMobile/UnitTests/MobileSurfaceKeysTests.swift`.

- [ ] **Step 1: Test** `mobileSurfaceKeysAreStable`: `["diff","files","terminal","pr","browser","devices","sideChat"]`, labels unchanged.
- [ ] **Step 2-4:** fail, implement, Gate A, iOS unit tests (`xcodebuild test -scheme FondationMobile -destination 'platform=iOS Simulator,name=iPhone'`). Gate E: D1, D5, G3 (a11y audit), G5.
- [ ] **Step 5:** Commit `iOS: panel surfaces come from the registry (phase 3)`.

### Task 3.5: Mac settings pages and destinations from the registry

**Files:** `apple/Apps/FondationMac/Sources/SettingsRootView.swift` (`enum SettingsPage`, `enum SettingsDestination`), `SettingsPages*.swift` call sites of `SettingsPage.<case>`, core descriptors in Kit `Extensions/CoreSettingsPages.swift`. New destination `extensions` ("Extensions", symbol `puzzlepiece.extension`), empty until 4.1 fills it. Test `apple/Packages/FondationKit/Tests/FondationKitTests/SettingsPageIdsTests.swift`.

- [ ] **Step 1: Test** `settingsPageIdsAndNavTitlesAreStable` (every current `rawValue`, `navTitle` in simple and advanced mode, `symbol`, and `members(advanced:)` per destination are equal to a table copied from today's code).
- [ ] **Step 2-4:** fail, implement, Gate A. Gate E: A2 (Settings > About > Mobile app), G4. **Step 5:** Commit `Mac: settings pages come from the registry (phase 3)`.

### Task 3.6: Main pages (Mac `MainPage`, iOS `MobilePage`)

**Files:** `apple/Apps/FondationMac/Sources/FondationMacSupportTypes.swift` (`enum MainPage`), `FondationMacApp.swift` (main page switch), `apple/Apps/FondationMobile/Sources/MobileShell.swift` (`enum MobilePage`), Kit `Extensions/CoreMainPages.swift`. Automations registers its main page from `AutomationsUI.swift` with `extensionId: "dev.fondation.automations"`.

- [ ] **Step 1: Test** `mainPageIdsAreStable` (Kit): `pullRequests, issues, usage, workflows, health, bot, automation` (Mac) and `settings, pullRequests, issues, usage` (iOS); `automationPageHiddenWhenExtensionDisabled`.
- [ ] **Step 2-4:** fail, implement, Gate A, Gate E quick lane. **Step 5:** Commit `Apps: main pages come from the registry (phase 3)`.

### Task 3.7a: Declarative UI schema (Rust)

**Files:** Create `crates/fondation-protocol/src/ext_ui.rs` (+ `mod` line), tests in the same file.

**Interfaces (produces):**
```rust
#[serde(tag = "type", rename_all = "snake_case")]
pub enum UINode { Text { text: String, style: Option<String> }, List { items: Vec<UINode> }, Form { id: String, fields: Vec<FormField>, submit: Action }, Button { title: String, action: Action, role: Option<String> }, TimeChart { series: Vec<Series>, unit: Option<String> }, Gauge { value: f64, min: f64, max: f64, label: String }, Table { columns: Vec<String>, rows: Vec<Vec<String>> }, Image { asset_url: String, alt: String }, VideoStream { stream_url: String, codec_hint: Option<String> }, ApprovalCard { request_id: String }, Stack { axis: Axis, children: Vec<UINode> }, #[serde(other)] Unknown }
pub struct Action { pub id: String }
```
- [ ] **Step 1: Tests:** `unknown_node_decodes_as_unknown`, JSON round trip per variant. **Step 2-4:** fail, implement, Gate R. **Step 5:** Commit `Protocol: declarative extension UI nodes (phase 3)`.

### Task 3.7b: Declarative renderer (Swift)

**Files:** Create `apple/Packages/FondationKit/Sources/FondationKit/Declarative/{UINode.swift,DeclarativeView.swift,DeclarativeSurface.swift,VideoStreamRenderer.swift}`; test `DeclarativeNodeTests.swift`. Fixtures shared with 3.7a: `apple/Packages/FondationKit/Tests/FondationKitTests/Fixtures/ui_nodes.json` (generated by a 3.7a test with `FONDATION_WRITE_FIXTURES=1`).

**Interfaces:** `public indirect enum UINode: Decodable` mirroring 3.7a with `.unknown`; `public struct DeclarativeView: View { init(node: UINode, onAction: @escaping (String, [String: String]) -> Void) }`; `public protocol VideoStreamRenderer { @MainActor func makeView(url: URL) -> AnyView }` registered in `ContributionRegistry.shared.videoRenderer` (Jumpspace sets it in 5.4; until then a "Video unavailable" placeholder); `DeclarativeSurface` fetches `GET /ext/{id}/ui/{contribution}` and posts actions to `POST /ext/{id}/actions/{action}`. Timecharts use Swift Charts; approval cards reuse `ApprovalCard`.

- [ ] **Step 1: Tests:** `decodesEverySharedFixture`, `unknownNodeRendersPlaceholder`, `actionCallbackCarriesFormValues` (view model level, no snapshot).
- [ ] **Step 2-4:** fail, implement, Gate A. Gate E: new scenario **X1** (below). **Step 5:** Commit `FondationKit: native renderer for declarative extensions (phase 3)`.

**Scenario X1** (`scripts/e2e-user/scenarios/X1.yaml`, lane nightly, devices mac and ios): daemon started with `FONDATION_DEV_EXTENSIONS=<repo>/crates/fondation-ext-echo` (debug builds only); Mac opens the "+" launcher, picks "Echo", `visible: "fd.declarative.text"` with value `hello from echo`; iOS opens the panel surface list, same check; Mac taps `fd.declarative.button.ping`, `check` that `GET /ext/dev.fondation.echo/state` reports `pings == 1`.

### Task 3.8: File previewers behind a registry

**Files:** Create `apple/Packages/FondationKit/Sources/FondationKit/Previewers/{FilePreviewer.swift,BuiltinPreviewers.swift}`; modify `SurfaceViews.swift` (the extension dispatch around `isPDF` / `isImage` / `richKind`, the preview `switch`); test `FilePreviewerRegistryTests.swift`.

**Interfaces:** audit section 7.2 `protocol FilePreviewer { var id: String; func score(for: FileRef) -> Int; func makeView(file:mode:) -> AnyView; var maxBytes: Int64 }`; registry picks the highest score, ties broken by registration order. Same formats and same choices as today: no QuickLook, AVKit or RealityKit (phase 6).

- [ ] **Step 1: Test** `registryMatchesLegacyDispatch`: for 40 sample names (`a.png`, `b.pdf`, `c.mmd`, `d.csv`, `e.xlsx`, `f.ipynb`, `g.sqlite`, `h.bin`...) the chosen previewer id equals what the old functions returned (table built from today's code before the change).
- [ ] **Step 2-4:** fail, implement, Gate A (shrinks `SurfaceViews.swift`: run `scripts/check-file-size.sh --update` only if it went down). Gate E: D5. **Step 5:** Commit `FondationKit: file previewer registry (phase 3)`.

### Task 3.9: Extension stores split from `FondationStoreViewModel`

**Files:** Create `apple/Packages/FondationKit/Sources/FondationKit/Extensions/ExtensionStore.swift`; modify `FondationAPI.swift` (`public let extensionStores: ExtensionStores`, reset on `baseURL` change, fan out live events), `AutomationsStore.swift` (adopts `ExtensionStore`, drops its own `weak var api` reset logic); test `ExtensionStoreTests.swift`.

**Interfaces:** `@MainActor public protocol ExtensionStore: AnyObject { static var extensionId: String { get }; func attach(_ core: FondationStoreViewModel); func reset(); func handle(event: [String: Any]) }`; `public final class ExtensionStores { func register(_ s: any ExtensionStore); func store<T: ExtensionStore>(_: T.Type) -> T? }`.

- [ ] **Step 1: Tests:** `environmentSwitchResetsExtensionStores`, `eventsFanOutOnlyToEnabledExtensions`.
- [ ] **Step 2-4:** fail, implement, Gate A, Gate E E6 (two daemons). **Step 5:** Commit `FondationKit: extension stores beside the core store (phase 3)`.

**Phase 3 parallel waves:**
- Wave A: 3.1, 3.2, 3.7a.
- Wave B: 3.3 (creates `CoreSurfaces.swift`), 3.5, 3.7b, 3.8, 3.9.
- Wave C: 3.4 (appends to `CoreSurfaces.swift`, edits `MobileShell.swift`), then 3.6 (edits `MobileShell.swift` and `FondationMacApp.swift`, both touched earlier).

---

## Phase 4: Minimal Extensions page and bundled extensions

Result: Settings > Extensions on Mac and iPhone lists the bundled extensions (Automations now, Jumpspace after phase 5), each with its permissions and an on/off switch. No install, uninstall, update or library.

### Task 4.1: Bundled list and first-run defaults (daemon)

**Files:** `crates/fondationd/src/bundled.rs` (each bundled extension with `default_enabled`), `crates/fondation-runtime/src/ext_host/registry.rs` (`register_bundled`: refuses `removable = true`, so a bundled extension never shows an uninstall action), `crates/fondationd/tests/bundled.rs`.

- [ ] **Step 1: Tests:** `fresh_data_dir_has_bundled_extensions_enabled_by_default`, `bundled_extension_is_not_removable`, `user_disable_survives_daemon_upgrade` (kv written, new binary with the same bundled list, still disabled).
- [ ] **Step 2-4:** fail, implement, Gate R. **Step 5:** Commit `Extensions: bundled list, enabled by default (phase 4)`.

### Task 4.2: Mac Settings > Extensions

**Files:** Create `apple/Apps/FondationMac/Sources/SettingsExtensions.swift` (registered as the `extensions` settings page of destination `extensions`); modify `scripts/e2e-user/CONTRACT.md` (ids below).

UI: one row per extension: icon, name, version, "Built in" badge, summary, switch (disabled with the policy reason when `policy != "allowed"`), disclosure with the permission list in plain words ("Record the screen", "Control the mouse and keyboard", "Local network and Connect relay"...), state line when `tripped` ("Stopped after repeated crashes" + "Restart" = toggle off then on). Ids: `fd.settings.page.extensions`, `fd.extensions.row.<id>` (value `enabled` | `disabled`), `fd.extensions.toggle.<id>`, `fd.extensions.permissions.<id>`.

- [ ] **Step 1: Test** (Kit, view model): `ExtensionRowModelTests.permissionWordsForJumpspaceManifest`, `toggleDisabledWhenPolicyForces`.
- [ ] **Step 2-4:** fail, implement, Gate A, Gate E EXT1 (below). **Step 5:** Commit `Mac: Extensions settings page (phase 4)`.

### Task 4.3: iOS Settings > Extensions

**Files:** Create `apple/Apps/FondationMobile/Sources/MobileSettingsExtensions.swift`; modify `MobileSettingsHome.swift` / `MobileSettingsPages.swift` (one entry "Extensions" under the connected Mac), `MobileSettingsSearchTerms.swift`.

UI: same rows as 4.2 for the connected Mac's extensions; the switch shows only when `can_toggle` (for Jumpspace through Connect it does not: text "Change this on the Mac"). Same ids as 4.2.

- [ ] **Step 1: Test** `apple/Apps/FondationMobile/UnitTests/MobileExtensionsTests.swift`: `toggleHiddenWhenCannotToggle`, `legacyDaemonShowsNoExtensionsPage` (catalog `legacy == true`: entry hidden, nothing else changes).
- [ ] **Step 2-4:** fail, implement, Gate A, iOS unit tests, Gate E EXT1, G1 (Dynamic Type), G3 (a11y audit on the new page: add it to G3's screen list). **Step 5:** Commit `iOS: Extensions settings page (phase 4)`.

### Task 4.4: e2e support and scenario EXT1

**Files:** `scripts/e2e-user/run.mjs` (daemon step `api: { method, path, body, as }` that uses the bench daemon's token and stores the JSON answer in `vars[as]`), `scripts/e2e-user/scenarios/EXT1.yaml`, `scripts/e2e-user/CONTRACT.md`.

**Scenario EXT1** (lane quick and nightly, devices mac and ios): Mac `key: cmd+,`, `tap: fd.settings.page.extensions`, `value: fd.extensions.row.dev.fondation.automations equals enabled`; `tap: fd.extensions.toggle.dev.fondation.automations`; daemon `api GET /api/extensions` and `check` automations `enabled == false`; iOS opens Settings > Extensions, `value` shows `disabled` within 5 s; Mac toggles back on; both show `enabled`; teardown re-enables.

- [ ] **Step 1:** write EXT1, run it: fails (no page) before 4.2 lands, passes after. **Step 2:** Gate E quick lane. **Step 3:** Commit `E2E: extensions page scenario (phase 4)`.

**Phase 4 parallel waves:**
- Wave A: 4.1, 4.2, 4.3 (Rust; Mac file; iOS files; the API shape is fixed in 2.3).
- Wave B: 4.4 (coordinate `run.mjs` edits with the agent running the nightly).

---

## Phase 5: Jumpspace as a bundled extension

Result: Jumpspace's daemon part lives in `fondation-ext-jumpspace`, its Swift code in the `FondationJumpspace` target; it is preinstalled and enabled by default on a fresh Mac and visible on iOS with no install step; disabling it from the Mac hides it on both apps; every current Jumpspace behaviour (consent, proof of presence, allowed devices, Connect tunnel rules, backpressure) is unchanged.

### Task 5.1: `fondation-stream`

**Files:** Create `crates/fondation-stream/` (`Packet`, `split_packets`, `adapt_bitrate`, `MIN_BITRATE`, `Want`, `combine_wants`, `STALE`, the `jumpspace-policy` wrappers that `sim_stream.rs` and `desktop/` both use; depends on `jumpspace-policy`, `bytes`); modify `crates/fondation-remote/src/sim_stream.rs`, `crates/fondation-remote/src/agent_devices.rs`, `crates/fondation-remote/src/desktop/{hub.rs,protocol.rs,mod.rs,hub/sessions.rs}` (imports only), `crates/fondation-remote/Cargo.toml` (drop direct `jumpspace-policy`).

- [ ] **Step 1:** move the pure unit tests of these functions from `sim_stream.rs` to `fondation-stream/src/lib.rs`; they fail until the code moves.
- [ ] **Step 2-4:** move, Gate R (`cargo test -p fondation-stream`, desktop tests unchanged). Gate E: none (no UI change); manual Device panel stream on the Mac once. **Step 5:** Commit `Streaming: shared packet crate for Simulators and Jumpspace (phase 5)`.

### Task 5.2: Host services Jumpspace needs

**Files:** `crates/fondation-runtime/src/ext_host/host_handle.rs` (typed services through `Slots`), `crates/fondation-remote/src/cloud_relay.rs` (registers a `ConnectInfo` service), `crates/fondation-runtime/src/server/local_guard.rs` (export `RequestAuth`, `TunnelDevice`, `current_request_auth` publicly), `crates/fondation-runtime/src/server/presence.rs` (export `Presence`, `shared`, `PURPOSES`).

**Interfaces (produces):**
```rust
pub trait ConnectInfo: Send + Sync { fn machine_name(&self) -> String; fn device_list_age_ms(&self, now_ms: i64) -> Option<i64>; }
impl HostHandle { pub fn connect_info(&self) -> Option<Arc<dyn ConnectInfo>>; pub fn presence(&self) -> Arc<Presence>; }
pub fn current_request_auth() -> RequestAuth; // unchanged semantics
```
Without Connect (`connect_info() == None`) Jumpspace behaves as today on a Mac not linked to Connect.

- [ ] **Step 1: Tests:** `connect_info_absent_means_not_linked`, `presence_shared_per_data_dir` (same `Arc` twice). **Step 2-4:** fail, implement, Gate R. **Step 5:** Commit `Runtime: Connect and presence services for extensions (phase 5)`.

### Task 5.3: `fondation-ext-jumpspace` crate

**Files:**
- Create: `crates/fondation-ext-jumpspace/{Cargo.toml,manifest.toml,src/lib.rs,src/extension.rs}`
- Move: `crates/fondation-remote/src/desktop/{mod.rs,hub.rs,hub/sessions.rs,protocol.rs,settings.rs,tests.rs,tests/presence.rs}` to `crates/fondation-ext-jumpspace/src/` (same module tree, `crate::desktop::` paths become `crate::`)
- Modify: `crates/fondation-remote/src/lib.rs` (remove `mod desktop`, `desktop_router` and `.merge(desktop_routes)`), `crates/fondationd/src/bundled.rs` (add Jumpspace), `crates/fondationd/Cargo.toml`, `perf-budgets.toml` comment

`manifest.toml`:
```toml
id = "dev.fondation.jumpspace"
name = "Jumpspace"
version = "1.0.0"
summary = "Control your Mac from your iPhone or iPad."
publisher = "Fondation"
min_core = ">=2.0"
tier = "builtin"
default_enabled = true
removable = false
legacy_routes = ["/api/desktop"]
[permissions]
screen_capture = true
input_injection = true
network = ["lan", "relay"]
[daemon]
command = "FondationComputerHelper.app"
activation = ["on_ui_open:remote-desktop", "on_capability:desktop"]
[[contributes.surface]]
id = "remote-desktop"
title = "Mac screen"
platforms = ["ios", "ipados"]
[[contributes.launcher]]
id = "remote-desktop-header"
title = "Connect to Mac"
placement = "chatsHeader"
platforms = ["ios", "ipados"]
[[contributes.launcher]]
id = "remote-desktop-computers"
title = "Connect to Mac"
placement = "computersRow"
platforms = ["ios", "ipados"]
[[contributes.settings]]
id = "jumpspace"
title = "Jumpspace"
platforms = ["macos"]
[[contributes.notice]]
id = "remote-desktop-consent"
title = "Remote control requests"
platforms = ["macos"]
```

`Extension` impl: `router` = today's `desktop_routes(shared_desktop(host.data_dir(), age))` with `age` from `host.connect_info()`; `legacy_status_stub` = `("/api/desktop/status", {"enabled": false, "ask_each_time": true, "helper": "disabled", "displays": [], "sessions": [], "devices": [], "requests": [], "mac_name": <name>})`; `stop` = `Desktop::end_all_sessions(Reason::ExtensionDisabled)` and drop the hub's helper reconnect loop. The helper process itself is left running.

- [ ] **Step 1: Tests** (new, in `src/extension.rs`; the moved `tests.rs` must pass unchanged):
  - `fresh_data_dir_serves_desktop_routes` (extension enabled by default, `GET /api/desktop/status` == today's JSON shape)
  - `disabled_extension_serves_legacy_status_stub` (200, `enabled: false`; `GET /api/desktop/stream` 404 `extension_disabled`)
  - `disable_ends_sessions_but_keeps_helper_socket` (FakeHelper from `tests.rs`: live session closes with `reason: "extension_disabled"`, helper socket file still exists, a bot computer-use request through the helper still succeeds)
  - `extension_enable_does_not_grant_remote_control` (disable, edit nothing, enable: `desktop.json` unchanged, status `enabled` follows the Connect link rule as before)
  - `put_settings_rules_unchanged_through_ext_route` (403 through the tunnel, 401 without token, on `/api/desktop/settings` and `/ext/dev.fondation.jumpspace/settings`)
- [ ] **Step 2:** fail. **Step 3:** implement. **Step 4:** Gate R (`check-core-deps --strict`: `jumpspace-policy` now only under `fondation-stream` and `fondation-ext-jumpspace`, never under `fondation-runtime`), perf (binary_mib <= 32). **Step 5:** Commit `Jumpspace: daemon part becomes a bundled extension (phase 5)`.

### Task 5.4: `FondationJumpspace` Swift target

**Files:**
- Modify: `apple/Packages/FondationKit/Package.swift` (`.library(name: "FondationJumpspace", targets: ["FondationJumpspace"])`, target depends on `FondationKit`; test target `FondationJumpspaceTests`)
- Move to `apple/Packages/FondationKit/Sources/FondationJumpspace/`: `RemoteDesktopView.swift`, `DesktopStream.swift`, `DesktopInput.swift`, `DesktopKeyMap.swift`, `DesktopPackets.swift`, `FondationAPI+Desktop.swift` (becomes `JumpspaceStore.swift`, an `ExtensionStore` with `extensionId = "dev.fondation.jumpspace"`; `store.desktopStatus()` call sites become `JumpspaceStore` calls)
- Create: `Sources/FondationJumpspace/JumpspaceContributions.swift` (`public enum Jumpspace { @MainActor public static func register(_ r: ContributionRegistry, stores: ExtensionStores) }`: registers the store, the video renderer for `VideoStream` nodes, and the iOS launchers and surface)
- Move test: `Tests/FondationKitTests/DesktopTests.swift` to `Tests/FondationJumpspaceTests/`
- Stay in Kit (generic, used by notices): `AppNoticeID.remoteDesktop`, `.remoteDesktopConsent`, `HelperEventGuard.swift`

- [ ] **Step 1: Test** `JumpspaceContributionsTests.registersSurfaceLaunchersAndStore` (after `register`, registry has surface `remote-desktop` and both launchers with `extensionId == "dev.fondation.jumpspace"`; hidden when catalog says disabled).
- [ ] **Step 2-4:** fail, implement, `swift test` (both test targets). The apps stop compiling until 5.5 and 5.6 import the new product: Gate A runs after 5.6 (see waves). **Step 5:** Commit `FondationKit: Jumpspace Swift target (phase 5)`.

### Task 5.5: Mac wiring

**Files:** `apple/Apps/FondationMac/project.yml` (add `FondationJumpspace` product), `apple/Apps/FondationMac/Sources/SettingsRemoteDesktop.swift` (registered as settings page `jumpspace` under destination `extensions`; the Devices page keeps a "Jumpspace" row that opens it, so the old place still leads there), `SettingsPagesAgents.swift` (replace `RemoteDesktopSettingsSection(store:)` with that row), `RemoteDesktopRequests.swift` (started by the Jumpspace notice contribution only while the extension is enabled; stops and withdraws pending banners when disabled), `FondationMacApp.swift` (call `Jumpspace.register` at launch instead of `RemoteDesktopRequests.shared.start(store)`).

- [ ] **Step 1: Test** (Kit, `FondationJumpspaceTests`): `consentSourceStopsWhenDisabled` (notice source withdraws pending request notices).
- [ ] **Step 2-4:** fail, implement, Gate A. Gate E: **J1** (below). Manual on the real Mac: signed app in `/Applications`, Settings > Extensions shows Jumpspace enabled and built in; Settings > Devices > Jumpspace opens the same settings as before; an iPhone request still shows the banner. **Step 5:** Commit `Mac: Jumpspace through the extension registry (phase 5)`.

### Task 5.6: iOS wiring

**Files:** `apple/Apps/FondationMobile/project.yml`, `apple/Apps/FondationMobile/Sources/MobileRemoteDesktop.swift` (state moves to `JumpspaceStore`; keeps the 30 s reload and foreground reload, now skipped while the extension is disabled), `MobileChatsHeader.swift`, `MobileChatsList.swift`, `MobileEnvironments.swift` (each fixed entry becomes `ForEach(registry.launchers(.chatsHeader / .chatsList / .computersRow))`), `FondationMobileApp.swift` (`Jumpspace.register`). Ids: header button `fd.jumpspace.entry`, Computers row `fd.jumpspace.computers`, full screen viewer `fd.jumpspace.view`; keep the existing accessibility labels ("Connect to <Mac>"). `FONDATION_OPEN_DESKTOP=1` keeps working.

- [ ] **Step 1: Test** `apple/Apps/FondationMobile/UnitTests/JumpspaceEntryTests.swift`: `entryShownWhenExtensionEnabledAndRemoteControlOn`, `entryHiddenWhenExtensionDisabled`, `entryShownOnLegacyDaemon` (no `/api/extensions`, `/api/desktop/status` `enabled: true`).
- [ ] **Step 2-4:** fail, implement, Gate A, iOS unit tests, Gate E **J2**, **J3**, G3. Manual on a real iPhone: open the Mac screen through Connect, type, scroll, close. **Step 5:** Commit `iOS: Jumpspace through the extension registry (phase 5)`.

### Task 5.7: Jumpspace e2e scenarios

**Files:** `scripts/e2e-user/scenarios/{J1,J2,J3}.yaml`, `scripts/e2e-user/CONTRACT.md` (ids `fd.jumpspace.*`), `scripts/e2e-user/fixtures/seed.mjs` (optional `desktop.json` with `enabled: true` written into the bench data dir before start, so remote control is on without Connect).

- **J1** (Mac, lanes quick and nightly): fresh daemon (`second_daemon`), Mac launched on it; Settings > Extensions: `fd.extensions.row.dev.fondation.jumpspace` value `enabled`; `count: "fd.extensions.uninstall."` equals 0 (no uninstall); `fd.extensions.permissions.dev.fondation.jumpspace` label contains "Record the screen" and "Control the mouse and keyboard"; daemon `api GET /api/desktop/status` answers 200.
- **J2** (iOS, nightly): bench daemon seeded with remote control on; iOS launched, no install step: `visible: fd.jumpspace.entry` within 10 s; `tap: fd.jumpspace.entry`; `visible: fd.jumpspace.view`; screenshot `J2-viewer`; close; Settings > Extensions on iOS lists Jumpspace `enabled`, no toggle shown when connected through the tunnel lane (`--pairing`), toggle shown in Direct mode with the API token.
- **J3** (Mac + iOS, nightly): both apps up, iOS shows `fd.jumpspace.entry`; Mac toggles `fd.extensions.toggle.dev.fondation.jumpspace` off; daemon `check` that `/api/extensions` says disabled and `/api/desktop/status` says `enabled: false`; iOS `gone: fd.jumpspace.entry` within 35 s (30 s reload or the live notice); Mac toggles on; iOS `visible: fd.jumpspace.entry` again; teardown re-enables.

- [ ] **Step 1:** write J1 to J3; they fail before 5.3 to 5.6 land. **Step 2:** `node scripts/e2e-user/run.mjs --only J1,J2,J3,EXT1 --port 47960` all PASS; then `--lane nightly`. **Step 3:** Commit `E2E: Jumpspace as a bundled extension on Mac and iOS (phase 5)`.

### Task 5.8: Phase close

**Files:** `perf-budgets.toml` (comment with the new measures; raise a budget only in its own commit with the reason), `docs/superpowers/plans/2026-12-19-extensions-phases-1-5.md` (mark done), `CHANGELOG.md` (Unreleased: "Settings > Extensions lists built-in extensions; Jumpspace is built in and on by default").

- [ ] Gate R, Gate A (including helper `swift test`), perf, Gate E nightly, real devices (signed Mac app, iPhone through Connect). Commit `Docs: extension system phases 1 to 5 done`.

**Phase 5 parallel waves:**
- Wave A: 5.1, 5.2, 5.4 (stream crate; runtime services and `cloud_relay.rs`; Swift package files).
- Wave B: 5.3 (after 5.1 and 5.2), 5.5 and 5.6 (after 5.4; Mac files vs iOS files). If 5.4 alone breaks the app builds, land 5.4, 5.5 and 5.6 as one commit series without pushing in between.
- Wave C: 5.7, then 5.8.

---

## Phases at a glance

| Phase | Tasks | Verifiable result |
|---|---|---|
| 1 | 1.1 to 1.10 (12 tasks) | `check-core-deps.sh --strict` passes on `fondation-runtime`; nightly lane green |
| 2 | 2.1 to 2.6 | `GET /api/extensions` lists Automations (tier A) and echo (tier B, dev builds) |
| 3 | 3.1 to 3.9 (10 tasks) | No closed UI enum left; X1 green on Mac and iOS |
| 4 | 4.1 to 4.4 | EXT1 green; bundled extensions not removable |
| 5 | 5.1 to 5.8 | J1, J2, J3 green; Jumpspace preinstalled and on by default |

## Open questions raised by the code

1. **Two switches for Jumpspace.** The daemon already has a remote control master switch (`desktop.json` `enabled`: off unless the Mac is linked to Connect, only the Mac app may turn it on). The plan keeps it as the security consent and makes "extension enabled" a separate, default-on switch. Confirm that "enabled by default" means the extension, not remote control itself.
2. **Core dependency check.** `perf-budgets.toml` lists `jumpspace-policy` as a crate `fondationd` must not link. A bundled Jumpspace means `fondationd` links it. The plan moves the check to `fondation-runtime` (and the store, orchestrator, protocol crates). Confirm.
3. **Toggling from the iPhone.** The plan lets the iPhone toggle extensions only when the daemon says `can_toggle`: never through Connect for extensions with screen or input permissions (same rule as `PUT /api/desktop/settings`). Confirm, or allow disable-only from the phone.
4. **Automations.** The audit lists it as a library extension, but there is no library yet and features must not disappear. The plan ships it bundled and on by default. Confirm.
5. **Connect relay** (audit question 4, still open): Jumpspace needs the machine name and the device list age from `cloud_relay.rs`. The plan reaches them through a `ConnectInfo` service, so both answers work, but the relay stays in `fondation-remote` until decided.
6. **No Jumpspace viewer on the Mac.** `RightSurface` has no remote desktop case: on the Mac, Jumpspace is only settings and consent banners. Mac to Mac viewing is out of scope unless you want it.
7. **Leftovers kept for phase 7.** Bot commands in the protocol (`ArchiveBotHomeThread`...), and the `AppNoticeID.remoteDesktop` notice kinds in FondationKit, stay where they are. Moving them now would change wire strings or notice ids.
8. **Name clash.** `crates/fondation-remote/src/extension_status.rs` is about Pi agent extensions. The new host code uses `ext_host` to avoid confusion. Rename the old module at some point?
