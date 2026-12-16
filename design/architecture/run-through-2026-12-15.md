# Fondation architecture run-through (2026-12-15)

Scope: the whole system. Rust daemon `fondationd` and its crates, the Mac app, the iOS/iPad app, the shared Swift package FondationKit, and the Go account/relay service.

Goal: a system that is reliable and modular, and that can be the user's only coding app all day.

## How this review was done

Eight read-only reviews ran in parallel, one per area:

1. Daemon core: orchestrator, event store, persistence, crash safety, concurrency, backpressure.
2. Provider adapters: Claude, Codex, ACP (Gemini, OpenCode).
3. Transport and sync: HTTP/WS, protocol, relay, Noise, direct LAN, reconnect, Mac/iOS sync.
4. Swift client state: `FondationStoreViewModel` and its extensions.
5. Code size and Mac/iOS duplication.
6. Silent failures and swallowed errors.
7. Security: secrets, tokens, local server.
8. Daily-driver readiness compared with T3 Code.

Every finding below cites code that a reviewer read. Line numbers are from the tree as it stood before the phase 2 edits. A few lines moved after those edits, and other agents were editing many files at the same time, so search for the named symbol when a line is off.

Phase 2 then applied the high-severity, low-risk reliability fixes, each with tests. They are listed in section 6. Everything else is left as the plan in section 5.

## 1. Current architecture map

### 1.1 Components and size

| Component | Size | Role |
|---|---|---|
| `crates/fondationd` | 1.6k lines | CLI and daemon entry point. `up` builds the runtime and serves HTTP. Other subcommands (`thread`, `doctor`, `pair`) open the same store. |
| `crates/fondation-orchestrator` | 3.1k | Pure `decide(state, command, now) -> Decision { events, effects }`. No I/O. Events are whole-entity snapshots (`ThreadUpserted`, `TurnItemUpserted`). |
| `crates/fondation-store` | 4.3k | SQLite (WAL, `synchronous=NORMAL`) behind one `Mutex<Connection>`, plus a tantivy search index flushed every second. `commit_decision` writes events, projections (`proj_*`), outbox and receipt in one transaction. An in-memory `OrchestratorState` cache is patched by deltas. |
| `crates/fondation-protocol` | 2.4k | Wire types: `WireFrame`, `CommandEnvelope`, `OrchestrationCommand`, `DomainEvent`, `RunState`, `PROTOCOL_VERSION`. |
| `crates/fondation-providers` | 5.4k | `ProviderAdapter` trait and the Claude CLI, Codex app-server, ACP stdio and Replay adapters. |
| `crates/fondation-remote` | 67k (about two thirds of all Rust) | `FondationRuntime`, the axum router (about 2000 lines of handlers in `lib.rs`), WebSocket fan-out, effect execution, and about 90 feature modules: forge/PR, previews, devices, usage, cloud relay, MCP bridge, widgets, memory backup and more. |
| `crates/fondation-auth` | 0.3k | Host identity, tickets, scopes, asset store. |
| `crates/fondation-git`, `-pty`, `-mcp`, `-browser`, `-update`, `-client-core` | 11k | Git and forge, terminals, MCP server, headless browser, self update, a Rust client for the xcframework. |
| `apple/Packages/FondationKit` | 42-46k | `FondationStoreViewModel` (one `@Observable @MainActor` class with about 80 stored properties, 1.7k lines, plus 29 to 35 `FondationAPI+*.swift` extensions), the models, shared views (`SurfaceViews.swift` is 5.3k lines), account and relay tunnel, caches. |
| `apple/Apps/FondationMac` | 54k | SwiftUI Mac app. `FondationMacRootView` alone is about 3650 lines with 109 `@State`. |
| `apple/Apps/FondationMobile` | 55k | SwiftUI iPhone/iPad app. |
| `services/account` | Go, 9k | Accounts, device keys, relay pairing (`/v1/relay/host`, `/v1/relay/connect`), rate limits. |

### 1.2 Data flow of one command

1. A client sends `POST /api/dispatch` (REST) or a `Dispatch` frame (WS or QUIC) carrying a `CommandEnvelope` with an idempotency key.
2. `FondationRuntime::dispatch` (`crates/fondation-remote/src/lib.rs:563`) takes `dispatch_lock` and checks the receipt for the key.
3. It loads a clone of `OrchestratorState` from the store cache, applies managed policy, and calls `decide`.
4. `FondationStore::commit_decision` writes everything in one SQLite transaction.
5. The committed `(seq, DomainEvent)` pairs go to `events_tx`, a tokio broadcast channel with capacity 1024.
6. Each effect is a `tokio::spawn(execute_effect)`. The outbox table is written but never read back: it is retired at startup.
7. For `StartProviderTurn`, the effect builds a `TurnRequest` and an unbounded mpsc channel, then awaits `adapter.run_turn`.
   - A feeder task turns each `ProviderEvent` into a new orchestrator command and dispatches it.
   - Streaming text is coalesced every 50 ms.
8. Each WS client has its own task that forwards broadcast events into an unbounded per-socket queue.

### 1.3 Client sync

- **Initial load.** Clients `GET /api/shell`, then open `/ws-json`. The server subscribes before sending the first `Shell` frame, so there is no gap.
- **Events trigger refetches.** On every known event, the Swift store refetches the shell and the open thread over REST. It ignores `seq` and `cursor_seq`.
- **Reconnect.** Reconnect is a full refetch with backoff from 0.02 s to 2 s.
- **Relay transport.** Through the relay, the mux v2 layer replays unacked frames for up to 120 s (`cloud_mux.rs:35`), so short relay blips are invisible.

### 1.4 Ownership

| State | Owner |
|---|---|
| Persisted state (projects, threads, turn items, queue, settings, kv) | `FondationStore` only. Four paths commit without the dispatch lock (see F-14). |
| Live provider processes | Each adapter: a `running_pids` map plus the `Child` held inside `run_turn`. |
| Pending Claude approvals | `PermissionRegistry`, in memory only. |
| Swift: everything the UI shows | One `FondationStoreViewModel` per app, passed down as `store:` or through `@Environment`. About 236 files reference it. |
| Swift: account | `AccountStore.shared`, a singleton. |
| Daemon calls from the apps | Many bypass FondationKit: 182 `URLSession.shared` calls and 228 `"api/..."` literals live in the two app targets. |

## 2. Ranked findings

**Severity:**
- **critical:** remote code execution, or loss of user data that cannot be avoided.
- **high:** a crash, a hang that needs a restart, silent loss of work, or a false success.
- **medium:** degraded behavior with a workaround.
- **low:** hygiene.

**Status:**
- **FIXED**: done in phase 2, with tests.
- **PARTIAL**: the low-risk part is fixed.
- **PLAN**: in the migration plan.
- **DEFERRED**: the area is under concurrent edit by another agent.

### Critical

**F-1 (SEC-1, NET-1). No authentication on the daemon's HTTP, WS and QUIC surface.**
- **Evidence:**
  - `crates/fondation-remote/src/lib.rs:1395-1652` (`build_router`): the only layers are managed policy, fault injection, tracing and permissive CORS.
  - `lib.rs:3284-3296`: the WS upgrades have no ticket check.
  - `quic.rs:91-94` answers any `Hello` with `AuthScope::ALL`.
  - `fondation-auth` `TicketStore::redeem` is only used by `/api/pair/redeem`.
  - `crates/fondationd/src/main.rs:360`: `--share` binds `0.0.0.0`.
  - `SECURITY.md:17-18` claims Ed25519 and ticket authentication that the code does not perform.
- **Scenario:** with `--share`, or `service install --share`, anyone on the LAN or tailnet can `POST /api/dispatch` a full-access turn, write files, drive a PTY, or change a provider binary. That is code execution as the user.
- **Fix:**
  - Add a bearer-token middleware. The token is created at first launch in `<data>/api-token` with mode 0600, and is never served over HTTP.
  - Use one-shot WS tickets (`TicketStore`, already written).
  - Bind the scopes to the token, not to the process environment (`connection_scopes.rs:37`).
  - Exempt `/api/health`. Keep the relay loopback listener behind an internal secret.
  - Interim guard: refuse `--share` until this lands, and bind QUIC to loopback.
- **Risk:** medium. Every client must be updated together.
- **Status:** PARTIAL. The `--share` and LAN part is fixed: non-local peers need the API token, and QUIC binds loopback (see section 7). Still in PLAN: one-shot WS tickets, scopes bound to the token, QUIC frame authentication.

**F-2 (SEC-2). Permissive CORS and no Host or Origin check (CSRF and DNS rebinding).**
- **Evidence:** `lib.rs:1652` uses `CorsLayer::permissive()`. Nothing checks `Host` or `Origin`.
- **Scenario:** any web page the user opens can `fetch("http://127.0.0.1:7433/api/dispatch", ...)` or open `ws://127.0.0.1:7433/ws` and start an agent turn. This works without `--share`.
- **Fix:**
  - Remove the permissive CORS layer.
  - Return 403 when `Host` is not `127.0.0.1:PORT`, `localhost:PORT`, the Tailscale IP or the pairing host.
  - Return 403 when an `Origin` header is present and not allow-listed. Native apps send no Origin.
- **Risk:** low, but check the preview and guest-share pages first.
- **Status:** FIXED (see section 7).

### High

**F-3 (CORE-1, PROV-6, daily-driver blocker 1). A daemon stop mid-turn leaves the thread "working" forever.**
- **Evidence:**
  - At startup, `retire_pending_outbox_on_startup` (`lib.rs:308`) was the only recovery.
  - No code ended persisted `Starting`, `Running`, `AwaitingInput`, `Compacting` or `AwaitingCheckpoint` runs.
- **Scenario:** after a crash, an update restart or quitting the app:
  - `SendTurn` answers busy, archive refuses, and auto-settle skips the thread.
  - Plain Stop cannot end a `Starting` run.
  - The queue never drains.
- **Status:** FIXED (see 6.1). Still in PLAN: honor "Continue threads after restarts" on the daemon side, and resume automatically.

**F-4 (CORE-3, PROV-4). Late or duplicate terminal reports overwrite the current run.**
- **Evidence:** `ProviderTurnCompleted` and `ProviderTurnFailed` (`crates/fondation-orchestrator/src/lib.rs:1686`, `:1831`) set `run_state` with no `run_id` check.
- **Scenarios:**
  - Stop then a new turn: the old process's exit flips the new run to `AwaitingCheckpoint` or `Failed`.
  - A Claude Stop always showed "Claude CLI was stopped by a signal" as an error.
- **Status:** FIXED (see 6.2).

**F-5 (PROV-1). One non-UTF-8 stdout line strands the Claude CLI and hangs the turn.**
- **Evidence:** `crates/fondation-providers/src/lib.rs:1535` used `while let Ok(Some(line)) = lines.next_line()`. On `InvalidData` the loop exited, nobody read the pipe, and `child.wait()` (`:1754`) blocked forever. The Codex (`:2308`) and ACP (`:2671`) loops have the same pattern. Lines had no size bound.
- **Status:** FIXED (see 6.3).

**F-6 (PROV-2). Codex and ACP report success on crash, bad auth or JSON-RPC error.**
- **Evidence:**
  - Codex: stderr goes to `Stdio::null()` (`lib.rs:2254`), and `TurnCompleted` is sent unconditionally (`:2380`).
  - ACP: stderr is null (`:2622`), the `id==3` error is never read (`:2740`), and `TurnCompleted` is sent unconditionally (`:2781`).
- **Scenario:** a logged-out Codex shows an empty turn that "succeeded".
- **Fix:**
  - Pipe stderr and keep its tail (reuse `claude_session::read_stderr_tail`).
  - Track whether a terminal message arrived. On EOF without one, or on a JSON-RPC error, emit `TurnFailed` with the stderr tail.
- **Risk:** medium.
- **Status:** PLAN, stage 2.

**F-7 (PROV-3). Codex and ACP supervised approvals are never answered, so the turn hangs.**
- **Evidence:**
  - Supervised sets `approvalPolicy: "untrusted"` (`lib.rs:2285-2289`).
  - No code handles `requestApproval` or `session/request_permission`.
  - ACP declares `clientCapabilities: {}` (`:2645`).
- **Fix:** answer server-initiated requests.
  - In Supervised mode, open a card and keep a pending-request map.
  - Auto-allow in full access.
  - Answer unknown methods with JSON-RPC `-32601`.
- **Risk:** medium.
- **Status:** PLAN, stage 2. Until then, Supervised mode on Codex or ACP is a hang.

**F-8 (PROV-5). No process group: Stop and Force stop leave grandchildren running.**
- **Evidence:**
  - The three spawns in `providers/src/lib.rs` set neither `process_group` nor `kill_on_drop`.
  - Kills use `kill <pid>` on the CLI only.
- **Scenario:** a dev server started by an agent keeps its port after Force stop.
- **Status:** PARTIAL. `kill_on_drop(true)` is FIXED (see 6.3). Process groups with TERM, a 5 s grace, then KILL, plus killing the groups on daemon shutdown, are PLAN, stage 2.

**F-9 (CORE-2). Feeder ordinals can collide with orchestrator-assigned ordinals, and the whole commit is lost.**
- **Evidence:**
  - The feeder computes `next_ord_hint` once (`lib.rs:~772`).
  - The orchestrator assigns ordinals to steer, interrupt and approval items mid-turn (orchestrator `881`, `988`, `1478`, `1534`).
  - The store has `UNIQUE(thread_id, ordinal)` (store `97`).
  - Feeder `dispatch` results are dropped with `let _ =`.
- **Scenario:** steer during a turn. The next assistant item hits the unique index, the transaction rolls back, and the item (or `TurnCompleted`) is lost. The thread stays `Running`.
- **Fix:** assign ordinals inside `decide` under the dispatch lock (`ordinal == 0` means "next"), and keep an id-to-ordinal map so re-upserts keep their slot.
- **Risk:** medium.
- **Status:** PLAN, stage 2.

**F-10 (CORE-4). Every 50 ms streaming snapshot is stored as a full event, plus a receipt, and nothing is ever pruned.**
- **Evidence:**
  - Store `605-608` inserts every event, including `streaming:true` snapshots.
  - A receipt is written per dispatch (`787-796`).
  - The workspace has no `DELETE FROM events | command_receipts | outbox_effects`.
  - `events_since` has no production caller.
- **Scenario:** a 20 KB answer streamed for 100 s writes tens of MB to the event log. The database grows quadratically with message length.
- **Fix:** store streaming snapshots with an empty payload, and prune receipts and retired outbox rows older than 7 days at startup.
- **Risk:** low.
- **Status:** PLAN, stage 2. It changes what the log keeps, so it should land with the retention design.

**F-11 (CORE-5). `CommandOutputHub` never evicts, and its `seq` stops increasing.**
- **Evidence:** `lib.rs:157` (no removal), `:137` (1 MiB per command), `:185-191` (per-byte loop, `seq = buf.len()`).
- **Scenario:** days of tool commands retain gigabytes of RAM.
- **Fix:** LRU cap of 64 entries or 64 MiB, a per-command `AtomicU64` seq, and `extend` plus `drain` instead of the per-byte loop.
- **Risk:** low.
- **Status:** PLAN, stage 2.

**F-12 (CORE-6, NET-3). Unbounded per-WS-client queues and an unbounded provider channel.**
- **Evidence:** `lib.rs:3314` (`unbounded_channel::<WireFrame>()`), `:3318`, `:691`. The "fresh shell on lag" path (`:3358-3366`) almost never runs, because the per-socket task drains the broadcast channel immediately.
- **Scenario:** a phone goes to the background with a half-open socket. Every event, terminal diff and output chunk queues in RAM for minutes.
- **Fix:** `mpsc::channel(512)` and `try_send`. On `Full`, close the socket. The client already refetches everything on reconnect.
- **Risk:** low to medium.
- **Status:** PLAN, stage 2.

**F-13 (NET-2). The direct LAN path's idle timeout never fires, and frame reads are not cancel-safe.**
- **Evidence:** `crates/fondation-remote/src/cloud_direct.rs:181-205`. `timeout(READ_IDLE, read_frame(..))` is rebuilt on every 5 s tick, and dropping `read_frame` mid-frame loses bytes.
- **Scenarios:**
  - After 16 phones leave Wi-Fi without a FIN, the direct path refuses everyone until the daemon restarts.
  - Under load, Noise decryption fails at random.
- **Fix:** a reader task forwards frames on a bounded channel, and the loop tracks `last_rx` for idleness.
- **Risk:** low.
- **Status:** PLAN, stage 2. It was not applied now because the connection-reliability work is in flight.

**F-14 (CORE-7, NET-8). Event order is not guaranteed.**
- **Evidence:**
  - `dispatch` published after releasing its lock (`lib.rs:632-636`).
  - Four paths commit directly with their own broadcast and no lock: `schedule_options.rs:735-768`, `thread_remote_agents.rs:94-110`, `requests.rs:190-203`, `thread_handoff.rs:727-731`.
- **Scenarios:**
  - Seq 11 arrives before seq 10, so cursor sync is impossible.
  - `schedule_options` can write a stale whole thread over a concurrent `SendTurn`.
- **Status:** PARTIAL. Publishing under the lock is FIXED (see 6.6). A `commit_locked` helper for the four bypass sites is PLAN, stage 2.

**F-15 (SEC-3). Path traversal and panic on `/api/assets/{hash}`.**
- **Evidence:** `crates/fondation-auth/src/lib.rs:267-278`. An unvalidated hash is joined to the asset root, and `[..2]` slicing panics on a multi-byte first character.
- **Status:** FIXED (see 6.7).

**F-16 (SILENT-1). A queued message is lost when the drain's `SendTurn` fails, and one unreadable row stalls the queue forever.**
- **Evidence:** `lib.rs:1109` (`if let Ok(Some(q))`, then `let _ = self.dispatch(..)`) and store `940-965`.
- **Status:** FIXED (see 6.4 and 6.5).

**F-17 (SILENT-2). An MCP bridge theme change can reset every setting to defaults.**
- **Evidence:** `crates/fondation-remote/src/mcp_bridge.rs:664` does `get_settings().unwrap_or_default()` and then `save_settings`.
- **Status:** FIXED (see 6.8).

**F-18 (SILENT-3). Fork history copy failure is ignored.**
- **Evidence:** `lib.rs:622` (`let _ = self.store.copy_items_for_fork(..)`). The copy also runs outside the fork's transaction.
- **Scenario:** the user sees a new, empty fork.
- **Fix:** copy inside `commit_decision`, driven by the fork event.
- **Risk:** medium.
- **Status:** PLAN, stage 2.

**F-19 (SILENT-4, PROV-7). Steer is reported as delivered when it was not.**
- **Evidence:**
  - `steer_turn` defaults to `Ok(())` and no adapter overrides it (`providers/src/lib.rs:174-181`). Claude still advertises `can_steer_mid_turn: true` (`:1957`).
  - `lib.rs:1008-1009` dispatches `ProviderSteerDelivered` whatever happened.
- **Fix:** implement steer for Claude (a stream-json user line on stdin), or return `Unsupported` and drop the capability flag. Only mark the steer delivered on `Ok`.
- **Status:** PLAN, stage 2.

**F-20 (SILENT-5). Rollback can leave files unrestored without a word.**
- **Evidence:** `lib.rs:1087-1095` (`let _ = spawn_blocking(restore_checkpoint).await`).
- **Fix:** warn, and add a `SystemNotice` item "Files were not restored: ...".
- **Status:** PLAN, stage 2.

**F-21 (SILENT-7). A panicking effect task leaves the run "working".**
- **Evidence:** `lib.rs:640-644`. The `JoinHandle` is dropped.
- **Fix:** supervise the handle. On a panic, dispatch `ProviderTurnFailed` for that effect's run.
- **Status:** PLAN, stage 2. Boot recovery (6.1) now clears these runs at the next restart.

**F-22 (SWIFT-1, SILENT-8). Dispatch failures are swallowed in Swift.**
- **Evidence:**
  - `apple/Packages/FondationKit/Sources/FondationKit/FondationAPI.swift:1601-1607`: `postDispatch` discards the status for `cancelRun`, `respondApproval`, `queueTurn`, `steerRun`, `forkThread`, `deleteThread` and others.
  - `sendTurn` reported only 0, 5xx and 400.
  - iOS clears the composer before `steerRun` and `queueTurn` (`apple/Apps/FondationMobile/Sources/MobileShell.swift:1410-1429`), so a refused message is lost text.
  - `forkThread` selects the new id even when the dispatch failed.
- **Status:** PARTIAL. Every non-2xx answer to `sendTurn` now reaches the composer (see 6.9). Returning a `DispatchResult` from `postDispatch`, plus an `actionFailure` banner and restoring the composer text, is PLAN, stage 3.

**F-23 (SWIFT-2). Stale `loadThread` responses overwrite the newer selection.**
- **Evidence:** `FondationAPI.swift:663-698` has no guard after the `await`. Line 664 also changes the selection for callers that pass a non-selected thread.
- **Scenario:** tap A then B, A's slow response lands last, and B's header shows A's items.
- **Fix:** capture `baseURL` and a load token, check both after the await, and add a separate `refreshThread(_:)` that does not select.
- **Status:** DEFERRED. This is connection and selection code under concurrent edit.

**F-24 (SWIFT-3). `reconnect(to:)` keeps the previous environment's state.**
- **Evidence:** `FondationAPI.swift:381-400` clears only the page, the settled list and the shell cache.
- **Scenario:** after switching machines, `saveSettings` can PUT environment A's settings object to environment B and overwrite it.
- **Fix:** `resetEnvironmentState()` on every environment change.
- **Status:** DEFERRED. Hand it to the connection owner, high priority.

**F-25 (daily-driver blocker 2). Git actions of a worktree thread run on the main checkout.**
- **Evidence:**
  - `api_git_commit` (`lib.rs:2421`), `api_git_push` (`:2441`), `api_create_pr` (`:2555`) and `git_actions.rs:230-252` resolve `project_id` through `resolve_project_root` (`lib.rs:1331`), never through `resolve_thread_cwd` (`:1317`).
  - Mac (`GitActionsT3.swift:208`, `:353-362`) and iOS (`MobileThreadGit.swift:269-279`) send only `projectId`.
- **Scenario:** "Commit, push and create PR" from a worktree thread acts on the wrong tree.
- **Fix:** accept an optional `thread_id` on these routes, resolve the cwd from it, and send it from both apps.
- **Risk:** medium.
- **Status:** PLAN, stage 2. This is a top daily-driver item.

**F-26 (size H1-H4). Mac and iOS copies have already drifted, and the apps bypass FondationKit.**
- **Evidence:**
  - The composer trigger logic is hand-copied: `apple/Apps/FondationMobile/Sources/MobileComposerLogic.swift:6-7` says to keep it in sync with the Mac copy.
  - `TimelineBlock` differs by 53 lines between `apple/Apps/FondationMac/Sources/T3Chrome.swift:223` and `apple/Apps/FondationMobile/Sources/T3MobileChrome.swift:6`.
  - The compaction estimate, workflow attribution, snooze presets and unread logic all differ between the two apps.
  - There are 5 SVG path parsers and 9 relative-time helpers.
  - The daemon serves PR detail at three endpoints (`lib.rs:1496`, `activity.rs:56`, `mobile_pr.rs:1094`).
  - Neither app has a test target.
- **Fix:** see stage 3 and stage 4.
- **Status:** PLAN.

### Medium

| ID | Finding | Evidence | Fix | Status |
|---|---|---|---|---|
| F-27 (CORE-8) | One undecodable row failed every dispatch. There is no schema versioning. | Store `494-560` (`?` on every row). Migrations are `CREATE IF NOT EXISTS` plus ad-hoc `ALTER`. | Skip unreadable rows (done for items and the queue). Add `PRAGMA user_version` with numbered migrations in transactions, a backup before migrating, and refuse to open a database newer than the binary. | PARTIAL (6.5). Versioning is PLAN, stage 2. |
| F-28 (CORE-9) | Blocking SQLite on tokio workers, and a full state clone per dispatch. | `dispatch` is sync. Store `478` clones the whole `OrchestratorState`. | `Arc<OrchestratorState>` with `make_mut`, `spawn_blocking` wrappers, and a read-only WAL connection for reads. | PLAN, stage 4 |
| F-29 (CORE-10) | No signal handling. A CLI subcommand opens a second tantivy writer while the daemon runs. | `serve_http` has no `with_graceful_shutdown`. `main.rs:361-516` calls `init_runtime` for CLI commands too. | `with_graceful_shutdown(SIGTERM/SIGINT)` and drop the runtime so the store flushes. Open search lazily or read-only for CLI commands. | PLAN, stage 2 |
| F-30 (CORE-11) | Writes outside the event transaction. Deleted threads stay searchable. | Fork copy, `pop_queued_turn` and `queue_ops.rs` are not events. `ThreadDeleted` does not `delete_term`. | Fork copy inside the commit, queue events, delete search terms by thread, key the index by item id. | PLAN, stage 2 |
| F-31 (NET-4) | A relay control message blocks the whole host read loop on an account HTTP call (up to 15 s). | `cloud_relay.rs:1067-1074`. | Spawn the refresh. | DEFERRED (connection work) |
| F-32 (NET-5) | No version negotiation. A breaking schema change looks like "reconnecting" forever. Mac uses `!=` and iOS uses `>`. | `quic.rs:91-94` ignores `Hello.protocol_version`. Swift decode failure leads to `markUnreachable`. | `/api/version` with a min and max, a `protocol_unsupported` error, and one constant in FondationKit. | PLAN, stage 2 and 3 |
| F-33 (NET-6) | Command output chunks split inside a UTF-8 character are dropped. Every socket gets every terminal's output. | `FondationAPI.swift:586-590`, `lib.rs:3380-3419`. | A byte buffer per command, honor `seq`, and per-connection subscriptions. | DEFERRED (Swift), PLAN (Rust) |
| F-34 (NET-9) | A retried send after a lost response duplicates the turn. | `queueTurn` and `postDispatch` create a new UUID per call. | Create the idempotency key when the user acts and keep it until a receipt arrives. | PLAN, stage 3 |
| F-35 (PROV-8) | Codex and ACP never resume their native session. | `thread/start` and `session/new` are sent on every turn. | `thread/resume` and `session/load`, with replay as the fallback. | PLAN, stage 2 |
| F-36 (PROV-9) | No timeouts on child pipes or health checks. | `providers/src/lib.rs:1757-1760`, `1977-1983`. | Bounded stderr wait (done), a timeout on `wait` after the `result` line, and a 10 s health-check timeout. | PARTIAL (6.3) |
| F-37 (PROV-10, PROV-11) | Pid bookkeeping leaks on error paths. `kill` goes through PATH. Approvals never time out, and the second answer sees a false success. | `providers/src/lib.rs:1755`, `2078-2100`. `claude_permissions.rs:104`. | A per-turn handle with a `Drop` guard, `libc::kill`, an approval TTL, and an `AlreadyResolved` outcome. | PLAN, stage 2 |
| F-38 (SEC-4) | Pairing approve and deny need no authentication, so a requester can approve itself. `/api/pair` gives any caller an all-scope ticket. | `device_approval.rs:192-205`, `lib.rs:375-384`. | Requires F-1. | PLAN, stage 1 |
| F-39 (SEC-5, SEC-6) | Git option injection: `git grep` with a query starting with `--`, and branch names starting with `-`. | `crates/fondation-git/src/lib.rs:1147-1151`, `:325`, `:342`, `:850`. | `-e query --`, and reject names that start with `-`. | PLAN, stage 1 (trivial) |
| F-40 (SEC-7) | The safe-path check is lexical only, so symlinks escape the project. | `crates/fondation-git/src/lib.rs:106-122`. | Canonicalize the parent and check `starts_with(root)`. Refuse a symlink as the final target of a write. | PLAN, stage 1 |
| F-41 (SEC-8) | QUIC has no client authentication and an ephemeral certificate. | `quic.rs:36-39`. | Authenticate in the first frame and persist the certificate. | PLAN, stage 1 |
| F-42 (SWIFT-4, SWIFT-5) | Shell decoded three times and written to disk on the main actor for every event. Assignments that change nothing still invalidate every reader. | `FondationAPI.swift:195-198`, `:509-517`, `:609-618`. | Write the cache on a background queue with a debounce, decode off the main actor, and assign only `if shell != snap`. | DEFERRED (same file region as the connection work) |
| F-43 (SWIFT-6, SWIFT-7) | `commandOutputs` grows without bound. Three polling loops run forever (one even while disconnected). | `FondationAPI.swift:589`, `MobileTurnActivity.swift:27`, `MobileSettingsNotifications.swift:44`, `PreviewStream.swift:845`. | Cap at 512 KB. Use observation instead of polling, and gate on `isConnected`. | PLAN, stage 3 |
| F-44 (SWIFT-8, SILENT-9, SILENT-15) | Settings writes ignore the HTTP status. Guest share, review guide and MCP turn-off writes use `try?`. | `FondationAPI.swift:1337-1346`. Callers at `MobileSettingsPages.swift:738,750,1290` and `T3SettingsView.swift:511`. `SettingsPagesSystem.swift:976`, `PullRequestGuideTab.swift:23`, `FondationAPI+McpSignIn.swift:68`, `MobileMiscIssues.swift:959`. | Switch to the existing `saveSettingsChecked` and revert the toggle on failure. | PLAN, stage 3 (the settings pages are being restyled now) |
| F-45 (SILENT-10 to SILENT-14) | Corrupt rows skipped without a log. KV writes dropped: rename mark, handoff, replay mark, schedule `last_run`. A failed scheduler trigger retries every 15 s. Worktree checkout failures lose their cause. | Store `1038`, `1283`. `thread_titles.rs:86`, `thread_handoff.rs:103,106,564,739`, `timeline.rs:84`, `lib.rs:416-431`, `:558`, `:1235`. | A `warn_kv` helper, `last_run` set on failure, and the error text in the stage detail. | PLAN, stage 2 |

### Low

| ID | Finding | Status |
|---|---|---|
| F-46 (CORE-12) | `synchronous=NORMAL` and no `fullfsync`. A power loss can drop acknowledged commands. No periodic WAL checkpoint. | PLAN |
| F-47 (NET-10, NET-11) | An undecodable frame gets no reply. An unhandled frame gets `Pong{0}`. `fondation-client-core` `ws_rpc` has no timeout and fails on unrelated frames (no Swift user). | PLAN |
| F-48 (NET-12) | The mux resume id travels in the replayable IK message 1. This allows a denial of service only. | PLAN |
| F-49 (PROV-12) | Children inherit the full daemon environment. | PLAN |
| F-50 (SEC-9, SEC-10) | Data directory and SQLite file are not 0700/0600. The Go relay takes the leftmost `X-Forwarded-For` when `TRUST_PROXY` is set. | PLAN |

### Controls that passed

These were checked and are sound:
- **Guest share.** Hashed secrets, HMAC, constant-time comparison, 24 h expiry, revocation, filtered view.
- **WS ticket mechanism.** The ticket itself is sound; it is only not wired into the server.
- **Secret files.** `cloud.json`, OAuth, device connectors and similar files are 0600.
- **Forge and git tokens.** They are passed by environment variable, never in argv.
- **HTTP tracing.** It logs only method, route and status.
- **Apple keys.** Keychain items use `AfterFirstUnlockThisDeviceOnly` and are not synchronizable. ATS allows local networking only.
- **Go relay.** Every route is authenticated. Tenant isolation is enforced at `hosts.go:372` and `relay.go:536`. Proof of possession, rate limits, and origin-less WS only.
- **Restart test.** The event stream survives SIGKILL without gaps (`crates/fondationd/tests/daemon_restart_resume.rs`).
- **Code markers.** No `TODO` or `todo!()` anywhere.

## 3. Target modular architecture

The principles are simple:
- One owner per piece of state.
- One serialized write path.
- Bounded queues everywhere.
- FondationKit is the only client of the daemon API.
- Provider processes have exactly one supervisor.

### 3.1 Rust daemon

```
fondationd            lifecycle.rs: boot recovery, signals, ordered shutdown
  -> fondation-remote (http/ router split by domain, ws fan-out, feature folders)
       -> fondation-runtime (new, small): CommandBus, EventFanout, EffectRunner, OutputHub
       -> fondation-cloud (relay, direct, mux, certs, quic) -> fondation-policy
       -> fondation-forge (after the 3 PR endpoints merge into 1)
  -> fondation-orchestrator (decide, split by aggregate)
  -> fondation-store (schema, events, search, reads, retention)
  -> fondation-providers (adapter, supervisor, line reader, claude/, codex/, acp/, replay)
```

```rust
// fondation-runtime: the only write path
pub trait EventSink: Send + Sync {
    fn commit(&self, key: &str, d: &Decision, now: i64)
        -> Result<(CommandReceipt, Vec<(u64, DomainEvent)>), StoreError>;
}
pub struct CommandBus { /* dispatch_lock, Arc<OrchestratorState>, sink, fanout */ }
impl CommandBus {
    pub fn dispatch(&self, env: CommandEnvelope) -> Result<CommandReceipt, DispatchError>;
    pub async fn dispatch_async(&self, env: CommandEnvelope) -> Result<CommandReceipt, DispatchError>;
    /// For the four sites that commit raw events today (F-14).
    pub fn commit_locked(&self, key: &str, thread: &str, events: Vec<DomainEvent>)
        -> Result<CommandReceipt, DispatchError>;
}
pub trait EventFanout: Send + Sync {
    fn publish_locked(&self, seq: u64, ev: &DomainEvent);    // inside the write lock
    fn subscribe(&self, capacity: usize) -> ClientStream;      // overflow => Resync
}
pub trait EffectRunner: Send + Sync {
    fn run(&self, eff: OutboxEffect) -> BoxFuture<'static, ()>; // supervised, panics => failed run
    fn recover_on_boot(&self, state: &OrchestratorState) -> Vec<CommandEnvelope>;
}
```

```rust
// fondation-providers: one supervisor, one terminal outcome per turn
pub trait Supervisor: Send + Sync {
    fn spawn(&self, thread: &ThreadKey, spec: SpawnSpec) -> Result<ChildHandle, ProviderError>;
}
impl ChildHandle {
    pub fn signal_group(&self, sig: Signal) -> io::Result<()>;
    pub async fn terminate(&self, grace: Duration);          // TERM, then KILL the group
    pub async fn finish(self, wait: Duration) -> ExitReport;  // exit status + stderr tail
}
pub enum TurnEnd { Completed, Failed { code: String, message: String }, Cancelled, UsageLimited { reset_at_ms: i64 } }
#[async_trait]
pub trait ProviderAdapter: Send + Sync {
    fn descriptor(&self) -> AdapterDescriptor;
    async fn health(&self) -> HealthReport;                   // with timeout
    async fn start_turn(&self, req: TurnRequest, sink: BoundedSink<ProviderEvent>)
        -> Result<Box<dyn TurnHandle>, ProviderError>;
}
#[async_trait]
pub trait TurnHandle: Send {
    async fn steer(&self, id: &str, text: &str) -> Result<(), ProviderError>; // Unsupported is an Err
    async fn resolve(&self, request_id: &str, d: Decision) -> Result<ProviderOutcome, ProviderError>;
    async fn interrupt(&self) -> Result<(), ProviderError>;
    async fn force_stop(&self) -> Result<(), ProviderError>;
    async fn finished(self: Box<Self>) -> TurnEnd;
}
```

### 3.2 Sync contract (daemon and both apps)

- **Cursor.** A cursor is `(epoch, seq)`. The `epoch` identifies the database, so a reset database is detected.
- **Handshake.** `Hello{min, max, cursor?}` is answered by either `Welcome{protocol, epoch}` or `Error{protocol_unsupported, min, max}`.
- **Resume.** If the cursor is still within retention, the server replays `events_since`. Otherwise it sends `Snapshot{shell, cursor}`, built atomically.
- **Live events.**
  - Live events arrive as contiguous `Batch{from, to, events}`, published in strict order (see 6.6).
  - If the client sees a gap, it resyncs.
  - Each client has a bounded queue. On overflow the server sends `Resync` or closes the socket.
- **Commands.**
  - A command carries an idempotency key that persists until its receipt arrives.
  - `Receipt.last_seq` gives read-your-writes: the client knows when its own change has arrived.

```swift
public protocol FondationSyncClient: AnyObject {
    var cursor: SyncCursor? { get }
    func connect(min: UInt16, max: UInt16) async throws -> UInt16   // throws .unsupported
    func apply(_ batch: ChangeBatch) throws                          // throws .gap -> resync()
    func resync() async throws
    func send(_ cmd: PendingCommand) async throws -> CommandReceipt  // stable key across reconnects
}
```

### 3.3 Swift

```swift
actor DaemonTransport {                  // one URLSession, baseURL, auth header, epoch
    func get<T: Decodable & Sendable>(_ path: String, as: T.Type) async throws -> (T, Int)
    func post(_ path: String, body: [String: any Sendable]) async -> DispatchResult
}
struct DispatchResult: Sendable { let status: Int; let body: Data; var failure: String? }

@MainActor protocol EnvironmentScoped { func reset(epoch: Int) }
@MainActor @Observable final class ConnectionStore { /* socket, phase, one AsyncStream<DaemonEvent> */ }
@MainActor @Observable final class ThreadStore: EnvironmentScoped { /* shell, settled, archived, selection */ }
@MainActor @Observable final class TimelineStore: EnvironmentScoped { /* page, side chat; loads carry a SelectionToken */ }
@MainActor @Observable final class GitStore: EnvironmentScoped { /* status, refs, worktrees, PRs, issues, diffs */ }
@MainActor @Observable final class SettingsStore: EnvironmentScoped { func save(_:) async -> Result<Void, SettingsError> }
@MainActor @Observable final class TerminalStore: EnvironmentScoped { /* bounded output buffers */ }
```

**Rules:**
1. Only `ConnectionStore` owns the socket.
2. Every async result is applied only when its epoch and selection token still match.
3. Disk caches are never written from `@MainActor` code.
4. Views keep only UI state in `@State`.
5. Failures come back as return values, never in the connectivity `lastError`.
6. Each store is injected with `.environment(store)` and read with `@Environment(ThreadStore.self)`, so a terminal chunk invalidates only terminal readers.
7. Both apps call the daemon only through FondationKit: one typed DTO and one method per endpoint, and no `URLRequest` in the apps.

## 4. Daily-driver readiness (compared with T3 Code)

### Parity trackers

| Tracker | Proven | Open | Intended difference | Notes |
|---|---|---|---|---|
| `docs-spec/parity/mac.tsv`, as committed | 69.6% (2197) | 683 | 272 | |
| `mac.tsv` with the w4a-d overrides applied | 85% of the real scope (2386) | 417 (52 marked low impact) | | The overrides have not been merged into the tracker yet. |
| `ios.tsv` | 95% (3906) | 4 | 196 | |
| `mac-behaviors.tsv` | 50 of 57 | 0 | 7 | |

**Caveat:** 2076 of the 2197 committed "proven" Mac rows are proven only because the string exists in the Swift sources. Behavior parity is lower than label parity.

**Open Mac rows by surface:** shell 122, environments 97, panel/diff 37, thread 36, onboarding 21.

### Blockers for all-day, exclusive use

1. **Turns lost on daemon stop.** A daemon stop used to leave the thread stuck.
   - Fixed now: boot recovery (6.1).
   - Still missing:
     - No confirmation when quitting with running threads. There is no `applicationShouldTerminate`, and tracker row "{count} running threads will be interrupted." is open.
     - The "Continue threads after restarts" setting is an app-side `@AppStorage` the daemon never reads (`SettingsPagesSystem.swift:792,807`).
     - Quitting the app kills its embedded daemon (`DaemonLauncher.swift:177-183`) unless "Keep reachable" is on.
     - A self-update restarts the daemon without waiting for idle threads (`self_update.rs:8`).
2. **Git actions of a worktree thread hit the main checkout** (F-25).
3. **No working update path.**
   - Sparkle points at `github.com/QuentinCar0n/fondation/releases/latest/download/appcast.xml` (`InfoExtra.plist:19`), but the repository is private and has no tags.
   - Updates are a manual rebuild plus replacing the launchd helper.
4. **No push notifications on iPhone** (remote use only).
   - No APNs. Local notifications run for about 30 s after the app goes to the background, then at a random `BGAppRefreshTask`.
   - Supervised approvals can wait unseen.
5. **Codex and ACP in Supervised mode hang** (F-7), and their failures look like successes (F-6).
6. **Security exposure while browsing** (F-2). Any web page can drive the local daemon. This is unacceptable for an app that runs all day next to a browser.

### Important but not blocking

- **Context window gauge is empty.** `EnvUsageBlock(title: "Context window", fill: nil)` at `FondationMacApp.swift:2908`. Compaction cannot be anticipated.
- **Main windows share one selection.** All main windows share one store and one `selectedThreadId` (`FondationMacApp.swift:107-118`).
- **No restorable backup or export.** There is no `VACUUM INTO` and no thread export. The Markdown memory backup exists but cannot be re-imported.
- **No one-click diagnostics export.** There is no crash reporting, by choice.
- **Daemon memory.** About 85 MB at idle, against a 15 MB goal.
- **"Coming soon" surfaces.** Jujutsu, Email connector, passkeys, SSH device hosts, Health.

### At parity or better

**Core flows work end to end:**
- Create a thread, send, queue, steer, stop, force stop.
- Approvals, user input, secrets.
- Settle, archive, rollback, subagents.
- Diff, terminals, attachments, model and provider switch.
- tantivy search and the ⌘K palette.
- Keybindings editor.
- Notifications while the app is open.
- Offline shell from cache.
- Claude resume with fallback.

**Beyond T3:**
- iOS parity at 95%.
- Memory backup and memory MCP server.
- QUIC, Live Activities, multiple environments without an account.

## 5. Staged migration plan

Each step is small, reviewable on its own, and ends with the same verification:
- `cargo fmt --all -- --check`
- `cargo clippy --workspace --all-targets -- -D warnings`
- `cargo test --workspace`
- `swift test` in FondationKit
- Mac and iOS builds

Steps that touch the connection code wait until the in-flight connection work has landed.

### Stage 1: close the local attack surface (needs a go: it changes what browsers and LAN peers can do)

1. **Host and Origin check, no permissive CORS (F-2).**
   - Test: `Origin: https://evil.example` and `Host: evil.example` get 403. Native-style requests get 200.
   - Check the guest share and preview pages before landing.
2. **Trivial git hardening (F-39).**
   - Change: `git grep -e <q> --`, and reject ref names that start with `-`.
   - Test: `--open-files-in-pager=touch x` creates nothing.
3. **Interim `--share` guard (F-1 interim).**
   - Change: refuse `--share` and any non-loopback bind. Bind QUIC to loopback.
   - Test: `up --share` exits 2 with a clear message.
4. **Bearer token middleware and one-shot WS tickets (F-1, F-38, F-41).**
   - Change: the token lives in `<data>/api-token` (mode 0600).
   - Clients: the Mac app reads the token file; paired devices get it through the pairing flow.
   - Test: a route-table sweep that asserts 401 without the token. `/ws` without a ticket is refused.
5. **Symlink-safe paths (F-40).**
   - Change: data directory set to 0700 (F-50).
   - Test: a symlink to `/etc` cannot be read through the files API.

### Stage 2: daemon reliability

1. **Bounded queues (F-12, F-11).**
   - Change: bounded WS out-queue that closes on overflow, and an LRU `CommandOutputHub`.
   - Test: a client that never reads is closed with at most 512 queued frames. Command 201 evicts command 1.
2. **One locked write path (F-14 rest).**
   - Change: `commit_locked` for the four bypass sites.
   - Test: a concurrent `SendTurn` and a schedule edit keep both changes.
3. **Ordinals assigned under the lock (F-9).**
   - Test: steer mid-turn, then a feeder item. Both are kept with distinct ordinals.
4. **Provider supervisor (F-8, F-36, F-37).**
   - Change: process groups, TERM then KILL, a turn handle that unregisters on Drop, health check timeouts.
   - Test: a fake CLI that runs `sleep 300 &` leaves no `sleep` after Force stop.
5. **Codex and ACP correctness (F-6, F-7, F-35).**
   - Change: stderr tail, failure on EOF without a terminal message, JSON-RPC server requests (approvals), session resume.
   - Test: fake `codex` and fake ACP agents for each case.
6. **Honest steer and rollback (F-19, F-20, F-21).**
   - Change: steer delivered only on `Ok`, a rollback notice, supervised effect handles.
   - Test: a failing mock adapter produces no "delivered" and gives a notice item.
7. **Thread-scoped git routes (F-25).**
   - Change: optional `thread_id` on commit, push and PR, used from both apps.
   - Test: a commit from a worktree thread lands in the worktree.
8. **Retention (F-10, F-30).**
   - Change: streaming snapshots stored with empty payloads. Prune receipts and outbox rows. `delete_term` on thread delete. Index keyed by item id.
   - Test: 100 streaming snapshots keep the event table small. A deleted thread is not searchable.
9. **Schema versioning (F-27 rest).**
   - Change: `user_version`, migrations in transactions, a backup before migrating, refusal to open a newer database.
   - Test: a database with `user_version=99` gives a clean error.
10. **Lifecycle (F-29).**
    - Change: graceful shutdown on SIGTERM, lazy search for CLI commands. Honor "Continue threads after restarts" by resuming recovered threads when the setting is on.
    - Test: SIGTERM exits 0 within 2 s and the last indexed item is searchable after restart.
11. **Version negotiation (F-32, daemon side).**
    - Change: `/api/version` and a `protocol_unsupported` error.
12. **KV write logging (F-45).**
    - Change: the `warn_kv` helper, scheduler `last_run` set on failure.
13. **Startup readiness and durability (F-46).**
    - Change: print "ready" only after bind.

### Stage 3: Swift client correctness (after the connection work lands)

1. **`DispatchResult` for every dispatch (F-22 rest).**
   - Change: `postDispatch` returns a `DispatchResult`. Add an `actionFailure` banner. iOS restores the composer text on failure. `forkThread` selects only on 2xx.
   - Test: a `URLProtocol` stub returning 409.
2. **Epoch and selection tokens, `resetEnvironmentState()` (F-23, F-24).**
   - Test: a delayed response for thread A after B is selected is dropped. Switching environment clears settings.
3. **Settings writes checked, toggles revert on failure (F-44).**
4. **Shell decode and cache write off the main actor, assignments only on change (F-42).**
   - Test: a perf test with 500 threads.
5. **Bounded `commandOutputs`, observation instead of polling (F-43).**
6. **Version probe and one protocol constant in FondationKit (F-32, client side).**
7. **Persisted idempotency key per user action (F-34).**
8. **Move Swift to the cursor contract (section 3.2).**
   - Change: `apply(batch)` instead of refetch-on-event.

### Stage 4: modularity (pure moves first, then behavior choices)

1. **Split `FondationKit/SurfaceViews.swift`** into one file per surface (a pure move).
2. **Move shared pieces into FondationKit:** lucide icons, one SVG path parser, `TimelineBlock` (iOS version), the composer trigger logic.
   - Delete the copies in both apps.
   - Add FondationKit tests for each.
3. **Settle each Mac/iOS behavior difference deliberately**, one shared FondationKit function each, with a test:
   - compaction estimate
   - snooze presets
   - unread
   - workflow attribution
   - `relative`, `usd`, `countdown`
4. **Workflow, usage-limit and schedule DTOs and clients move into FondationKit.** The apps stop using `URLSession` directly.
5. **Split the domain stores out of `FondationStoreViewModel`** in this order: Settings, Git and diff, Terminal and devices, then Thread with Timeline, then Connection. Keep forwarding properties until the last caller moves.
6. **Rust visibility and handlers.**
   - Change `pub mod` to `pub(crate)` except the paths `fondationd` uses.
   - Move the `lib.rs` handlers into `http/{git,terminal,prs,...}.rs`.
   - Add in-crate folders `cloud/`, `forge/`, `preview/`, `usage/`, `secrets/`.
7. **Break the `build_router` and `cloud_relay` cycle**, then extract `fondation-policy` and `fondation-cloud`.
   - Test: `cargo tree -p fondation-cloud` shows no `fondation-remote`.
8. **Merge the three PR endpoints into one contract.** Then build one shared PR detail view model. Consider `fondation-forge` only after that.
9. **Extract `fondation-runtime`** (`CommandBus`, `EventFanout`, `EffectRunner`, `OutputHub`) out of `fondation-remote`.
10. **Add a unit test target to each app** for the logic that stays app-side.

Deliberately not proposed: renaming `fondation-remote`, or creating small tangled crates (`usage`, `devices`). Those add traits with a single implementation and no safety gain.

## 6. Phase 2: fixes applied (with tests)

All of these are local, keep existing behavior on the success path, and avoid the areas under concurrent edit:
- relay tunnel, `FondationAPI.swift` connection code, `AccountStore`
- error card, minimap, sidebar account bar
- widgets, simulator streaming, usage and branch banner

### 6.1 Boot recovery of runs left in flight (F-3)

- **New module:** `crates/fondation-remote/src/boot_recovery.rs`. It is called once from `fondationd up` (`crates/fondationd/src/main.rs`), before the server accepts clients. It is never called from CLI subcommands, which may run next to a live daemon.
- **Behavior:**
  - `AwaitingCheckpoint`: the turn is completed again. That captures the lost checkpoint and drains the queue.
  - `Starting`, `Running`, `AwaitingInput`, `Compacting`: the run fails with code `daemon_restarted` and the message "Fondation restarted while this turn was running. Send a message to continue."
  - Each boot uses a fresh idempotency key, so a recovery that failed is retried at the next boot.
- **Supporting change:** the orchestrator keeps the real start time when a completion is replayed from `AwaitingCheckpoint`.
- **Tests:**
  - `boot_recovery::tests::recovery_command_per_state`
  - `boot_recovery::tests::runs_left_in_flight_end_and_the_thread_accepts_a_new_turn`: two threads, Running and Starting. Both end, a second pass finds nothing, and a new `SendTurn` is accepted.

### 6.2 Stale terminal reports are ignored (F-4)

- **Change:** `fondation_orchestrator::is_stale_terminal_report` now guards `ProviderTurnCompleted` and `ProviderTurnFailed`.
  - A report for a run that is not the thread's current run is ignored.
  - A failure for a run the user stopped is ignored, so the thread stays Cancelled with no error banner.
  - A completion after Stop still goes through, so the stopped turn's files are checkpointed as before.
- **Tests:**
  - `stop_then_signal_exit_stays_cancelled_without_error_item`
  - `late_terminal_reports_of_an_old_run_leave_the_new_run_alone`

### 6.3 Provider stdout and process hygiene (F-5, F-8 partial, F-36 partial, SILENT-6)

- **New module:** `crates/fondation-providers/src/line_reader.rs`.
  - It decodes invalid UTF-8 lossily and skips lines over 64 MiB.
  - It stops only at EOF or a real I/O error.
  - Used by the Claude, Codex and ACP read loops.
- **Claude adapter:**
  - On a read error, the CLI is killed before `wait`, so the turn ends as a visible failure instead of hanging.
  - The stderr tail wait is bounded to 5 s. A grandchild holding stderr no longer blocks the turn.
- **All three spawns:** `kill_on_drop(true)`. An early return or a dropped turn future no longer orphans the CLI.
- **Codex and ACP:** writing to the agent's stdin is no longer `let _ =`. A dead agent now fails the turn instead of looking completed.
- **Tests:**
  - `line_reader::tests` (3 tests)
  - `crates/fondation-providers/tests/claude_stdout_robustness.rs`: a fake `claude` prints a binary line between stream-json lines. The answer after it and `TurnCompleted` both arrive.

### 6.4 A queued message is never lost by the drain (F-16)

- **Change:** `DrainTurnQueue` (`crates/fondation-remote/src/lib.rs`):
  - logs a pop failure;
  - if the `SendTurn` is refused, puts the message back at the head with the new `FondationStore::requeue_turn_front`, where the user still sees it, and logs the reason.
- **Test:** in the store test (6.5), the requeued turn drains before a later one.

### 6.5 Unreadable rows no longer brick state, pages or the queue (F-27 partial, SILENT-1 second half)

- **Change** (`crates/fondation-store/src/lib.rs`):
  - An undecodable turn item is skipped and logged in the state load and in `get_thread_page`, instead of failing every dispatch or the whole page.
  - An undecodable queued turn is skipped in the state load. When it is at the head of the queue, `pop_queued_turn` drops it (logged) and pops the next one. Before, it rolled back and stalled the queue forever.
- **Test:** `unreadable_rows_are_skipped_instead_of_bricking_state_page_and_queue`. It covers a garbage item, a garbage queue head and a valid queued turn, then `requeue_turn_front` ordering.

### 6.6 Events are published in commit order (F-14 partial)

- **Change:** `FondationRuntime::dispatch` now sends committed events while it still holds `dispatch_lock`. `broadcast::send` never blocks.
- **Test:** `crates/fondation-remote/tests/dispatch_order.rs`. 8 workers dispatch 40 commands each concurrently, and the subscriber sees strictly increasing seq.

### 6.7 Asset hash validation (F-15)

- **Change:** `AssetStore::get_bytes` refuses anything that is not a 64-character hex digest (new `fondation_auth::is_blake3_hex`). `blob_path` no longer slices, so a multi-byte character cannot panic. Real assets are unaffected because `put_bytes` names them by their BLAKE3 hex.
- **Test:** `pairing_uri_and_asset_store_work` now also covers `../secret.txt`, `../../secret.txt`, `é`, the empty string, `zz` and `/etc/passwd`.

### 6.8 MCP bridge no longer resets settings (F-17)

- **Change:** `t3_environment_preferences_update` and `t3_theme_set` return `settings_read_failed: ...` when the stored settings cannot be read, instead of saving defaults over them.
- **Test:** `theme_set_never_saves_defaults_over_unreadable_settings`. The stored JSON is left byte-for-byte untouched.

### 6.9 Every refused send reaches the composer (F-22 partial)

- **Change:** `FondationStoreViewModel.dispatchFailureMessage(status:body:)` in `FondationAPI.swift`.
  - Any non-2xx answer to `sendTurn` now sets `sendTurnFailure`. Before, only 0, 5xx and 400 did.
  - The texts are unchanged for parity.
- **Test:** `apple/Packages/FondationKit/Tests/FondationKitTests/DispatchFailureMessageTests.swift`.

### Verification (2026-12-15)

- **`cargo clippy --workspace --all-targets -- -D warnings`:** passes.
- **`cargo test --workspace`:** passes, 0 failures. `fondation-remote` alone runs 442 lib tests. Run outside the sandbox because the e2e tests bind ephemeral local ports. No reserved port was used.
- **`cargo fmt --all -- --check`:** clean for every file changed here. The remaining diffs are in files other agents are editing right now:
  - `fondation-providers/src/claude_session.rs`
  - `fondation-providers/src/lib.rs`, the failure classification near line 2090
  - `fondation-providers/tests/claude_failure_reasons.rs`, `claude_inherited_env.rs`, `claude_resume_fallback.rs`
  - `fondation-remote/src/widgets/spec.rs`
- **`swift test` (FondationKit):** passes. 184 tests in 50 suites, plus the 38 and 16 test runs of the other test products.
- **Mac build (`FondationMac`) and iOS build (`FondationMobile`, generic iOS):** both `BUILD SUCCEEDED`. Run after `xcodegen generate`, with derived data `/tmp/fondation-install-dd/arch` and team M968YV4J8W, signing off for the compile check.

### Not done in phase 2, on purpose

- **Security fixes F-1 and F-2.** They change how the daemon answers browsers and LAN peers and need a go (stage 1).
- **Bounded WS queues, ordinal assignment, process groups, Codex/ACP protocol work.** Medium risk; each is a stage 2 step with its own tests.
- **Swift connection, selection and cache fixes (F-23, F-24, F-31, F-33, F-42).** That code is under concurrent edit. F-24, where switching environment can overwrite the other machine's settings, should go to the connection owner first.

## 7. Security fix applied (F-2, and the `--share` part of F-1)

Date: 2026-12-15. Scope: the daemon's HTTP and WebSocket front door. No Swift change was needed.

### What changed

- **New module `crates/fondation-remote/src/local_guard.rs`.** One middleware, outermost in `build_router`, runs three checks before any route.
- **Permissive CORS removed.** `CorsLayer::permissive()` is gone from `build_router`. No answer carries `Access-Control-Allow-Origin`, so a page on another origin cannot read any response, and preflights get no CORS grant.
- **Host allowlist (DNS rebinding).** Accepted `Host` names:
  - `127.0.0.1`, `localhost`, `[::1]`, any port.
  - IP literals (there is no DNS name to rebind).
  - `*.ts.net` names, for `tailscale serve` and MagicDNS.
  - Names listed in `FONDATION_ALLOWED_HOSTS` (comma-separated), for other share setups.
  - Any other `Host` gets 403. A request with no `Host` is not from a browser and passes this check.
  - The port is not checked. The iOS relay tunnel and SSH forwards present their own local port, and a rebinding page cannot choose the host part.
- **Origin check (CSRF, cross-site WebSocket).**
  - Applies to every method except GET, HEAD and OPTIONS, and to every WebSocket upgrade.
  - A request with no `Origin` passes: URLSession, the CLI (tungstenite), agent MCP clients and the relay tunnel send none.
  - A request whose `Origin` is the daemon itself passes (authority equal to `Host`).
  - Any other `Origin`, including `null`, gets 403.
  - A plain cross-origin GET is answered without CORS headers, so the page cannot read it. It is not refused, so links and images keep working.
- **API token for non-local peers (`--share`, LAN, `tailscale serve`).**
  - A request is local when all three hold: the TCP peer is loopback, the `Host` is a loopback name, and there is no `Forwarded`, `X-Forwarded-For` or `Tailscale-User-Login` header.
  - Any other request must send `Authorization: Bearer <token>`, or it gets 401 with `WWW-Authenticate: Bearer`.
  - The token is in `<data>/api-token`. It is 32 random bytes in hex, created at first start with mode 0600. A looser mode is reset to 0600. The token is never printed or served over HTTP. `fondationd up --share` prints only the file path.
  - If the token file cannot be read or created, non-local requests are refused (fail closed).
  - `GET /api/health` stays open, so a remote probe can still see that the daemon is up.
- **Fondation Connect tunnel exempt from the token.** The private tunnel listener in `cloud_relay.rs` adds a `TunnelPeer` marker (`local_guard::mark_tunnel`). Relay and LAN direct sessions are already authenticated by Noise_IK and device certificates. Host and Origin rules still apply to them.
- **QUIC bound to loopback.** `serve_http` binds the QUIC listener to `127.0.0.1` even with `--share`, because QUIC frames carry no authentication yet (F-1).

### Clients

- **Mac app.** It launches `fondationd up --port N` and talks to `http://127.0.0.1:N`, which is loopback with no Origin. No change. Checked live with URLSession: a POST gets past the guard, and `URLSessionWebSocketTask` opens on `/ws-json` and on `ws://localhost:N/ws`.
- **iPhone through Fondation Connect.** `AccountRelayTunnel` serves `http://127.0.0.1:<phone port>`. The daemon receives those streams on its tunnel listener, so the token is not needed. No change.
- **CLI, agent MCP servers (`/mcp/...`), webhooks through the relay.** Loopback or tunnel, no Origin. No change.
- **Needs action: direct HTTP from another machine.** This covers `--share`, `service install --share` and `tailscale serve`. These clients must now send `Authorization: Bearer <contents of <data>/api-token>`. No shipped client uses that path today. Before it is offered in the UI, the pairing flow must hand the token to the paired device (stage 1, step 4).

### Tests

- **Unit tests, `local_guard::tests` (11):**
  - Loopback hosts pass.
  - Rebinding hosts are refused: `evil.example`, `localhost.evil.example`, `user@127.0.0.1`, a bad port, an empty Host.
  - A foreign or `null` Origin is refused on POST, PUT and WS upgrades, and also through the tunnel.
  - Same-origin requests and requests with no Origin pass.
  - LAN, Tailscale and extra host names need the token, and the right token passes.
  - `tailscale serve` and `X-Forwarded-For` on loopback need the token.
  - The tunnel skips the token.
  - A missing token fails closed.
  - IPv4-mapped loopback counts as local.
  - The token file is created once with mode 0600, and a loose mode is tightened.
- **Integration tests, `tests/local_guard_e2e.rs` (4).** They use a real listener with peer addresses recorded, as `serve_http` does, and raw HTTP so `Host` and `Origin` are exactly what a browser sends:
  - Host and Origin matrix, no CORS header, preflight not granted.
  - WS upgrades: 101 native, 403 cross-site, 403 rebinding. The tungstenite client still connects.
  - `tailscale serve`-style requests: 401 without the token, 401 with a wrong token, 200 with the right one, health open.
  - A real LAN peer: the daemon listens on `0.0.0.0` and the test connects from this machine's LAN address. 401 for HTTP and WS without the token, 200 and 101 with it.
- **Live check: throwaway daemon on port 47811 with a temporary data directory and `--share`.**

  | Request | Status |
  |---|---|
  | Native GET | 200 |
  | `Host: evil.example` | 403 |
  | POST with `Origin: https://evil.example` | 403 |
  | Native POST | 422 (reached the route) |
  | Cross-site WS | 403 |
  | Native WS | 101 |
  | Preflight | no CORS header |
  | LAN IP, no token | 401 |
  | LAN IP, with token | 200 |
  | LAN IP, `/api/health` | 200 |

  `api-token` was `-rw-------`. QUIC listened on `127.0.0.1:47812`.

### Verification

- **`cargo fmt --all -- --check`:** clean.
- **`cargo clippy --workspace --all-targets -- -D warnings`:** passes.
- **`cargo test --workspace --no-fail-fast`:** run outside the sandbox. Every suite passes, including the 453 `fondation-remote` lib tests and the 4 new e2e tests, except one known flaky test.
  - The flaky test is `memory_backup_e2e`: "thread is busy". It sends the next turn as soon as the fake agent logs, before the previous turn has settled. This race existed before this change.
  - It passes alone, 6 times out of 6, including with `cargo test --workspace --test memory_backup_e2e`. Its MCP calls through the guard succeed.

### Still open

- **F-1 remainder:**
  - One-shot WS tickets.
  - Scopes bound to the token.
  - QUIC frame authentication.
  - Token delivery to paired devices for direct HTTP.
- **Residual risk:** GET routes with side effects can still be triggered cross-site by a page, for example with an `<img>` tag, though the page cannot read the answer. Moving side effects off GET is a stage 2 cleanup.
- **`SECURITY.md`** still describes Ed25519 and ticket authentication that the HTTP surface does not perform. It should be updated together with the rest of F-1.
