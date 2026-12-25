# Approve the use of a saved secret instead of typing it (#2) (2026-12-23)

Owner request: when a secret exists in a password manager, an agent, a bot, an automation or
the driven browser never shows a "type your password" field. Fondation asks to use the saved
item, the user approves (once, for the session, always; for a command, once only), and the value
goes to the page or to the process. It never goes through the model or the logs.

The daemon side is written. This page is the contract for the apps: sections 2 to 6 are what
the daemon sends and accepts, section 7 names the Swift files to change.

## 1. The rule

Every agent has the tool `request_secret`: chats, bots, automations and scheduled tasks get it from
the session server `fondation-secrets` (section 6c), native bots from their own engine, agents that
the user connected to `/mcp` from there.

One function decides: `SecretBroker::resolve` (`crates/fondation-runtime/src/secrets/`, held as
`rt.secrets`). Its callers:

| Caller | Who asks |
| --- | --- |
| `request_secret` | agents, bots, automations, scheduled tasks |
| `preview_login` | the browser that Fondation drives |
| `HostHandle::request_secret`, JSON-RPC `secret.request` | extensions |

1. Every source that is on lists its items: Fondation vault, OnePass, 1Password (every account of
   its app).
2. An item matches a page only when a site of the item has the same registrable domain as the
   page (public suffix list), or the same host for an IP address or `localhost`. A page with a
   secret in its form is HTTPS or loopback.
3. One certain match: approval card. A doubt: a question that asks which item. Fondation never
   guesses. A doubt is one of these:
   - several items;
   - an item without a site, when the request has one;
   - a name that is only close. The words that say what a secret is (`API`, `key`, `token`,
     `password`, `access`...) are left out, and every other word of one name is in the other:
     `Supabase access token` and `SUPABASE_PROD_KEY`. On a page, the name of the site counts too
     (`supabase` for `app.supabase.com`). An item saved for another site is never a doubt;
   - a login, when a token is asked: the token can be in a field of that login;
   - any match, when no item has the title or id that the requester named.
4. No match in any source: the entry card `secret_request`, as before.
5. A source that is on but locked: the unlock card (section 3b), then the search again. A source
   that is broken, that gives no list, or that stays locked: a clear state. Never an entry card,
   because the secret may be saved there. After `Not now`, the next locked source asks. `None of these` with a locked source
   gives the unlock card first, and the entry card after `Not now`.
6. A refusal holds for the turn. The same item is not proposed again under another card, for a page
   or for a file.
7. A source that is turned off while its card waits gives nothing, whatever the answer.

Approvals:

| Answer | Bound to | Kept |
| --- | --- | --- |
| Once | this request | not kept |
| Session | chat, requester, item, page, kinds of fields | in memory, until the daemon restarts |
| Always | requester, item, page, kinds of fields | KV `secret_approvals.always`, until revoked |

A stored approval that this version cannot read allows nothing: the card asks again. It stays in the
store until the user takes the approvals of that source or item back. The list of saved secrets
follows the same rule: a name that cannot be read is never erased by a save (`KvList`).

Session and always exist only for `page:<registrable domain>`, because the daemon enforces the
page. A command (`process`) and a page that nobody named are allowed one use at a time. The daemon
refuses more: it offers `["once", "deny"]`, it stores and shows any wider answer as `approve_once`,
and at its start it drops the "always" approvals that an earlier version kept for commands. The
reason is in section 10.

The requester is `bot:<id>`, `automation:<id>`, `schedule:<id>`, `extension:<id>`, `project:<id>`,
or `thread:<id>` for a chat without a project. Turning a source off removes its approvals.

- A task that an agent delegated, and a chat that an agent started, ask for whoever that agent works
  for. A fork or a side chat that the user opened is a chat of its own.
- A scheduled task or a webhook that writes in a chat of the user asks in its own name for that turn.
- An automation names its chat before the first turn starts there. When it cannot save that name, no
  turn starts and the item ends with the reason.
- `unknown:<chat>`: the chat works for one of them, but it cannot be named now (its record or the
  chat that started it is gone). The card offers `["once", "deny"]`, nothing is remembered, and an
  approval of the project does not cover it.

## 2. Approval card in a chat

It is the existing `approval_request` timeline item. What tells it apart is the prefix of its
`request_id`: `secapr_`.

```json
{
  "type": "approval_request",
  "request_id": "secapr_5f0c...",
  "title": "OnePass: Fondation would like to use \"Supabase (Soma)\" for app.supabase.com",
  "command": "Values: username, password\nVault: Private\nAsked by: an agent in Soma\nReason it gave: Open the dashboard",
  "subagent_name": "an agent in Soma",
  "decision": null
}
```

Card texts, in English, written by the daemon:

- Title: `<Source>: Fondation would like to use "<item>" for <destination>`. The destination is
  the host of the page, `a command the agent runs`, `a page in the browser`, or the name of the
  extension (`the extension <id>`).
- Detail, one line each, in this order. A line without a value is left out.
  - `Values: username, password` (also the label of a token or of another field, with the name of
    the field when it says more: `Customer number (pin)`). Only these names are looked for in the
    item, and an approval covers only the values named here.
  - `Vault: <name>`
  - `Site: <host>` (for a command, the site of the request; for a page that nobody named, the
    sites saved with the item)
  - `Asked by: <requester>`
  - `Reason it gave: <text>` (written by the agent: show it as a quote, never as Fondation's word)

`command` here is text, not a shell command: no monospaced font and no copy button.

Buttons for a `secapr_` card:

| Label | Decision on the wire |
| --- | --- |
| Allow once | `"approve_once"` |
| Allow for this session | `"approve_session"` |
| Always allow | `"approve_always"` |
| Don't allow | `{"deny":{"feedback":null}}` |

- Show only the answers in `choices` of the card (section 4). A command, an extension, and a page
  that the agent did not name give `["once", "deny"]`.
- The card never names a program. The daemon writes a file and does not see which command reads
  it, so a name could only be the agent's own text.
- The menu says what "Always allow" covers next to it ("Every agent in Soma, the whole site"), and
  does not offer it while that is not known. On a panel above the composer, the title and the `Site`
  line are on screen when the card opens.
- `approve_always` exists only for `secapr_` cards. Any other card reads it as once.
- An unanswered card closes itself with `{"deny":{"feedback":"timeout"}}`. A question that nobody
  answered closes with the answer `The question closed before it was answered.`, never as skipped.
- A card that a tool call waits for belongs to the turn, and closes with it. The requester reads
  `timed_out`: the end of a turn is not a refusal.
- The card of a sign-in in the driven browser belongs to no turn (`run_id` is `secret`): no tool
  call waits for it. It stays open for its 10 minutes when the agent ends its turn, the chat keeps
  counting it, and the login is typed when the user approves.
- Stop closes the open cards of the chat, with or without a turn. The daemon closes the cards
  outside a turn at its start, because the request that waited for them is gone.
- Words typed under the card ("type to redirect") decline it, and the agent reads them as a message.
- Only the user answers this card. A parent agent cannot answer it for its sub-agent.
- An app that does not know `approve_always` keeps working: today's decoder reads an unknown
  string as `approve_once`. After an "Always allow" it shows "Approved".

## 3. "Which item" card in a chat

It is the existing `user_input_request` item, with a `secapr_` id, one question, and
`dismissible: true`.

```json
{
  "id": "item",
  "header": "Password manager",
  "question": "Which item should Fondation use for app.supabase.com?\n\nAsked by: an agent in Soma",
  "options": [
    { "label": "Supabase (Soma)", "description": "OnePass, vault Private, supabase.com", "value": "0" },
    { "label": "Supabase (Test)", "description": "Fondation vault", "value": "1" },
    { "label": "None of these", "description": "Type the value instead", "value": "none" }
  ],
  "multi_select": false,
  "allow_custom_answer": false,
  "required": true
}
```

- The answer is `{"item": "<value>"}`. Send `value`, not `label`: two items can share a title.
- `allow_custom_answer` is `false`. The card must not show a free text field, because a password
  typed there would stay in the chat.
- The description says what tells two items apart: the manager, the vault, the account and the
  sites, each one when it is known.
- Picking an item allows one use of it. `none` opens the entry card, after the unlock card when a
  source is locked. Dismiss is a refusal.
- The same name comes before a name that is only close.
- At most 12 items.

## 3b. "Unlock" card in a chat

When a source that is on is locked, and no other source has the item, the chat gets an
`approval_request` with a `secapr_unlock_` id. It allows the use of nothing.

```json
{
  "type": "approval_request",
  "request_id": "secapr_unlock_5f0c...",
  "title": "1Password is locked",
  "command": "Needed for: app.supabase.com\nValues: username, password\nAsked by: an agent in Soma\nReason it gave: Open the dashboard",
  "decision": null
}
```

- Buttons: `Unlock` (`Unlock on Mac` on the iPhone and the iPad) sends `"approve_once"`. `Not now`
  sends `{"deny":{"feedback":null}}`. No other button, and no way to type the value instead.
- `Unlock` starts the manager's own unlock on the Mac: 1Password shows its prompt when it is asked
  for its items, and OnePass opens its window (Fondation waits up to 60 seconds for it). The usual
  approval card follows when the item is there.
- Still locked: a new card, with `Still locked: <message>` as its first line.
- `Not now` holds for the turn, for every item of this source. The requester gets
  `source_unavailable`, as it does when nobody answers.
- A manager that locks itself while an approval card waits asks in the same way after the answer.
  That approval still counts: there is no second approval card.
- An answered card reads `Unlock requested`, never `Allowed`.
- An extension has no chat: it gets `source_unavailable` at once.

## 4. Pending cards and "always" approvals

`GET /api/device-connectors/secret-approvals`

```json
{
  "pending": [{
    "request_id": "secapr_5f0c...",
    "kind": "approve",
    "session": "<thread id, or extension:<id>>",
    "requester": { "key": "project:p1", "title": "an agent in Soma" },
    "title": "...", "detail": "...",
    "source": "onepass", "source_title": "OnePass",
    "item": "Supabase (Soma)", "vault": "Private",
    "site": "app.supabase.com",
    "destination": "page",
    "fields": ["username", "password"],
    "choices": ["once", "session", "always", "deny"],
    "items": [],
    "created_ms": 1766500000000
  }],
  "always": [{
    "id": "sag_...",
    "requester": "project:p1", "requester_title": "an agent in Soma",
    "source": "onepass", "source_title": "OnePass",
    "item_id": "...", "item": "Supabase (Soma)",
    "destination": "page:supabase.com", "destination_title": "app.supabase.com",
    "fields": ["password", "username"],
    "created_ms": 1766500000000
  }]
}
```

- `kind` is `approve`, `unlock` or `choose`. On `unlock`, `choices` is `["unlock", "deny"]` and
  `item` is `null`. On `choose`, `items` holds
  `{title, source, source_title, vault, account, site}` and `choices` is empty.
- `vault`, `site`, `source`, `source_title`, `item` and `account` can be `null`.
- `destination` of a pending card is `page` or `process`.
- `DELETE /api/device-connectors/secret-approvals/{id}`: 204, or 404 when the id is unknown.
- `DELETE /api/device-connectors/secret-approvals`: `{"revoked": 3}`.

Texts for the settings list "Always allowed", on the Passwords page. Row: `<item>`, then what is
allowed, in the words of the menu: `Every agent in Soma, all of supabase.com` (the site of
`destination`), or `<requester_title>, <destination_title>` for anything but a page. Button: `Remove`. Button for all: `Remove all`. Hide
the list when it is empty.

## 5. Vault counts of a source

`GET /api/device-connectors/password-sources` keeps its fields. Each source gains:

| Field | Type | Meaning |
| --- | --- | --- |
| `vaults_visible` | number or null | vaults that Fondation can see |
| `vaults_total` | number or null | vaults the user has; null when the manager does not say |
| `vaults_missing` | number or null | total minus visible; null when the total is null |
| `vaults_label` | string or null | the text to show |

Texts of `vaults_label`: `1 of 5 vaults exposed`, `All vaults exposed (1)`,
`2 vaults exposed, total unknown`. The test route of a source also returns `vaults_total`.

Show `vaults_label` as it is. Never compute a total in the app. When `vaults_missing` is above
zero, the row links to the manager's own sharing page. The counts of the last test stay while
1Password is locked. A list that cannot be read has the status `error` and no counts, never zero.

| Source | Visible | Total |
| --- | --- | --- |
| Fondation vault | known | known |
| OnePass | known | unknown, unless `list_vaults` returns `total_vaults` |
| 1Password | known | unknown |

## 6. What a requester gets

An agent reads these states. The apps do not have to show them, but a transcript can.

`request_secret` accepts `item` (title or id) next to its earlier arguments. `timeoutMs` is for
the whole request: the search, every card and the entry card. A card closes when the call that
waits for it is gone. `delivery: "env"` gives a file. When several values are asked together and one
is refused, the values approved before it are still delivered: `missing` names the others,
`missing_status` and `missing_note` say why. `status`:

| Status | Other fields | Meaning |
| --- | --- | --- |
| `approved` | `source`, `item`, `secretRef(s)` or `file(s)`, `missing`, `missing_status`, `missing_note` | from a manager |
| `saved` | as before | the user typed it |
| `declined` | `note` | refused: not asked again in this turn |
| `timed_out`, `cancelled` | `note` | no answer |
| `source_unavailable` | `source`, `state`, `message` | locked and not unlocked from the card, or another problem |
| `use_manager` | `source`, `server`, `item` | the manager delivers the value itself (OnePass) |
| `site_mismatch` | `item` | the named item is for another site |
| `insecure_page` | `note` | the page is not HTTPS |
| `choose_item` | `items` | extensions only: ask again with `item` |
| `not_found` | `note` | extensions only: they never open the entry card |

`state` of `source_unavailable` uses the source states the apps know: `locked`, `approve`,
`integration_off`, `setup`, `error`, and so on. A manager that is not installed counts as
absent, not as unavailable: the search goes on without it.

A reference from a manager is used once, on a secure page of its site: the page of the request, or
the sites saved with the item when the request names no page. This holds for the references of `secret_get` and `onepassword_get` too: the site is the one saved with the item, and
any secure page when the item has none. Their card names the item, its vault and the place where
the value goes.

A file (`delivery: "file"`, `secret_get`, `onepassword_get`, extensions) is in
`<temp dir>/fondation-secrets/d_<daemon>/<delivery>/`. The folders are `0700` and the file is
`0600`; when the system refuses these permissions, or a link is in the way, nothing is written.
The file goes away at the first of these:

- its time is over: 10 minutes for a value from a manager or the vault, 24 hours for a typed one;
- the daemon stops;
- the daemon starts again after a crash. It empties its own folder (one per data directory, so it
  never touches the files of another running daemon). Elsewhere under `fondation-secrets` it
  removes only what is past its time.

The conversation backup hides every value that was written to such a file or typed in a page since
the daemon started (`secrets/given.rs`, in memory only), when it has 6 characters or more.

In the driven browser, `preview_status` and the other tab tools return
`login: {state, note}`. `state` is `asking`, `filled`, `declined`, `timed_out`, `form_changed`,
`use_manager`, `source_unavailable` or `by_hand`, and `note` says what to do. The card "This website
needs you" (`browser_intervention`) names `password` only when a person has to sign in:

| State | Card | When the form is back |
| --- | --- | --- |
| `asking` | no | the request still waits |
| `filled` | no | right after it was sent: the site did not accept the login, `by_hand` |
| `declined`, `timed_out`, `form_changed`, `source_unavailable` | no | a new look in the managers |
| `use_manager` | `password` and `onepass`: the login is in OnePass, which cannot fill the page | as `by_hand` |
| `by_hand` | `password` | the card stays |

A page without a password field for 10 seconds, or an address that the agent opens again, ends the
sign-in: the next form gives a new look, with a new approval unless "Always" covers it. A login that
the site just refused is not typed a second time.

A page behind HTTP authentication asks in a dialog. The managers are asked for the site of the page
in the same way, and the approved login answers the dialog. A dialog for a proxy, or for another part
of the page, is for the user.

`preview_act` checks the target of a `type` action before it reads a `secretRef`: a wrong or old
locator does not use it up.

An extension card uses the notice of the extension approvals, with `Allow once` and `Not now`.
`POST /api/extensions/{id}/approvals/{request_id}` accepts `{"approved": true}` as before. The
wider `{"decision": "approve_session"}` counts as once. The process of the extension is not idle
while its request waits. When the process ends, the notice goes away.

## 6b. Notifications

Each request sends one push: also the second one of a turn, and one outside any turn. Its
`occurrence` is `approval:<request_id>`, or `question:<request_id>` for a question that is not the
one the turn waits for.

The push of a secret card has its own category, also when the chat is a bot's:

| Card | Category | Buttons |
| --- | --- | --- |
| Approval | `fondation.approval.secret` | Allow once, Not now |
| Unlock | `fondation.approval.unlock` | Not now |

It never uses `fondation.approval`, which holds "Allow for this session". When the account service
refuses the category (HTTP 400), the daemon sends the notice as `info`, without a button.

## 6c. How an agent gets the tool

`fondation-secrets` (`crates/fondation-remote/src/secret_mcp.rs`, `/mcp/secrets/{thread_id}`) offers
`request_secret` and nothing else. Every turn that has an MCP session gets it, with a short note: call
the tool, never ask for a secret in a message. Name, text and schema are in
`crates/fondation-mcp/src/secret_tool.rs`, shared with `/mcp` and with the native bots engine.

- The chat of a request is the one in the path, checked against the bearer token of the thread.
  `thread_id` and `value` in the arguments are not used.
- A native bot has no browser tools, so its value is always a file (`delivery: file`), to read inside
  the command that needs it. A stop of the turn closes the card. A turn that a webhook started has no
  Fondation tool, this one included.
- The tool waits up to 10 minutes. Codex gets `tool_timeout_sec` 900 for this server and 300 for
  `fondation-device`. A client that accepts `text/event-stream` gets its stream at once and
  `notifications/progress` every 15 seconds (`mcp_wait.rs`): Claude Code ends a call whose answer
  does not start within 60 seconds, or that reports nothing for 5 minutes.
- An ACP agent that does not announce `mcpCapabilities.http` gets no HTTP server, so it has no
  `request_secret`.

## 6d. What the Mac, iPhone and iPad apps show

- A typed value stays on its card until the daemon says that it is saved. When the daemon does not
  answer or refuses, the card says `Couldn't save. Try again.` and keeps the value. The field is
  emptied when the value is saved, declined, or when the request ends. The value is kept in memory
  only.
- When the daemon starts again, the request that waited is gone: the card says `Request ended`.
- A request made outside a turn alerts like one of a turn, and its notice stays until nothing waits.
  The message field does not offer to redirect, and there is no Stop: no turn runs.
- On the iPhone and iPad, a chat that waits on a question or on the approval of a saved password opens
  at the start of the card: the item and the site are read before the buttons.
- An answered "which item" question shows the name of the item, never its number. On the iPhone, above
  the default text size, its label stands above it and is never cut.
- The notification of a "which item" question opens the chat and has no Reply.
- After "Unlock on Mac" the result is `Unlock requested`, because nothing is allowed yet.
- The outline of a card is one pixel at least on every screen.

## 7. Swift files to change

Paths are under `apple/`. File names were read on 2026-12-23.

| File | Change |
| --- | --- |
| `TimelineInteractiveRows.swift` | `ApprovalDecisionValue`: add `approveAlways` (`approve_always`), decode and encode |
| `ApprovalCard.swift` | `secapr_` cards: four answers, detail as text, limited by `choices` |
| `ApprovalVerbs.swift` (`FondationWidgetCore`) | labels and past forms of the four answers |
| `BotApprovalText.swift`, `BotPage.swift`, `MobileBotApprovalItem.swift` | same card on the bot pages |
| `FondationAPI.swift` | the three `secret-approvals` routes; `decision` on extension approvals |
| `MobileApprovalOutbox.swift` | keep `approve_always` when the answer waits for the network |
| `MobileSettingsNotifications.swift` | the notification offers once and deny only: always is a choice for the full card |
| `DeviceConnectors.swift` | `PasswordSourceInfo`: the four vault fields |
| `MacConnectors.swift`, `MobileConnectors.swift` | `vaults_label` on the row of a source |
| `SettingsW3Secrets.swift` | the "Always allowed" list |

The question card needs no change if it already respects `allow_custom_answer: false` and sends
`value`. Check both on the Mac and on the iPhone.

## 8. What OnePass does not offer

OnePass is reached through its MCP server. Nothing below is worked around.

- **Item fields.** The answer of `list_items` is not documented. Fondation reads a site and a
  kind when they are there. Without a site, an item is never a certain match, so the user is
  asked which item.
- **Total of vaults.** `list_vaults` gives the exposed vaults only. The issue's "1 of 5" needs a
  `total_vaults` number from OnePass.
- **Delivery.** No tool types into the browser that Fondation drives, and no tool hands a value
  to Fondation without showing it to the caller. So the agent uses the OnePass MCP tools
  (`use_manager`) and OnePass shows its own approval. Fondation never calls `reveal_secret`. On a
  page there is no such way: the card says that the login is in OnePass, and the user signs in.
  This means no Fondation card, no "always" and no automatic sign-in for an OnePass item today.
- **Extensions.** An extension has no OnePass tools, so `use_manager` is a dead end for it.
- **Scope.** The exposed vaults are chosen at pairing. Fondation cannot ask for one more vault.

A tool such as `fill_secret(item, field, destination)` that writes to a file or a socket named by
Fondation, after the approval of OnePass, would close the second and third gaps.

## 9. Limits

- 1Password: `op` does not say how many vaults it hides.
- Passwords of the Apple Passwords app are not readable by another app. "Keychain" here is the
  Fondation vault, which lives in the login Keychain.
- The device tools `secret_get` and `onepassword_get` keep their own card (once, deny). A refusal
  given here does not cover them.
- A sign-in in two pages (email first, password next) fills only the page with the password.
- A sign-in form is found in the page, in a frame of the same origin and in an open web component.
  When several forms have one password field, it is the only one with a user name. Everything else is
  `by_hand`: a frame of another site, a closed web component, two forms that look the same, a form
  that sets a new password, a page that is not HTTPS.
- A login that is refused on the same page is seen when the page sent a form. A page that sends
  nothing a browser calls a form keeps `filled`.
- A sign-in that opens a new window is not followed there.
- All chats, bots and automations use one browser profile until the daemon stops: a site where one
  of them signed in is signed in for the others.
- Fondation hides a typed secret in the results of the browser tools, also as an address, a JSON
  text, HTML or base64 writes it (`preview_login/typed.rs`). When the address of a page holds it,
  the card, the tab list and the stored events keep the address without its query, or only the
  site. An agent that drives the page can still encode it in a script, or see it in a screenshot
  of a text field. An agent that gets a file can read this file.

## 10. Decisions

Settled on 2026-12-23:

1. No "Type it instead" on a locked source. The unlock card is the way out.
2. A command is approved one use at a time. With `delivery: "file"` the daemon writes a file and
   returns its path; the agent then runs a command in its own shell. The daemon never sees this
   command, so it cannot bind an approval to it, and it cannot check a name that the agent gives.
   A session approval would cover every later command of the chat, whatever it does.

Defaults that the owner can still change: the words "Not now", and the project as the scope of
"Always" from a chat (every agent of the project, not the chat only).

Open, for the owner:

- **A tool that runs the command (option C).** The daemon would run the command itself, with the
  value in its environment. Then the program on the card would be the real one, "for this session"
  could mean this exact command, and no file would be needed. The cost: the command would run
  outside the sandbox and the permission mode of the agent's provider, so Fondation would need its
  own rules for it. Not built.
