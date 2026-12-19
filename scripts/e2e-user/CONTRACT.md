# E2E user bench: contract between the apps and the drivers

Spec: `docs/superpowers/specs/2026-12-17-e2e-user-protocol-design.md`.

The orchestrator (`scripts/e2e-user/run.mjs`) only knows the identifiers below. Each app sets
them with `.accessibilityIdentifier(...)`. Same id on Mac and iOS when the element is the same.
Where the table says "value", the element also sets `.accessibilityValue(...)` with that exact
machine-readable string (it is what the oracle compares with the daemon), and only adds an
identifier/value: no visible change, no layout change, no new text.

## 1. Accessibility identifiers

| Id | Element | Value |
|---|---|---|
| `fd.composer.field` | Composer text field / editor | current text |
| `fd.composer.send` | Send button | |
| `fd.composer.stop` | Stop button (while a run is active) | |
| `fd.composer.mode` | Runtime mode picker (Supervised / Auto-accept / Full access) | `supervised` \| `auto` \| `full_access` |
| `fd.composer.model` | Model / provider picker | provider instance id |
| `fd.sidebar.newThread` | New thread / new chat button | |
| `fd.sidebar.search` | Thread search field | |
| `fd.sidebar.project.<projectId>` | Project row / header | |
| `fd.sidebar.thread.<threadId>` | Thread row in the list | run state kind (`idle`, `running`, `awaiting_input`, `completed`, `failed`, `cancelled`...) |
| `fd.thread.view` | Open thread screen (container) | thread id |
| `fd.thread.status` | Run status indicator of the open thread (Working / Done...) | run state kind |
| `fd.thread.title` | Title of the open thread | |
| `fd.message.user` | Every user message bubble (one per message, repeated) | item id |
| `fd.message.assistant` | Every assistant message | item id |
| `fd.approval.card` | Pending approval card | request id |
| `fd.approval.approve` | Approve (once) button | |
| `fd.approval.decline` | Decline button | |
| `fd.approval.decision` | Resolved approval label (after decision) | `approve_once` \| `approve_always` \| `decline` ... |
| `fd.question.card` | Pending question card | request id |
| `fd.plan.card` | Plan card | |
| `fd.error.card` | Error row/card in the timeline | error code |
| `fd.diff.open` | Button that opens the thread diff | |
| `fd.diff.view` | Diff screen / panel | |
| `fd.diff.file` | Each file row in the diff (repeated) | file path |
| `fd.empty.addProject` | Primary action of the empty state (no project) | |
| `fd.connection.banner` | Reconnecting / offline banner | |
| `fd.settings.pairing.uri` | Mac Settings > About > Mobile app: pairing URI text (or its copy button) | the `fondation://pair?...` URI |
| `fd.pair.manualField` | iOS pairing screen: manual URI field | |
| `fd.pair.manualSubmit` | iOS pairing screen: connect button for the manual URI | |
| `fd.pair.error` | iOS pairing screen: error message | |
| `fd.thread.menu` | Thread actions menu button (rename, pin, archive...) | |
| `fd.whatsnew.sheet` | What's New sheet (iOS and Mac), container | edition version (`0.1.0`) |
| `fd.whatsnew.title` / `.highlight` | Its title, its highlight card | |
| `fd.whatsnew.section.<kind>` | Section header; `<kind>` = `new`, `improved`, `fixed` | |
| `fd.whatsnew.item` | Every release-note row (repeated) | |
| `fd.whatsnew.continue` / `.close` | Continue button, round close button | |
| `fd.whatsnew.reopen` | Settings > About: "What's New in <version>" (reopens the sheet) | |

Repeated ids (`fd.message.user`, `fd.diff.file`) are counted by the drivers; that is how B3
checks "one user message" in the UI.

## 2. iOS command server (XCUITest)

Target `FondationMobileUITests`, test `CommandServer/testCommandServer`. The test launches the app,
then serves HTTP on `127.0.0.1:${E2E_COMMAND_PORT:-47931}` (the simulator shares the Mac's
loopback). Runner environment (passed by xcodebuild as `TEST_RUNNER_<NAME>`):

| Variable | Meaning |
|---|---|
| `E2E_COMMAND_PORT` | Port of the command server (default 47931). |
| `E2E_DAEMON_URL` | Passed to the app as `-FONDATION_DAEMON_URL <url>` (Direct mode). |
| `E2E_DAEMON_TOKEN_FILE` | Passed as `-FONDATION_DAEMON_TOKEN_FILE <path>`. |
| `E2E_APP_ARGS` | Extra launch arguments, JSON array of strings. |
| `E2E_SESSION_SECONDS` | Max life of the server (default 3600). |

Endpoints: `GET /health` -> `{"ok":true}`. `POST /cmd` with one JSON command, answer
`{"ok":bool,"ms":int,"value":...,"error":"..."}`. Commands run on the main thread, in order.

| `op` | Fields | Does |
|---|---|---|
| `tap` | `id` or `label`, `index` (default 0), `timeout_ms` | Waits for the element to exist and be hittable, taps it. |
| `type` | `id`, `text`, `clear` (bool) | Taps the field, optionally clears it, types the text. |
| `key` | `key` (`return`, `delete`) | Types that key into the focused element. |
| `swipe` | `id` (optional), `direction` (`up`/`down`/`left`/`right`) | Swipes on the element or the app. |
| `wait` | `id` or `label`, `timeout_ms`, `gone` (bool) | Waits for existence (or disappearance). |
| `query` | `id` or `label` | `{exists, count, hittable, label, value, frame}`; `count` = number of matches. |
| `tree` | | `app.debugDescription` (the accessibility tree as text). |
| `screenshot` | `name` | PNG of the screen, base64 in `value`. |
| `background` | | Presses Home (app to background). |
| `foreground` | | `app.activate()`. |
| `terminate` | | `app.terminate()`. |
| `launch` | `args` (array), `env` (object) | Relaunches the app with these extra arguments. |
| `openURL` | `url` | Opens a URL (pairing link) in the app under test (`XCUIApplication.open`, which relaunches it): other Fondation builds on the device claim `fondation://` too. |
| `quit` | | Ends the test (server stops). |
| `audit` | | `app.performAccessibilityAudit()` (iOS 17+), issues collected without failing the test: `ok` = no issue, `value` = `[{type, element, description}]` (`element` = identifier, else label), `error` = `"<n> issues"`. |
| `rotate` | `orientation` (`portrait`, `landscape`, `landscapeRight`, `upsideDown`) | Device orientation (G5). |
| `allowNotifications` | none | Opens Settings › Notifications in the app, turns on Device Notifications and taps Allow on the system prompt; does nothing when already allowed (C5: `simctl privacy` has no notifications service). |
| `notification` | `text`, `timeout_ms` | Finds a notification whose label contains `text` (banner, else Notification Center) and taps it (C5). |

Element lookup: an `id` ending in `.` is a prefix (`fd.sidebar.thread.` matches every row); a
`label` matches `label == text OR label CONTAINS text` (message text sits in one long label).

## 3. Mac driver (`scripts/local/mac-ax.swift`)

`mac-ax <pid> <command> ...`. A `<text>` that starts with `=` matches the AX identifier exactly
(`=fd.composer.send`); otherwise it matches any element whose line contains the text.

| Command | Does |
|---|---|
| `dump [depth]`, `press <text> [nth]`, `frame <text> [nth]`, `click x y`, `hover x y`, `esc`, `move x y` | Unchanged. |
| `type <text> <string>` | Focuses the element (AXFocused, else click) and types the string with real key events. |
| `setvalue <text> <string>` | Sets AXValue directly (fast path for long pastes). |
| `key <combo>` | Real key events: `cmd+return`, `return`, `esc`, `cmd+n`, `cmd+k`, `up`, `tab`, `shift+tab`... |
| `wait <text> <timeout_ms>` | Polls until the element exists; prints elapsed ms; exit 2 on timeout. |
| `gone <text> <timeout_ms>` | Polls until no element matches; exit 2 on timeout. |
| `value <text> [nth]` | Prints the element's AXValue (or title). |
| `count <text>` | Prints the number of matching elements. |
| `windowid` | Prints the CGWindowID of the app's first window (for `screencapture -l`). |
| `serve` | Reads one JSON command per stdin line (`{"cmd":"press","args":["=fd.x"]}`), answers one JSON line each: avoids a process per step. |
