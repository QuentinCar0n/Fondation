# Apple Mail for agents (2026-12-20)

Owner request: "add email support, Apple Mail". This page is the audit of what existed and
the plan for the gaps. It stays short on purpose.

## 1. Audit: what existed before this change

### Reading (helper)

- `apple/Tools/FondationComputerHelper/Sources/FondationComputerLocalData/MailIndexReader.swift`
  reads Apple Mail's index (`~/Library/Mail/V*/MailData/Envelope Index`) read-only with
  SQLite, and the `.emlx` files next to it (`EmlxMessage.swift`: MIME, encodings, HTML to
  text, attachment names). Needs Full Disk Access on Fondation Computer Helper.
- `LocalDataRequests.swift` serves `local_mail_list`, `local_mail_read`, `local_status`
  (plus calendar and reminders). Only the daemon process may send them (peer check, same
  three checks as `imessage_*`). Errors are fixed words (`full_disk_access`, `no_mail`,
  `not_found`). Nothing read is logged.
- Search: scope (inbox, sent, all), unread only, since a time, and one free `query` matched
  against subject, sender and Mail's preview. No account filter, no sender or subject
  filter of its own, no "before" date, no mailbox filter, no account list.
- Tests: `LocalDataTests.swift` builds a synthetic index and synthetic `.emlx` files.

### Daemon

- `crates/fondation-bots/src/local_data.rs` turns the requests into four bot tools
  (`mail_list`, `mail_read`, `calendar_events`, `reminders_list`), offered by the native
  engine and by the `fondation-computer` MCP server of **bot home threads only**, and only
  when the bot's "Mail & Calendar" proactive source is on.
- Normal chat agents (Claude, Codex, ACP sessions in ordinary threads) had **no** Mail tool.
  The `fondation-device` server has an `email` connector kind, but no tool behind it.

### Apps

- Mac and iOS Settings > Connectors show an "Email" row marked "Coming soon" ("No system API
  reads Apple Mail").
- No guided Full Disk Access setup (the remote desktop guided setup, commit 0c1ab36f, covers
  Screen Recording and Accessibility only).

### Sending

- None. Nothing composes or sends mail.

### Who can use Mail today

| Who | Read | Send |
| --- | --- | --- |
| Bots (home thread, Mail & Calendar on) | yes | no |
| Agents in normal chats | no | no |
| iPhone / iPad | no (only through a bot) | no |

## 2. Gaps and plan

1. **Chat agents.** A new daemon MCP server `fondation-mail` (`/mcp/mail/{thread_id}`, per
   thread bearer token like `fondation-widgets`), given to every agent session while the
   Apple Mail connector is on. Tools:
   - `mail_accounts`: accounts (id, name, address) and their mailboxes with unread counts;
   - `mail_search`: account, mailbox or scope, sender, subject, free text (subject, sender,
     Mail's preview), after / before dates, unread only, limit (max 100);
   - `mail_read`: one message by id, with recipients, body (capped, max 20000 characters)
     and attachment names;
   - `mail_send`: new message, `reply` or `reply_all` to a message id; `mode` `send`
     (default) or `draft`.
   Backed by the helper (new requests `local_mail_accounts`, `local_mail_send`, and filters
   on `local_mail_list` / `local_mail_read`).
2. **Sending, never silent.** `mail_send` with `mode: send` opens the standard approval card
   in the chat (Allow / Not now) showing the exact recipients, subject and the start of the
   body. Only Allow sends; Not now, a stop or 10 minutes without an answer sends nothing.
   `mode: draft` opens a visible compose window in Mail.app and sends nothing. The daemon
   builds the reply itself (recipients from the original, reply-all without the account's
   own address, "Re:" subject, quoted text), so the card shows what is sent. Mail.app is
   driven by `osascript` with a constant script and the values as `argv` (same as
   `MessagesSender`).
3. **Settings.** Mac Settings > Connectors > Email becomes "Apple Mail": on/off, Full Disk
   Access status with a guided setup in the style of the remote desktop one (System Settings
   on the exact pane, the helper's icon to drag, Show in Finder, the row ticks by itself;
   nothing is clicked for the person), and which accounts agents may use (all by default, or
   a chosen list). iOS Settings > Connectors shows the same state read-only ("Set up on the
   Mac"); chats started on the iPhone use the tools on the Mac through the daemon.
4. **Privacy.** Off by default. The allow list is enforced in the helper (queries limited to
   allowed accounts) and again in the daemon (a message of another account is refused).
   No subject, address or body in any log line: tracing fields are the tool, the outcome and
   counts. Caps: 100 results, 20000 body characters read, 50 recipients, 100000 characters
   sent, 998 characters of subject.

## 3. Out of scope

Attachments to send, moving or deleting mail, marking read, full-text search of bodies that
Mail has not indexed in its preview, accounts not set up in Mail.app.

## 4. Where it lives (implementation)

- Helper: `MailIndexReader.search(_:)` (`MailFilter`), `accounts(allowed:)` (names from
  Internet Accounts, else the Sent mailbox's sender), `read(id:maxChars:allowed:)`;
  `MailSender.swift` (Mail.app through `osascript`, constant script, values as `argv`);
  requests `local_mail_accounts`, `local_mail_send`, and `accounts` on list and read.
- Daemon: `crates/fondation-remote/src/apple_mail/` (`mod.rs` settings, route, send cards,
  session provider; `tools.rs` schemas, allow list, reply builder; `mcp.rs` JSON-RPC).
  Send cards use request ids `mailreq_...`, answered in `OutboxEffect::ResolveProviderRequest`.
  Codex waits 11 minutes on `fondation-mail` (`MAIL_TOOL_TIMEOUT_SECS`).
- Apps: `AppleMailConnector.swift` (FondationKit), the Apple Mail section and its Full Disk
  Access sheet at the end of `MacConnectors.swift`, the read-only page in
  `MobileConnectors.swift`.
- E2E: not added. The bench drives the real apps against the real helper, which reads the
  real `~/Library/Mail`; faking a store needs a test-only mail root in the helper first.
