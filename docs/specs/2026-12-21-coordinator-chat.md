# Non-blocking main chat that delegates to background sub-agents (#12) (2026-12-21)

Owner request: "The chat the user is in stays almost always free, as a place to drop ideas.
The real work runs in sub-agents started by the chat, so the main conversation never blocks."
The main chat is a coordinator: it replies fast, starts sub-agents, shows each as a live card,
brings back results and questions, routes new messages, and works with Claude Code, Codex and
OpenCode on macOS and iOS. Design only.

## 1. Current behavior

Most of the plumbing exists. The missing parts are the wiring to normal sessions, the way
back from child to parent, and limits.

### Delegation in the daemon

- `OrchestrationCommand::DelegateSubagent` creates a child thread (`parent_thread_id`,
  `link_origin = "delegate"`, `group_name = "subagents"`), a `Subagent` card in the parent and
  the child's first message, then starts the child's turn
  (`crates/fondation-orchestrator/src/lib.rs:1839-1968`). Children get a generated title
  since 58912d84 (`crates/fondation-remote/src/dispatch_hooks.rs:91-98`).
- MCP tools in the catalog: `delegate_task`, `task_status`, `task_cancel`,
  `fondation_thread_send`, `fondation_background_wait`, `fondation_pending_request`,
  `fondation_submit_output` (`crates/fondation-mcp/src/lib.rs:64-292`), handled in
  `crates/fondation-remote/src/mcp_bridge.rs:22-301` and `mcp_tools_threads.rs:143-757`.
  An agent can answer its descendants' approvals and questions (`mcp_tools_threads.rs:627-727`).
- `delegate_task` **defaults to the `replay` provider** when no target is given
  (`mcp_bridge.rs:66-71`).

### Gaps

| # | Gap | Where |
| --- | --- | --- |
| G1 | No normal Claude, Codex or ACP session gets the Fondation MCP server. `TurnRequest.mcp_endpoint_url` is set but read only by the native bots engine. | `crates/fondation-providers/src/lib.rs:73`, `crates/fondation-remote/src/lib.rs:977-990`, `bots_native.rs:1248`; adapters read only `session_mcp.servers` (`claude.rs:167`, `lib.rs:404`, `acp.rs:803`) |
| G2 | The parent's `Subagent` card stays "running": nothing updates it when the child completes, fails or waits. | `crates/fondation-orchestrator/src/lib.rs:1970` (no parent update) |
| G3 | No result goes back to the parent chat; the coordinator only learns by polling `task_status` / `fondation_background_wait`. | `mcp_tools_threads.rs:357-398` |
| G4 | Child questions (`UserInputRequest`) are not in `/child-approvals`; the Mac shows only a banner that opens the child. | `crates/fondation-runtime/src/thread/child_approvals.rs:28`, `apple/Apps/FondationMac/Sources/ShellViews.swift:336-347` |
| G5 | No concurrency limit: every `StartProviderTurn` is its own `tokio::spawn`. | `crates/fondation-remote/src/dispatch_hooks.rs:217-244`, `lib.rs:586` |
| G6 | `delegate_task` default provider `replay`. | `mcp_bridge.rs:66-71` |
| G7 | Provider-native sub-agents (Claude `Task`, Codex) show as plain tool rows, not cards. | `crates/fondation-providers/src/claude.rs:346-348`, :489-498; `codex_items.rs:513-534` |

### Apps

- Card: `case "subagent"` row with role, status and "Open subagent"
  (`apple/Packages/FondationKit/Sources/FondationKit/SharedViews.swift:578-620`).
- Mac: Subagents side panel with Open, Stop, Retry, status from the child's `runState`
  (`apple/Apps/FondationMac/Sources/SubagentsPanel.swift:18`, `TimelineSubagentStatus.swift:30-54`).
- iOS: "Background work" line and sheet, agent cards with live status, inline child approvals
  (`apple/Apps/FondationMobile/Sources/MobileSubagents.swift:9-23`,
  `MobileThreadBSubagents.swift:5-494`,
  `apple/Packages/FondationKit/Sources/FondationKit/MobileThreadAChildApprovals.swift:17-101`).
- Child activity view: `GET /api/threads/{id}/native-child-work`
  (`crates/fondation-runtime/src/thread/native_child_work.rs:97`).

## 2. Proposed design

### 2.1 Coordinator mode

A thread setting `mode: normal | coordinator`. New chats use the default from Settings
(open question 1). A coordinator thread:

- runs on the provider and model the user picked, like any thread;
- gets a session MCP server `fondation-agents` (`/mcp/agents/{thread_id}`, per-thread bearer
  token, same pattern as `fondation-memory`), added through `session_hooks.rs`. This fixes G1
  for coordinators only; normal threads are unchanged;
- gets a fixed instruction note: "You coordinate. Answer quick questions yourself in a few
  sentences. For any work that needs tools, files or more than about 30 seconds, call
  `agent_start` and reply in one line. Never do long work in this thread."

### 2.2 Tools of `fondation-agents`

| Tool | Effect |
| --- | --- |
| `agent_start { title, task, provider?, model?, isolation? }` | `DelegateSubagent`; provider defaults to the coordinator's own instance (fixes G6) |
| `agent_send { agent, text }` | `FollowUp` on the child (auto Queue or Steer from #11) |
| `agent_status { agent? }` | status, elapsed, last step, pending request |
| `agent_stop { agent }`, `agent_retry { agent }` | `CancelRun`; retry re-sends the original task to a fresh child |
| `agent_answer { request_id, ... }` | answers a child approval or question only when the user told the coordinator to |

Existing catalog handlers are reused; this server is a narrow, documented subset with real
schemas (the catalog's schemas are free-form objects).

### 2.3 Live cards (G2)

The orchestrator updates the parent's `Subagent` card whenever a child's run state changes
(started, running, waiting for input, completed, failed, cancelled): one `TurnItemUpserted`
on the parent per change, with `status`, `started_at_ms`, `ended_at_ms`,
`pending_request_kind`. Elapsed time is drawn by the apps from `started_at_ms`.

### 2.4 Results back to the main chat (G3)

When a child's turn ends, the daemon appends a `SubagentReport` item to the parent:
outcome, a summary of 1 to 3 sentences, and the link to the child. The summary is the
child's final message cut to 400 characters, or a small-model summary when longer (same
runner as titles). The coordinator's next turn receives the reports since its last turn in
its prompt prefix (same path as `handoff_context`), so it knows without polling.

No automatic coordinator turn on each report (keeps the chat free and cheap); see open
question 3.

### 2.5 Questions and approvals in the main chat (G4)

- `/child-approvals` becomes `/child-requests` and includes `UserInputRequest`, secret and
  feedback requests of all descendants.
- Mac and iOS render them inline in the coordinator chat, above the composer, with the child's
  title ("Fix login tests asks: ..."), answered in place. The Mac banner stays as a fallback.
- Push: a child waiting for input already notifies (`crates/fondation-remote/src/mobile_push.rs:286-300`);
  the notification opens the coordinator chat, not the child.

### 2.6 Routing new messages

- Coordinator idle: the message starts a coordinator turn; the model chooses to answer,
  `agent_start`, or `agent_send` to a running child. The model has the context; no separate
  classifier.
- Coordinator turn running (short by design): #11 automatic Queue or Steer applies.
- Explicit routing: replying to a card (swipe on iOS, Reply on Mac) sends the message straight
  to that child with `agent_send`, no coordinator turn.

### 2.7 Limits (G5)

- Per coordinator: at most 4 running children (setting). Extra `agent_start` calls create the
  child in a new state `waiting_to_start` with its card "Waiting to start".
- Per provider account: at most 6 concurrent turns across all threads (setting), enforced by
  a semaphore in `execute_effect` before `StartProviderTurn`. Cards show "Waiting for a slot".
- Nesting: children do not get `fondation-agents` (depth 1) unless the owner allows it.

### 2.8 Card actions

Open (child activity as a sheet on iOS, side panel on Mac; existing views), Stop, Retry,
"Open as thread" (moves the child to the thread list as a top-level thread, keeps the link).

### 2.9 Providers

- Claude Code: `--mcp-config` with `fondation-agents` and `--allowedTools=mcp__fondation-agents`
  (`session_mcp.rs:76`). Claude's own `Task` sub-agents stay as they are inside a child.
- Codex: `mcp_servers.fondation-agents` (`session_mcp.rs:116`).
- OpenCode and ACP: `mcpServers` when the agent advertises HTTP MCP (`acp.rs:803`); the
  instruction note goes in the prompt prefix (ACP gets no notes today). An ACP agent without
  HTTP MCP cannot coordinate: the mode is refused with a clear reason.
- Children can use any provider, including a different one from the coordinator.

## 3. Alternatives

| Option | For | Against |
| --- | --- | --- |
| A. Coordinator is the thread's own LLM with `fondation-agents` (proposed) | Works for all providers; the model understands the request; reuses delegation | One coordinator turn per message (seconds, tokens) |
| B. Daemon router without an LLM turn: every message becomes a sub-agent (or a steer, from the #11 classifier) | Main chat literally never runs; cheapest | No quick answers; poor task splitting; titles and summaries only |
| C. Rely on provider-native sub-agents (Claude `Task`, Codex) | No new code for delegation | Runs inside the main turn, so the chat still blocks; no cross-provider; G7 |
| D. Every message opens a new top-level thread | Trivial | Loses the single conversation the owner wants |

Recommendation: **A**, with B's explicit routing (reply to a card) as a fast path.

## 4. Data model and API changes

- `ThreadSummary.mode: ThreadMode { Normal, Coordinator }` (serde default `Normal`).
- `TurnItemKind::Subagent` gains `title`, `started_at_ms`, `ended_at_ms`,
  `pending_request_kind` (all optional).
- New `TurnItemKind::SubagentReport { child_thread_id, outcome, summary }`.
- New `RunState::WaitingToStart` for children held by a limit.
- Command `SetThreadMode { thread_id, mode }`; child state changes trigger parent card
  updates inside `decide` (pure, no I/O).
- HTTP: `/mcp/agents/{thread_id}`; `GET/POST /api/threads/{id}/child-requests`;
  `POST /api/threads/{id}/promote`.
- Settings: `coordinator.default_for_new_chats`, `coordinator.max_children`,
  `turns.max_per_account`.
- Old apps ignore unknown item kinds (they render nothing); check that they do.

## 5. Migration

Existing threads stay `normal`. Existing delegate children keep working; their cards start
updating once the new daemon sees their next state change. `/child-approvals` stays as an
alias for one release.

## 6. Risks

- The coordinator does the work itself instead of delegating (models like to help directly).
  Mitigation: instruction note, and the coordinator thread gets no write tools from Fondation;
  measure how often its turns exceed 30 s.
- Cost: several children on paid accounts at once. Limits and a visible count of running
  agents on the chat header.
- Conflicts: two children editing the same repository. Default `isolation` per child is a
  question (worktrees are forbidden in the owner's dev setup, but the product feature exists).
- Summaries lose detail; the card always links to the full child activity.

## 7. Test plan

- Orchestrator unit tests: card follows child states; report appended once per child turn;
  `waiting_to_start` held and released by limits; reports reach the coordinator prompt prefix.
- MCP tests: `fondation-agents` tools with bearer binding (a coordinator cannot touch another
  thread's children); default provider is the coordinator's.
- Provider tests: the server reaches Claude (`--mcp-config`), Codex (`mcp_servers`), ACP
  (`mcpServers`) sessions, with Replay plus one real run each on the Mac bench.
- E2E user scenario (Mac bench and `iPhone` simulator, Replay provider): send two ideas in a
  row, see two cards, answer a child question from the main chat, stop one, retry it, open
  one as a thread, the chat stays sendable throughout.

## 8. Open questions for the owner

1. Coordinator mode for every new chat by default, or a per-chat switch (and which default)?
2. Children's default provider: same as the coordinator (proposed), or a setting
   ("work agent: Codex, coordinator: Claude")?
3. When a child finishes, should the coordinator speak on its own (a short automatic turn),
   or only show the report card (proposed) until the user writes?
4. Limits: 4 running children per chat and 6 turns per account OK?
5. Isolation: should each child get its own worktree by default when they touch the same
   repository, or share the checkout?
6. May children start their own sub-agents (depth 2+)?
7. Should a child's approvals be answerable by the coordinator agent when the user says
   "approve everything for the tests agent", or always by the user only?

## 9. Owner decisions (2026-12-21)

1. Coordinator mode is a per-chat switch, off by default for now.
2. Children use the coordinator's provider by default, changeable.
3. When a child finishes, a result card appears; the coordinator speaks only when asked.
4. Limits: 4 children per chat, 6 running turns per account.
5. Children work in the shared checkout (worktrees are not used).
6. One level only: children cannot start children.
7. The coordinator may approve for a child only on an explicit user instruction.
