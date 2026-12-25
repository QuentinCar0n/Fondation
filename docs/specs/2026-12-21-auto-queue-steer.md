# Automatic Queue or Steer (#11) (2026-12-21)

Owner request: "When a turn is running and the user sends a new message, Fondation asks the
user to choose Queue or Steer. The user has to stop and decide each time. This breaks the flow
when the goal is to drop ideas into the chat quickly." Expected: Steer when the message is
about the running task, Queue when it is a separate topic, a small "Steered" / "Queued" label
with a one-tap switch, and a setting to bring back the manual choice. Design only.

## 1. Current behavior

### Apps

- **Mac**: no prompt. A setting decides, `Pref.followUpBehavior` `steer | queue`, default
  `steer` (`apple/Apps/FondationMac/Sources/SettingsPrefs.swift:54`,
  `SettingsPagesGeneral.swift:614-621`). ⌘+Enter (or ⌘+Shift+Enter) sends the opposite
  (`FondationMacApp.swift:4251-4256`, `ComposerTriggers.swift:888-900`). `submitFollowUp`
  steers text-only messages and queues the rest (`ComposerTriggers.swift:1049-1072`).
- **iOS**: setting `fondation.mobile.followUp`, default `queue`
  (`apple/Apps/FondationMobile/Sources/MobileShell.swift:116`, `MobileSettingsPages.swift:144-147`).
  While working, the send button is a `Menu` "Choose how to send this message": tap uses the
  setting, long-press picks the other (`MobileThreadComposerControls.swift:152-215`).
  `submit` routes at `MobileShell.swift:1499-1514`. Files during a turn go out as `send_turn`,
  which the daemon answers `ThreadBusy` (409) (`crates/fondation-orchestrator/src/lib.rs:772-782`).
- **Shared**: `FondationAPI.sendTurn` auto-steers whenever the thread is working
  (`apple/Packages/FondationKit/Sources/FondationKit/FondationAPI.swift:1146-1196`).
- So the "prompt" is the iOS menu plus two different defaults (steer on Mac, queue on iOS).
  The real cost is that the user must think about the mode before sending.

### Daemon

- Commands `QueueTurn` and `SteerRun` (`crates/fondation-protocol/src/lib.rs:1570`, :1578).
  `SteerRun` is accepted only in `Running` and `AwaitingInput`; `Starting`, `Compacting`,
  `AwaitingCheckpoint` return `CannotSteer("not_running")` (`crates/fondation-orchestrator/src/lib.rs:1035-1149`),
  while the apps' `isWorking` includes those states (`apple/Packages/FondationKit/Sources/FondationKit/Models.swift:106-108`).
  The text then returns to the composer.
- Queue: SQLite `turn_queue` (`crates/fondation-store/src/lib.rs:126`), drained after the turn's
  checkpoint (`crates/fondation-orchestrator/src/lib.rs:2052-2077`,
  `crates/fondation-remote/src/turn_effects.rs:92-136`). Edit, delete, move and "Send now"
  routes exist (`crates/fondation-remote/src/turn_queue.rs:27-43`); "Send now" promotes to a
  steer when `can_steer_mid_turn` (`turn_queue.rs:114-139`, :172).
- Real mid-turn steer: Claude Code (stdin user line, `crates/fondation-providers/src/claude.rs:1115-1149`)
  and Codex (`turn/steer`, `codex.rs:561-613`). ACP providers (OpenCode, Gemini, Kiro, Pi) do
  not steer: the steer fails and is re-queued at the front (`acp.rs:415-422`,
  `crates/fondation-orchestrator/src/lib.rs:1299-1360`).
- Mode on messages: `UserMessage.is_steer` (`crates/fondation-protocol/src/lib.rs:1129-1137`),
  shown by `SteerMarker` "Steer · waiting to be read" (`SharedViews.swift:1337-1356`). A queued
  message has no flag once drained. A delivered steer cannot be edited, cancelled or converted.
- Small model: `thread_titles.rs` runs `claude -p --model haiku` or `codex exec` through the
  signed-in CLI, 60 s timeout, Claude and Codex only (`crates/fondation-remote/src/thread_titles.rs:49`,
  :253-369, :402).

## 2. Proposed design

### 2.1 One daemon command, decided in the daemon

New command `FollowUp { thread_id, client_msg_id, text, attachments, mode }` with
`mode: auto | queue | steer`. The apps and the MCP `fondation_thread_send` send it whenever
the thread is busy. The daemon decides, then runs the existing `SteerRun` or `QueueTurn`, so
storage, delivery and retry stay as they are. One place decides for Mac, iOS, side chats and
agents.

### 2.2 Decision order for `auto`

1. **Hard rules (no model, instant).**
   - Provider cannot steer (`can_steer_mid_turn` false), attachments present, provider switch
     picked, or state not steerable: **Queue**. (Exception: `Starting` and `Compacting` hold a
     steer in `queued_steers` until `Running`, instead of refusing it.)
   - Pending approval or question: keep today's rule (message answers the card as feedback).
   - A stop word at the start ("stop", "wait", "arrête", "attends"): **Steer**.
   - Another subject or "not now" ("then", "unrelated", "ensuite", "rien à voir"): **Queue**, even
     with a correction cue.
   - Strong correction cues at the start: "no", "not that", "instead", "you forgot", "non",
     "pas ça", "plutôt": **Steer**.
   - "and", "also", "actually", "but", "et", "aussi", "en fait", "mais" only with a word that points
     at the running task ("here", "ça"): **Steer**. The lists: `fondation-remote/src/follow_up_cues.rs`.
2. **Small-model classifier**, only when rules do not decide. Input: the running turn's user
   prompt (first 1500 characters), the last agent message (last 800), the current step title,
   and the new message. Output JSON `{ "mode": "steer" | "queue", "confidence": 0..1 }`.
   Same runner and account as titles (`thread_titles.rs`), new fixed system prompt.
   Deadline **2.5 s**.
3. **Fallback** (timeout, error, confidence < 0.6, no Claude or Codex instance): **Queue**.
   Queue never derails the running task, and the one-tap switch fixes it.

### 2.3 While the decision runs

The message appears at once in the timeline as a pending row "Sending…". Nothing reaches the
provider before the decision, so the switch is free during that window.

### 2.4 Label and one-tap switch

- Each follow-up row shows "Steered" or "Queued" with the reason in its help text ("about the
  running task", "new topic", "this agent can't be steered", "you chose").
- **Queued to Steer**: one tap, uses the existing "Send now" (`turn_queue.rs:282`). Offered
  only when the provider can steer.
- **Steered to Queue**: possible only while the steer is undelivered (`delivered_at_ms` none).
  Claude and Codex deliver in well under a second, so in practice the switch after delivery
  becomes **"Also run after this turn"**: a queued copy of the message. The agent has already
  read it; the label says so. See open question 2.
- A queued message keeps its label after it is drained (new field, section 3).

### 2.5 Settings

One daemon setting `follow_up.mode` (kv store), shared by Mac and iOS:
`auto` (default) | `ask` | `queue` | `steer`. `ask` brings back a choice on every send: on iOS
the existing menu opens on tap; on Mac a small popover Queue / Steer above the send button.
The Mac ⌘+Enter "opposite action" stays and means "the other one than auto decided".
The two app-local settings are migrated into it once (section 4).

### 2.6 Link with #12

The classifier output is an enum so #12 can add `new_subagent { title }` and
`to_subagent { thread_id }` without a new command.

## 3. Data model and API changes

- Protocol: `Command::FollowUp { thread_id, client_msg_id, text, attachments, mode: FollowUpMode }`;
  `enum FollowUpMode { Auto, Queue, Steer }`.
- `struct FollowUpRouting { mode: Routed (Queue | Steer), decided_by: Rule | Model | Fallback | User, reason: String, latency_ms: u32 }`.
- `QueuedTurn.routing: Option<FollowUpRouting>` and `UserMessage.routing: Option<FollowUpRouting>`
  (serde default, so old rows decode). `is_steer` stays as is.
- Event `FollowUpRouted { thread_id, client_msg_id, routing }` for the label.
- HTTP: `POST /api/dispatch` type `follow_up`; `POST /api/threads/{id}/followups/{client_msg_id}/switch`
  (queue to steer through send-now, steer to queue while undelivered, else queued copy).
- MCP `fondation_thread_send`: uses `FollowUp { mode: auto }` when the thread is busy (fixes
  the mismatch with its description, `crates/fondation-mcp/src/lib.rs:111`).
- Logs: `follow_up_routed` with `mode`, `decided_by`, `latency_ms`; never the text.

## 4. Migration

- Daemon setting absent: `auto`. One-time import: if an app's old setting was set explicitly
  by the user (not the default), the app writes it to `follow_up.mode` on first launch of the
  new version, Mac first wins. Old keys are then ignored.
- Old daemons: apps check a capability flag `follow_up_command` and keep today's paths.

## 5. Alternatives

| Option | For | Against |
| --- | --- | --- |
| A. Rules + small model in the daemon (proposed) | One decision for every client and agents; uses existing runner | 1 to 2.5 s model latency on ambiguous messages; costs a small call |
| B. Rules only | Instant, free, predictable | Misses "can you also check the tests" style messages without cue words |
| C. On-device model in the apps (Apple Foundation Models) | Private, fast | iOS 18 target has no Foundation Models; MCP and side chats not covered; two decisions |
| D. Always Steer (Claude and Codex steer well) | Simplest | Unrelated ideas pollute the running task, the exact case the owner wants queued |
| E. Always Queue + one-tap Steer | Never derails | Corrections ("no, not that") arrive too late |

Recommendation: **A**, with B as the first stage (rules alone ship first, model added behind
it). Measure the model's agreement with user switches before turning it on by default.

## 6. Risks

- Wrong steer derails a long task. Mitigation: confidence threshold, Queue fallback, label.
- CLI cold start of `claude -p` can exceed 2.5 s, giving Queue too often. Mitigation: measure;
  if needed keep one warm classifier process per account.
- Classifier sees task text: it goes to the same provider account as the thread, like titles.
- Steer after delivery cannot be undone; the UI must not promise it.

## 7. Test plan

- Orchestrator unit tests: each hard rule; `Starting` and `Compacting` hold the steer until
  `Running`; ACP thread always queues; fallback on timeout (fake runner); switch before and
  after delivery.
- Classifier golden set: 60 labeled pairs (running task, new message) in French and English,
  run against the real small model in an ignored test; target 90% agreement.
- Swift: label rendering and switch actions (FondationKit tests); `ask` mode shows the menu.
- E2E user scenario on the Mac bench and `iPhone` simulator with the Replay provider: send a
  correction during a turn (expect Steered), send an unrelated idea (expect Queued), switch it.

## 8. Open questions for the owner

1. Fallback when unsure: **Queue** (proposed) or Steer?
2. After a steer is delivered, is "Also run after this turn" (a queued copy) the right switch,
   or should the switch be hidden once the agent has read it?
3. Use the small model at all, or ship rules only first and decide after a week of use?
4. One shared setting for Mac and iPhone (proposed), or keep a setting per device?
5. In `ask` mode on Mac, a popover on every send, or keep the current "setting + ⌘+Enter
   opposite" as the manual mode?
6. Should agents (MCP `fondation_thread_send` into a busy thread) also get automatic routing,
   or always queue?

## 9. Owner decisions (2026-12-21)

1. When unsure, Queue.
2. After a steer is read, offer "Also run after this turn".
3. Fixed rules only first; the small model comes in a later step.
4. One setting shared by the Mac and the iPhone.
5. Mac `ask` mode keeps "setting + ⌘+Enter for the other one", no popover.
6. Messages sent by agents (MCP) always queue.
