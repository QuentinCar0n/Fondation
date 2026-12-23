# One chat that follows all the others (control chat) (2026-12-23)

Owner request: "I want one chat that coordinates all the others: a linear conversation; if I
read only that thread I see all the work in progress and all the chats in progress. It should be
proactive: if something is unclear it can ask me questions, but precise ones. No assumptions on
functionality or design."

This branch adds the read only daemon base. It has no UI, and it decides nothing about how the
control chat behaves: see section 4.

## 1. Current behavior

| What | Where | Limit for this request |
| --- | --- | --- |
| Coordinator chats start, follow, stop and answer sub-agents (#12, [spec](2026-12-21-coordinator-chat.md)) | `crates/fondation-remote/src/coordinator_mcp.rs`, `coordinator.rs`, `crates/fondation-orchestrator/src/subagents.rs` | Only the sub-agents it started, one level deep (`own_child`) |
| Open requests of a thread's descendants | `crates/fondation-runtime/src/thread/child_approvals.rs` | Descendants only; carries the whole request |
| Every active thread: `GET /api/shell`, `GET /api/shell/active` | `crates/fondation-store/src/lib.rs` (`get_shell_snapshot`) | Raw rows for the apps: folders, session ids, failure messages; ordered by last change |
| `fondation_thread_list`, `fondation_thread_read` on the general `/mcp` server | `crates/fondation-remote/src/mcp_bridge.rs` | Same raw rows; the coordinator's own server does not have them |
| Push when a chat waits, fails, hits a limit or finishes | `crates/fondation-remote/src/mobile_push.rs` (`classify_for`) | To the devices, not to a chat |
| Live changes: `EventDelta` frames on `/ws` and `/ws-json` | `crates/fondation-remote/src/lib.rs` | Per thread and per item; no summary |

The missing piece was one short list over every chat that says who needs the user.

## 2. What this branch adds

`crates/fondation-runtime/src/thread/overview.rs`: `build(state, limit)`, a pure function over
the in-memory orchestrator state (no database read, no 1,000 row limit before sorting).

- **Threads**: every thread neither settled nor archived, as in the shell. Sub-agents and side
  chats are in the list with their `parent_thread_id`.
- **Fields**: id, title, project, provider, model, mode, `status` (the sub-agent card values,
  plus `idle`), `waiting_for` (`approval`, `question`, `none`), `pending_request_kind`,
  `waiting_since_ms`, `started_at_ms`, `ended_at_ms`, `duration_ms`, `status_line`,
  `needs_attention`, `attention`, `queued_turns`, `snoozed_until_ms`, `updated_at_ms`.
- **Order**: open requests (longest wait first), failures, usage limits, working chats, the
  rest. `counts` always covers every thread, also when `limit` cuts the list.
- **Left out**: messages, request texts and commands, failure messages (only the code), folder
  paths, provider session ids.

It is served in two places, both read only:

- `GET /api/threads/overview?limit=` (default 200, at most 1,000). Same access rule as
  `GET /api/shell`: any admitted client token, a read-only one included. A remote peer without
  a token gets 401. A plain GET from the same machine needs no token, as for the shell.
- `chats_overview { limit? }` on `fondation-agents` (default 50), for chats in coordinator mode
  only. This is the first tool of that server that sees other chats. The coordinator's
  instruction note is unchanged, so nothing tells it to call the tool by itself.

Known limits:

- The end time is known only for sub-agents, from their card. Other threads give `duration_ms`
  when completed; `updated_at_ms` also moves on a rename, so it is not used as an end time.
- `status_line` holds only the launch phase or the failure code. The current step of a chat's
  task list is not in the in-memory state.
- A proposed plan that waits for a decision is not a request today, so it is not counted.
- A snoozed chat that waits still has `needs_attention`; `snoozed_until_ms` lets the caller hide it.

## 3. Proposed next steps

Each one waits for the answers of section 4.

1. Live updates: clients can read the overview again after a `thread_upserted` event on the
   existing WebSocket. If that costs too much, add one overview frame computed from the same event.
2. Keep the end time of the last run, and the current task list step, in the thread state.
3. The control chat itself: its mode or identity, its instruction note, its place in the apps.
4. What wakes it up: the cases of `classify_for` are the natural source.
5. Actions on other chats (send, stop, answer), with the rule already set for sub-agents: only
   on an explicit instruction of the user, quoted in the call.

## 4. Open questions for the owner

Nothing below is decided.

1. **Name.** What is this chat called in the apps? (a) Control, (b) Home, (c) Coordinator, the
   name of the current mode, (d) another name.
2. **How many.** (a) One for the whole computer, (b) one per project, (c) one for the computer
   plus one per project.
3. **Relation with coordinator chats.** (a) A new kind of chat, and coordinator chats stay, (b)
   any coordinator chat can see all chats, (c) it replaces coordinator chats.
4. **Autonomy.** What may it do in other chats? (a) Only read and report, (b) act on an explicit
   instruction each time, (c) send messages and start chats alone, but never approve or stop,
   (d) everything, approvals included.
5. **Speaking on its own.** When may it write without being asked? Pick any: (a) a chat waits for
   an approval or an answer, (b) a chat failed or hit a limit, (c) a chat finished, (d) a summary
   at a fixed time (which one?), (e) never.
6. **Its questions.** When a chat asks something: (a) show that chat's question as it is, answered
   in place, (b) the control chat asks it again in its own words, (c) both.
7. **Media.** What may its messages contain? Pick any: (a) text, (b) live cards of chats, (c)
   images and screenshots, (d) voice, (e) video.
8. **Model.** What runs it? (a) The default provider and model of new chats, (b) one fixed choice
   in Settings, (c) a small fast model for summaries and a larger one for answers.
9. **Depth.** May it read the messages of other chats, or only titles and states as in this
   branch? (a) Titles and states, (b) also the last answer of each chat, (c) the whole chat.
10. **Scope of the list.** Which chats does it follow? (a) Every active chat, (b) all but
    sub-agents of other chats, (c) all but snoozed ones, (d) only the chats the user adds.
