# Chat reliability audit (2026-12-17)

Static read-only audit of everything a chat goes through: provider adapters (`crates/fondation-providers`), turn lifecycle (`crates/fondation-orchestrator`, `crates/fondation-remote`), persistence and event delivery (`crates/fondation-store`, websocket stream), and the Mac and iPhone clients (`apple/`). Branch `feat/bots` at `d9ad278` plus uncommitted work. Every finding comes from reading the code path; nothing was run. The top finding of each part was re-checked by hand against the source.

Goal: a chat never ends up stuck, silent, wrong or unusable. Every failure is visible, recovers on its own, or can be retried in one tap, and never corrupts the thread.

Severity: **P0** message lost, thread stuck forever, daemon down, or wrong thread. **P1** visible broken behavior with a workaround. **P2** degraded behavior or edge case.

## Summary

| Part | Scope | P0 | P1 | P2 | Total |
|---|---|---|---|---|---|
| A | Provider adapters | 4 | 6 | 4 | 14 |
| B | Turn lifecycle (orchestrator, daemon effects) | 5 | 8 | 4 | 17 |
| C | Store and event delivery | 4 | 6 | 4 | 14 |
| D | Mac and iPhone clients | 5 | 9 | 3 | 17 |
| **All** | | **18** | **29** | **15** | **62** |

Duplicates across parts were merged (steer delivery, ignored terminal dispatch, queue after restart, stale approval cards, cancelled-run items, state rebuild cost).

## A. Provider adapters

| # | Sev | Where | Failure | Fix |
|---|---|---|---|---|
| A1 | P0 | `fondation-providers/src/lib.rs:232`, `fondation-remote/src/lib.rs:1274` | `steer_turn` is a no-op default for every adapter, yet the daemon marks the steer delivered. A message sent while the agent works never reaches it. | Implement steer for Claude (stdin user line) and Codex (`turn/steer`); for others, convert to a queued turn. Mark delivered only on `Ok`. |
| A2 | P0 | `lib.rs:3983-4131` | ACP agent-to-client requests (`session/request_permission`, fs requests) are never answered. The turn hangs on "Working" forever; the watchdog is already disarmed by progress. | Answer every request: permission to an approval card, anything else a JSON-RPC error. |
| A3 | P0 | `lib.rs:4077`, `4022-4034`, `4148-4153`, `3923` | ACP prompt error, `session/new` error and agent crash all end as `TurnCompleted`. `session/new` error binds session `"s1"`. stderr is `Stdio::null()`. | Track the ending, send `TurnFailed` with a stderr tail, never bind a fake session id. |
| A4 | P0 | `lib.rs:2240-2244`, `2292` | After a Claude `is_error` result, the loop waits for stdout close and `child.wait()` with no limit (SessionEnd hooks up to 600 s). Thread stays "Working". | Same bounded wait and background cleanup as the success path. |
| A5 | P1 | `lib.rs:1991-2155` | Sub-agent lines (`parent_tool_use_id`) are merged into the main reply and top-level tool rows. | Skip or nest lines with a parent tool use id. |
| A6 | P1 | `lib.rs:2956-3043` | Codex `turn/completed` and `error` are not filtered by thread or turn id. A sub-agent completion can end the parent turn. | Compare `threadId` / `turn.id` with the bound ones. |
| A7 | P1 | `lib.rs:3066`, `4148` | Codex and ACP are SIGKILLed at turn end, before they persist the session. Next resume can miss the last exchange. | Close stdin, bounded wait, then kill. |
| A8 | P1 | `lib.rs:2187-2191`, `2498`, `3023-3027`, `3081` | Withdrawn approvals (cancel request, resolved, process end) stay open and clickable in the UI; clicking does nothing. | Upsert the approval card as expired. |
| A9 | P1 | `lib.rs:2206-2214`, `2650` | Rate limit reset is always now + 5 min and auto-resume is on. Retries every 5 min against a limit lasting hours. | Parse the reset epoch; no auto-resume without one. |
| A10 | P1 | `lib.rs:4008-4076`, `2265`, `2293`, `2879` | Early `?` returns skip cleanup: dead pid kept in `running_pids` (Stop can signal a reused pid), question cards left open, bare "Broken pipe" error. | Single exit path with cleanup; classified `TurnFailed` with stderr tail. |
| A11 | P2 | `claude_session.rs:335-339` | Byte index from `to_lowercase()` used on the original string. Some non-ASCII stderr panics `run_turn`. | `to_ascii_lowercase` or `char_indices`. |
| A12 | P2 | `lib.rs:2263`, `2323` | Non-zero exit after a good `result` turns a delivered answer into `TurnFailed`. | When `finished_ok`, report success and log the code. |
| A13 | P2 | `line_reader.rs:43-57` | Lines over 64 MB are dropped with only a log. A dropped `result` gives an empty answer. | Add a system notice to the turn. |
| A14 | P2 | `lib.rs:4056-4063` | ACP `set_model` / `set_mode` errors are ignored; the turn runs on another model silently. | Check `error`, show a warning notice. |

## B. Turn lifecycle

| # | Sev | Where | Failure | Fix |
|---|---|---|---|---|
| B1 | P0 | `fondation-orchestrator/src/lib.rs:1672-1685`, `1746-1763`, `1800-1813` | Steers queued while a question, secret or feedback waits are moved to `pending_steers` but no `DeliverSteer` is emitted (only approvals emit it). Completes A1. | Emit `DeliverSteer` in all answer paths. |
| B2 | P0 | orch `lib.rs:752-759` | `DeleteThread` on a working thread emits no cancel. The agent keeps editing files; Stop and Force stop return 404. | Refuse with `ThreadWorking` like archive, or cancel first. |
| B3 | P0 | orch `1891-1928`, remote `lib.rs:1377-1387` | Compaction is fake (fixed 120000 / 18500 numbers), has no busy check, and sets `Idle` over a running turn. A second CLI can then start on the same session. | Refuse when busy, check run id, then implement real compaction or remove the action. |
| B4 | P0 | remote `lib.rs:1388-1421`, `turn_queue.rs:47-56`, `270-281`, `fondation-store/src/lib.rs:851`, `1147` | Queued messages stop forever after a restart or crash: thread `Completed` with a queue, boot recovery skips it, `queue_held` hides it, `/queue/resume` answers 409. Outbox effects are retired, never replayed. | Boot drains idle or `Completed` threads with a queue; count them as held. |
| B5 | P0 | remote `lib.rs:1242-1258`, `815` | If `run_turn` returns `Ok` without a terminal event, or the effect panics, nothing ends the run. Thread stuck; `caffeinate` leaks. | After `run_turn` or on `JoinError`, dispatch `ProviderTurnFailed{provider_exited}` when the run is still waiting. |
| B6 | P1 | orch `653-659`, `2056-2075`, remote `813-818`, `862`, `1579` | `EnsureWorktree` and `StartProviderTurn` run in parallel; the first turn of a worktree chat, automation or subagent runs in the main checkout. | `StartProviderTurn` waits for the worktree and fails if it fails. |
| B7 | P1 | orch `1426-1444`, `1479-1528`, `1473-1477`, `2112-2170` | Provider events (request opened, turn started, items, usage limited, checkpoint) do not check the current run. After Stop, an old run can reopen `AwaitingInput`, take over a new run, or re-add items after "Edit from here". | One `is_stale` check (run id and live state) on every provider command. |
| B8 | P1 | orch `1360-1401`, remote `1340-1350` | Stop does nothing in `Starting` or `AwaitingCheckpoint`; checkpoint git capture has no timeout. | Cancel from `Starting` emits `CancelProviderTurn`; capture timeout with a `none` checkpoint fallback. |
| B9 | P1 | orch `1381`, `1395`, `1530-1599`, `1735-1834`, `boot_recovery.rs:55-58` | Approval, secret and feedback cards stay open after Stop or restart; answering them shows success and does nothing; double answers lower the count twice. | Close every open request on cancel, fail and boot; reject answers to closed requests. |
| B10 | P1 | orch `1516-1521`, `1552-1576` | Two parallel approvals: answering one switches to Running while the other waits. | Stay `AwaitingInput` while `pending_approvals > 0`; match the request id. |
| B11 | P1 | `secret_requests.rs:323-342` | A secret request outside a run sets `AwaitingInput` for up to 600 s (cannot send), or is wiped by `CheckpointCaptured`. | Standalone card, no run state change outside a run. |
| B12 | P1 | `turn_queue.rs:259-266`, remote `939`, `1013`, `1076`, `1357` | Send-now racing the drain reuses a run id; lifecycle receipts swallow the second run's events; thread stuck in `Starting`. | Atomic take (pop, requeue on failure); refuse `SendTurn` with a known run id. |
| B13 | P1 | remote `835-1242`, `force_stop.rs:69-78` | Force stop during environment resolution: the CLI still starts and writes into the chat. | Re-check `run_is_waiting` right before `adapter.run_turn`. |
| B14 | P2 | `fondation-store/src/lib.rs:1019-1090` | Queue writes change `queued_turns` outside the dispatch lock and without events; count drifts and blocks auto-settle. | Route through dispatch or recompute from `turn_queue`. |
| B15 | P2 | orch `204-214` | A late failure after `TurnCompleted` (state `AwaitingCheckpoint`) adds an error row to a finished turn. | Treat it as stale for the same run. |
| B16 | P2 | remote `lib.rs:1444` | `&thread_id[..8]` byte slice; a non-ASCII client id panics worktree setup. | `chars().take(8)`. |
| B17 | P2 | `fondation-store/src/lib.rs:491-600` | Queue edits clear the state cache; the next dispatch rebuilds all history under the dispatch lock. | Update the cache in place, or rebuild on a blocking thread. |

## C. Store and event delivery

| # | Sev | Where | Failure | Fix |
|---|---|---|---|---|
| C1 | P0 | `fondation-store/src/lib.rs:510`, `517`, `1183`, `1192`, `1221`, `1271`, `thread_archive.rs:70`, `fondationd/src/main.rs:358` | One undecodable project or thread row fails every dispatch, `/api/shell` and page loads; in the archive migration it makes `expect("open sqlite store")` crash the daemon at every start. No enum has `#[serde(other)]`. | Skip and log bad rows like turn items; no `expect` on store open; `#[serde(other)]` fallbacks. |
| C2 | P0 | `fondation-remote/src/lib.rs:3798-3800` | A lagging websocket subscriber gets a fresh shell instead of the missed events; if the shell build fails, `continue` drops them silently. | Close the socket so the client reconnects and reloads. |
| C3 | P0 | remote `lib.rs:938`, `999`, `1012`, `1075`, `1247`, `1587` | Every provider write is `let _ = dispatch(...)`: no log, no retry. A busy DB loses the final answer or the turn end; thread stays "working". | Log every failure; retry terminal commands with backoff. |
| C4 | P0 | store `lib.rs:643-647`, `775`, `856`, `1913` | Every streaming snapshot (whole text so far, every 50 ms) is inserted into `events`; nothing trims `events`, `command_receipts` or `outbox_effects`. Gigabytes of growth; reclaim `VACUUM` freezes all chats. | Do not log streaming snapshots; retention for receipts and outbox; incremental vacuum. |
| C5 | P1 | store `lib.rs:531-579`, `724-728`, `801-819`, remote `742-749` | The state cache is cleared at least once per turn; rebuild decodes every item of every thread under the dispatch lock. Large histories stall every chat. | Keep open requests, plans and checkpoints in indexed columns. |
| C6 | P1 | remote `783-785`, `mcp_bridge.rs:361`, store `968-1015` | Fork history is copied after the fork commits, errors ignored; one bad item leaves an empty fork; the fork card is copied into itself. | Copy in the same transaction, skip bad rows, filter the fork card. |
| C7 | P1 | `requests.rs:378-470`, `schedule_options.rs:857-893` | Some handlers write a stale thread copy outside the dispatch lock; a running thread is shown idle and later reports are ignored. | Go through dispatch, or reload inside the lock. |
| C8 | P1 | remote `lib.rs:1389-1412` | `pop_queued_turn` commits before the send; a crash between loses the message. | Delete only after the send commits. |
| C9 | P1 | `fondationd/src/main.rs:667-720` | CLI subcommands open their own store next to the running daemon: stale cache, no events, possible Tantivy writer lock panic. | Send CLI writes through the daemon API. |
| C10 | P1 | store `lib.rs:1189` | Shell lists at most 200 active threads; older ones vanish from the list. | Page the active list. |
| C11 | P2 | store `lib.rs:667` | Item-only writes do not advance `thread.last_seq`; iOS preload keeps a stale page, unread dot stays off. | Bump `last_seq` on every item write. |
| C12 | P2 | `timeline.rs:252-298` | Full timeline load is quadratic (prepend per 200-item page) and all in memory. | Collect then reverse once; cap the replay. |
| C13 | P2 | store `lib.rs:1279`, `guest_share.rs:735`, `automations_glue.rs:394` | Page limit silently clamped to 200; guest attachment lookup and usage counts are wrong. | Dedicated query or `load_all_items`. |
| C14 | P2 | `mobile_push.rs:595`, `thread_remote_agents.rs:179-191`, `thread_handoff.rs:696-703` | Push watcher ignores lag (missed approval or done pushes); ordinals chosen outside the lock can clash. | Rebuild watcher state on lag; assign ordinals inside the lock. |

## D. Mac and iPhone clients

Paths relative to `apple/`.

| # | Sev | Where | Failure | Fix |
|---|---|---|---|---|
| D1 | P0 | `Packages/FondationKit/Sources/FondationKit/FondationAPI.swift:849`, `MobileShell.swift:507` | `loadThread` always sets `selectedThreadId`; every send, steer, cancel, compact and approval reloads its thread. Send in A, open B, the view jumps back to A and the next message goes to A. | `select:` flag; only navigation selects. |
| D2 | P0 | `MobileThreadB1Outbox.swift:88-93` | The iOS outbox flush sends every thread's messages and pulls the user into each one. | Flush without `loadThread` selection (after D1). |
| D3 | P0 | `MobileShell.swift:1405`, `FondationAPI.swift:1084-1086` | Attachments sent while the agent works go to `steerRun`, which has no attachments: the files are dropped. | Steer only without attachments, otherwise queue the turn. |
| D4 | P0 | `MobileThreadAPending.swift:105-112` | The pending-tasks outbox deletes the message without checking the send result; `createThread` makes a new id on each retry. | Keep until 2xx; store thread id, run id and key on the task. |
| D5 | P0 | `FondationAPI.swift:1084-1095` | The steer path returns before resetting `sendTurnFailure` and `lastSendTurnStatus`; outbox and composer read stale results (message deleted or wrongly pushed back). | Reset at the top; steer sets its own status. |
| D6 | P1 | `ComposerTriggers.swift:964`, `1055` | Mac: a queued message refused by the daemon vanishes. | Restore text and attachments, show an error. |
| D7 | P1 | `FondationMacApp.swift:4303-4305` | Mac: a failed send clears the prompt; the text is lost. | Restore on failure. |
| D8 | P1 | `FondationMacApp.swift:4326-4350` | Mac: a refused new-thread create still sends to the unused id; prompt lost, no visible error. | Check `createThreadFailure`, restore, return. |
| D9 | P1 | `MobileShell.swift:1440`, `1446`, `1508` | iOS: attachments not restored when the host does not answer. | Restore `pendingAttachments`. |
| D10 | P1 | `MobileShell.swift:2087` | iOS outbox flushes only on `isConnected` change; it can sit on "Will send when connected" while connected. | Also flush on stream recovery, or a retry timer. |
| D11 | P1 | `FondationAPI.swift:893-895` | One failed page load leaves the skeleton (iOS) or nothing (Mac) forever on an idle thread. | Retry with `ReconnectBackoff`; error with a Retry button. |
| D12 | P1 | `FondationAPI+StreamApply.swift:150-163` | A page fetch that lands late drops items the stream appended after it. | Keep existing items above the fetched last ordinal. |
| D13 | P1 | `Models.swift:425-427` | Strict decode of `TimelinePage.items`: one unknown item blanks the thread and loops refetches. | Lossy array decode, log bad items. |
| D14 | P1 | `FondationAPI.swift:878-886` | "Load earlier turns" twice (or with preload) duplicates messages. | Merge by ordinal; guard concurrent loads. |
| D15 | P2 | `FondationAPI.swift:915-921` | Side chat response for an old id lands last; panel shows the wrong conversation. | Guard `sideChatThreadId == threadId`. |
| D16 | P2 | `FondationAPI.swift:476-500` | Switching environment keeps side chat, stream versions and refresh runner from the old daemon. | Reset them on URL change. |
| D17 | P2 | `MarkdownView.swift:192-214` | Multi-MB final message parsed on the main actor; UI freezes. | Background parse or plain text above about 200 KB. |

## Fix plan

1. **Wave 1, daemon P0 (Rust):** A1 + B1 steer delivery, A2 A3 ACP requests and errors, A4 Claude error timeout, B2 delete running thread, B3 compaction guard, B4 + C8 queue recovery, B5 turn safety net, C1 tolerant decode and no crash at open, C2 lag resync, C3 terminal dispatch retry.
2. **Wave 2, daemon P1 and P2 (Rust):** remaining parts A, B, C.
3. **Wave 3, clients (Swift):** part D, once the UI fix campaign in the other thread has landed (it is editing `FondationAPI.swift` and `MobileShell.swift`).
4. **Wave 4, guardrails:** a scripted fake provider (crash, hang after progress, garbage lines, huge lines, permission request, slow exit) driven by integration tests; the invariant "every run reaches a terminal state within a bounded time" enforced by a post-progress watchdog; tolerant decoding tests with unknown enum values on both Rust and Swift sides.

Every fix gets a regression test where the code path allows one.
