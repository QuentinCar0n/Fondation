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
| `fd.composer.mode` | Runtime mode (Supervised / Auto-accept / Full access), on the composer's + control: the picker is in its menu (iOS) or panel (Mac) | `supervised` \| `auto` \| `full_access` |
| `fd.composer.risk` | Mac: the warning tag beside + when the open thread runs in a risky mode (Full access) | the mode, `full_access` |
| `fd.composer.model` | Model / provider picker | provider instance id |
| `fd.sidebar.newThread` | New thread / new chat button | |
| `fd.sidebar.search` | Search button of the chat list (Mac, iPad); on the iPhone, the field "Search chats" | |
| `fd.sidebar.project.<projectId>` | Project row / header | |
| `fd.sidebar.thread.<threadId>` | Thread row in the list | run state kind (`idle`, `running`, `awaiting_input`, `completed`, `failed`, `cancelled`...) |
| `fd.thread.view` | Open thread screen (container) | thread id |
| `fd.thread.status` | Run status indicator of the open thread (Working / Done...) | run state kind |
| `fd.thread.title` | Title of the open thread | |
| `fd.message.user` | Every user message bubble (one per message, repeated) | item id |
| `fd.message.assistant` | Every assistant message | item id |
| `fd.message.media` | Every `media` item: the pictures, the video or the sound an agent sent with one call (repeated) | item id |
| `fd.media.card` | One card of it: pictures together, a video or a sound alone (repeated) | |
| `fd.media.image` | Each picture on a card (repeated), a button that opens it. Label: its `alt`, else its caption, else its file name | |
| `fd.media.video.play` | Play button over the still picture of a video. Gone while the video is on screen, back at its end | `Video, <length>` |
| `fd.media.audio.play` | Play or pause button of a sound. Its label starts with "Play" or "Pause" | `Audio` \| `Loading` |
| `fd.media.audio.position` | Where a sound is, adjustable | the length, or `<position> of <length>`, in words |
| `fd.media.actions` | The ⋯ of a card: Transcript, Save, Share | `<n> percent` while the file comes |
| `fd.media.retry` | Retry, in the place of a media that did not come | |
| `fd.media.transcript` | The words of a video or a sound (sheet on iOS, popover on the Mac) | |
| `fd.media.viewer` / `.close` | iOS: a picture full screen, and its Close button. The title says which one: `Draft B  2/2` | |
| `fd.approval.card` | Pending approval card | request id |
| `fd.approval.approve` | Approve (once) button | |
| `fd.approval.decline` | Decline button | |
| `fd.approval.askAgain` | "Ask again" under an approval that expired (`thread.request_expired`) | |
| `fd.approval.decision` | Resolved approval label (after decision) | `approve_once` \| `approve_always` \| `decline` ... |
| `fd.question.card` | Pending question card, one question at a time | request id |
| `fd.question.back` / `fd.question.skip` / `fd.question.next` | Question card with several questions: previous, skip, next | |
| `fd.question.submit` | Question card: sends the answers (last question) | |
| `fd.plan.card` | Plan card | |
| `fd.plan.toggle` | Header of the agent's step plan: folds or opens it. Its label says where the plan stands: `Plan from before your last message, 2 of 3` (Mac), `<step>, From before your last message` (iOS) | `Expanded` \| `Collapsed` |
| `fd.error.card` | Error row/card in the timeline | error code |
| `fd.diff.open` | Button that opens the thread diff | |
| `fd.diff.view` | Diff screen / panel | |
| `fd.diff.file` | Each file row in the diff (repeated) | file path |
| `fd.empty.addProject` | Primary action of the empty state (no project) | |
| `fd.connection.banner` | Reconnecting / offline banner | |
| `fd.settings.pairing.uri` | Mac Settings > About > Mobile app: pairing URI text (or its copy button) | the `fondation://pair?...` URI |
| `fd.pair.approvalCode` | iOS: the code to check on the Mac (sheet, or pairing steps) | |
| `fd.model.close` | iOS model sheet: Close | |
| `fd.pair.manualField` | iOS pairing screen: manual URI field | |
| `fd.pair.manualSubmit` | iOS pairing screen: connect button for the manual URI | |
| `fd.pair.error` | iOS pairing screen: error message | |
| `fd.thread.menu` | Thread actions menu button (rename, pin, archive...) | |
| `fd.settings.view` | Mac Settings (container), shown while Settings is open | page slug (`general`...) |
| `fd.settings.accounts.add` | Mac Settings > Accounts: Add account button | |
| `fd.settings.accounts.row.<id>` | Settings > Accounts row (Mac) or Providers > Accounts row (iOS) of one account | `signed_in` \| `signed_out` |
| `fd.settings.accounts.limitAction` | Mac Settings > Accounts: "When an account reaches its limit" picker | `offer` \| `switch` \| `wait` |
| `fd.limit.card` | Usage-limit row at the top of the message field, or on its own in a chat with no field (the feed shows no failure row for the limit meanwhile) | |
| `fd.limit.continueWith.<accountId>` | Its "Use <name>" action: the first account is the main button, the others are in `fd.limit.more` | |
| `fd.limit.more` | Its "..." menu | |
| `fd.thread.account` | Mac thread header: account of the open thread (shown with several accounts of its provider) | provider instance id |
| `fd.whatsnew.sheet` | What's New sheet (iOS and Mac), container | edition version (`0.1.0`) |
| `fd.whatsnew.title` / `.highlight` | Its title, its highlight card | |
| `fd.whatsnew.section.<kind>` | Section header; `<kind>` = `new`, `improved`, `fixed` | |
| `fd.whatsnew.item` | Every release-note row (repeated) | |
| `fd.whatsnew.continue` / `.close` | Continue button, round close button | |
| `fd.whatsnew.reopen` | Settings > About: "What's New in <version>" (reopens the sheet) | |
| `fd.onboarding.checklist` | Mac first-run guide: the setup checklist (WelcomeSetupChecklist) | |
| `fd.onboarding.step.<step>` | One checklist row; `<step>` = `service`, `agent`, `project`, `firstChat`, `account`, `phone`. Its label is `<title>, <state>` with state `done`, `to do now`, `later` or `optional` (an AX group has no value on macOS: scenarios match the label, e.g. `Fondation service, done`) | |
| `fd.onboarding.skip` | "Skip setup" button of the checklist | |
| `fd.onboarding.skipConfirm` | "Skip setup" button of the confirmation that follows | |
| `fd.onboarding.recheck` | "Check again" on the agent step (shown while it is the current step) | |
| `fd.onboarding.open.<step>` | Opens or closes the detail under a row (`agent`, `account`, `phone`) | |
| `fd.onboarding.startChat` | "Start a chat" on the first chat step, once the steps before are done | |
| `fd.onboarding.import` | Imports the ticked projects found on this Mac | |
| `fd.onboarding.close` | "Close", instead of "Skip setup" when every step is done | |
| `fd.help.topic.<id>` | One help topic, Mac Help window (window title "Fondation Help", matched as `AXWindow\|Fondation Help`) and iOS Help page (FondationKit HelpTopics ids) | |
| `fd.help.topicTitle` | Mac Help window: title of the open topic | |
| `fd.help.report` | Report a problem (Mac Help window footer, iOS Help page) | |
| `fd.help.contact` | Contact support (Mac Help window footer) | |
| `fd.help.welcome` | Welcome guide (Mac Help window footer) | |
| `fd.help.open` | iOS Settings > About: the Help row | |
| `fd.help.page` | iOS Help page | |
| `fd.onboarding.welcome` | iOS welcome screen (first launch, nothing paired) | |
| `fd.onboarding.welcomeTitle` | iOS welcome title, the screen's one brand line | |
| `fd.onboarding.welcomeStep.<n>` | iOS welcome steps in simple mode (1 to 3) | |
| `fd.onboarding.signIn` | iOS welcome: "Sign in", the main action | |
| `fd.onboarding.pair` | iOS welcome: Pair with a code (simple mode) / Connect locally instead | |
| `fd.onboarding.pairIntro` | iOS pairing explanation sheet (MobilePairingIntro): its title | |
| `fd.onboarding.pairIntro.close` | Its Close button | |
| `fd.pairIntro.scan` | Its "Scan the code" button (opens the scanner) | |
| `fd.pairIntro.address` | Its "Enter an address instead" button | |
| `fd.panel.newTab` | Mac right panel: "+" button (opens a New tab) | |
| `fd.panel.tab.new` | Mac right panel: the New tab chip | |
| `fd.panel.tab.<key>` | Mac right panel: one open tab; `<key>` = `diff`, `files`, `terminal`, `browser`, `pr`, `linked`, `mdevice`, `sidechat`, `agents` | |
| `fd.panel.launcher` | Mac New tab: the list of surfaces | |
| `fd.panel.launcher.<key>` | Mac New tab: one surface row (same keys as the tabs) | |
| `fd.panel.device.view` | Device panel (container) | |
| `fd.panel.device.list` | Device panel: the simulator list | |
| `fd.panel.device.row` | Device panel: each simulator row (repeated) | |
| `fd.panel.device.open` / `fd.panel.device.start` | Open (booted) or Start (stopped) button of a row; its label is "Open <name>" / "Start <name>" | |
| `fd.panel.device.refresh` | Device panel: Refresh devices | |
| `fd.panel.device.loading` / `.empty` / `.error` | Device panel: first discovery running, no simulator on this Mac, daemon unreachable | |
| `fd.panel.device.errorBanner` / `.actionError` | Device panel: short error sentence (list, open device) | |
| `fd.panel.device.screen` | Open device: the live screen | `Live video` \| `Live frames` |
| `fd.panel.device.connecting` | Open device: before the first frame | |
| `fd.panel.device.back` / `.home` | Open device rail: back to the list, Home | |
| `fd.settings.page.extensions` | Settings > Extensions page (Mac `FONDATION_SETTINGS_PAGE=extensions`, iOS `-FONDATION_SETTINGS_PAGE Extensions`) | |
| `fd.extensions.row.<id>` | Settings > Extensions: one extension row; `<id>` = extension id (`dev.fondation.automations`) | `enabled` \| `disabled` |
| `fd.extensions.toggle.<id>` | Its on/off switch (absent when this device may not flip it) | |
| `fd.extensions.permissions.<id>` | Its permissions disclosure; label lists them in plain words | |
| `fd.chats.extension.<surface>` | iOS chats list (iPad: sidebar): the row that opens an extension's screen, for example `vitals` | |
| `fd.artifact.card` | Card of an artifact in a conversation (one per artifact, repeated) | `Version <n>` from the second version on. The label says the title, the type and the state |
| `fd.artifact.retry` | Try again, on a card that failed or could not load | |
| `fd.artifact.chip` | Under a message that asks for a change: the artifact it is about | |
| `fd.artifact.draft` / `.remove` | Over the message field: the artifact the draft asks to change, and the cross that removes it | |
| `fd.artifact.viewer` | Full screen (iOS) or window (Mac) of an artifact | |
| `fd.artifact.close` / `.share` / `.compare` / `.versions` | Its controls | |
| `fd.artifact.version.<n>` | One version in the version strip | |
| `fd.artifact.pane` | One page on screen (two while comparing) | |
| `fd.artifact.ask` / `.send` | "Ask for a change" field and its send button | |
| `fd.artifact.status` | Pill over the page while the agent updates it, or when it failed | |
| `fd.mainChat.row` | First row of the chats list (iPhone, iPad, Mac): the main chat, or the offer to open it | |
| `fd.mainChat.updates` / `.update` | Main chat: one `chat_updates` item, one line per chat in it (repeated) | |
| `fd.mainChat.request` / `.next` / `.fold` / `.panel` | Main chat, above the message field: the chat whose request waits, the next request (from two on), hide or show the card, the whole panel. The card is the usual `fd.question.card`, `fd.approval.card` or `fd.plan.card` | |
| `fd.child.question` / `.field` / `.option` / `.send`, `fd.child.form`, `fd.child.approval` | Above the message field of a chat: the request of one of its sub-agents, one card at a time | request id |
| `fd.child.place` | In the header of that card, from two requests on: "1 of 2", spoken "Request 1 of 2" | |
| `fd.sidechat.field` / `.send` / `.stop` / `.queued` / `.failure` | Side chat: message field, Send, Stop in its place during a turn with an empty field, one waiting message (repeated), why a message did not leave | |
| `fd.mainChat.status` | Main chat: the line above the message field, opens the live view | |
| `fd.mainChat.live.section` | Live view: header of one state | `<state> <count>` |
| `fd.mainChat.live.chat` / `.close` / `.empty` | Live view: one chat (repeated), Close, no chat active | |
| `fd.settings.mainChat` | Settings > Agents: the main chat, on or off | |
| `fd.jumpspace.entry` | iPhone chats More menu: "Mac screen", shown while Jumpspace is on and remote control allowed. A menu item keeps neither its id nor its label on iOS: scenarios find it by the title "Mac screen" | |
| `fd.jumpspace.computers` | iOS Computers screen: the "Connect to <Mac>" row | |
| `fd.jumpspace.view` | iOS full screen Mac viewer | |

Repeated ids (`fd.message.user`, `fd.diff.file`) are counted by the drivers; that is how B3
checks "one user message" in the UI.

Mac first run (`lib/mac.mjs`): every launch is a returning user (`-onboarding.completed YES`)
unless the scenario's env sets `E2E_FIRST_RUN`: `1` clears the guide's saved state first (a real
first launch), `resume` keeps it and passes nothing (the launch after a quit, A7 and A8).

Mac text size: `E2E_TEXT_SIZE=12..20` in the env of a `launch` step sets Settings > Appearance >
Text size for that launch only, as a launch argument (nothing is saved). TS1 uses it.

Mac problem report: with `FONDATION_REPORT_DIR=<dir>` (Debug builds only) Help > Report a
Problem writes its zip to `<dir>` and shows "Diagnostics file ready", instead of opening Mail,
Finder or the browser. `checks/report-redacted.mjs <dir> <token file>` then fails on any token,
key, email address or home folder left in it (A9).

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
| `tap` | `id` or `label` (both: the element that has the two), `index` (default 0), `timeout_ms`, `edge` (`top`/`bottom`) | Waits for the element to exist and be hittable, taps it: in its middle, or 2 pt inside that edge (WK3). With `label`, `exact: true` takes these words only, in a scenario `tap: { label: "Rename", exact: true }` (TT2). |
| `doubleTap` | `id` or `label`, `timeout_ms` | Waits for the element on screen, taps its centre twice as fast as a finger (scenario step `double_tap`, BT1 and QU1: one page pushed, one answer sent). |
| `longPress` | `id` or `label`, `choose`, `timeout_ms` | Long presses the element, then taps the item `choose` of its context menu (scenario step `menu`, CO4). |
| `type` | `id`, `text`, `clear` (bool) | Taps the field, optionally clears it, types the text. |
| `key` | `key` (`return`, `delete`) | Types that key into the focused element. |
| `swipe` | `id` (optional), `direction` (`up`/`down`/`left`/`right`, `edge-left`/`edge-right`, `down-to-edge`, `pull`, `pinch`) | Swipes on the element or the app. `down-to-edge` drags from the page to the bottom edge, over the keyboard. `pull` drags 240 pt down from the middle of the element. `pinch` closes two fingers on it. |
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
| `systemButton` | `labels` (default `Allow`, `OK`), `timeout_ms` | Taps the first of these buttons that the system shows over the app: the permission of the first use of Face ID, or its Cancel (#2). The value is the text of the alert. |
| `notification` | `text`, `timeout_ms` | Finds a notification whose label contains `text` (banner, else Notification Center) and taps it (C5). `hold: true` opens it with a long press and leaves it open. An empty text is the newest one. |
| `notificationCenter` | none | Opens Notification Center, and allows Live Activities when the system asks. |
| `system` | `label`, `exact`, `gone`, `tap`, `timeout_ms` | What the system shows, outside the app: waits for these words, for their absence, or presses the button or link (AP2). |
| `previews` | `choice` (`Never`, `When Unlocked`, `Always`) | Settings of the simulator: Show Previews of Fondation only (AP3). |

Element lookup: an `id` ending in `.` is a prefix (`fd.sidebar.thread.` matches every row); a
`label` matches `label == text OR label CONTAINS text` (message text sits in one long label).

## 3. Mac driver (`scripts/local/mac-ax.swift`)

`mac-ax <pid> <command> ...`. A `<text>` that starts with `=` matches the AX identifier exactly
(`=fd.composer.send`); otherwise it matches any element whose line contains the text.

| Command | Does |
|---|---|
| `dump [depth]`, `press <text> [nth]`, `frame <text> [nth]`, `click x y`, `hover x y`, `esc`, `move x y` | Unchanged. |
| `rightclick x y` | A right click there, for a context menu. |
| `type <text> <string>` | Focuses the element (AXFocused, else click) and types the string with real key events. |
| `setvalue <text> <string>` | Sets AXValue directly (fast path for long pastes). |
| `key <combo>` | Real key events: `cmd+return`, `return`, `esc`, `cmd+n`, `cmd+k`, `up`, `tab`, `shift+tab`... |
| `wait <text> <timeout_ms>` | Polls until the element exists; prints elapsed ms; exit 2 on timeout. |
| `gone <text> <timeout_ms>` | Polls until no element matches; exit 2 on timeout. |
| `value <text> [nth]` | Prints the element's AXValue (or title). |
| `count <text>` | Prints the number of matching elements. |
| `windowid [onscreen]` | Prints the CGWindowID of the app's largest window (for `screencapture -l`); with `onscreen`, an on-screen window or exit 2, never a hidden one. |
| `serve` | Reads one JSON command per stdin line (`{"cmd":"press","args":["=fd.x"]}`), answers one JSON line each: avoids a process per step. |

## 4. Running the bench: builds, locks, captures

**Build path.** The bench builds into `E2E_BUILD_DIR`, default `/tmp/fd-e2e-build` (`mac/` and
`ios/` DerivedData, `mac-ax`, and one `stamp-<mac|ios>.json` per app). It is a fixed path on
purpose: it used to be under `os.tmpdir()`, and each sandboxed session has its own TMPDIR, so
runs used different builds. It is not the agents' `/tmp/fd-agents-dd-*` folders: those build
other bundle ids.

**Tools.** Beside Xcode, XcodeGen, Rust and Node: `ffmpeg`, which makes the pictures, the film and the
sound of MD1, MD2 and MD3 (`fixtures/media.sh`). Without it these three scenarios fail.

**Which binary runs.** At start the bench prints, for the daemon, the Mac app and the iOS app,
the exact executable path, its build time and the commit it was built from (from the stamp the
bench writes after its own build: `HEAD` short hash, `-dirty` when `apple/` had uncommitted
changes). It refuses to run (BUILD, BLOCKED, exit 2) when a Swift app was built before HEAD's
latest Swift commit, unless `--reuse-build` is given. The stamp counts only for the binary it
was written for (same mtime): an app rebuilt by someone else since is judged by its own mtime.

**Exit code.** 0: each scenario that had to run passed. 1: one failed, or the UI score went down. 2: one did not run, or none
did (the simulator did not start, a driver went down): it is BLOCKED in the report, and the run proves nothing about it.
A scenario that the options leave out (`--no-mac`, another simulator) does not change the code when another one ran.

**Locks.** Every agent wraps simulator and Mac test app use in
`until mkdir /tmp/fd-agents-e2e.lock 2>/dev/null; do sleep 20; done; ( ... ); rmdir /tmp/fd-agents-e2e.lock`
and every `xcodebuild` / `swift build` in the same with `/tmp/fd-agents-build.lock`. The bench
does it itself: it takes `/tmp/fd-agents-e2e.lock` first (waiting for it, with a message once a
minute), holds it for the whole run, build included, and takes `/tmp/fd-agents-build.lock`
around its build only. Both are given back on every exit (end, error, crash, Ctrl-C, SIGTERM);
only a SIGKILL leaves them, then `rmdir` them by hand once sure no run is alive. A caller that
already holds a lock does not deadlock: the bench sees `mkdir <lock>` in the command line of a
parent process (the usual `until mkdir ...; ( node run.mjs ... )` wrapper) and does not wait for
it. Any other caller that holds one sets `E2E_LOCK_HELD=1` (or `E2E_BUILD_LOCK_HELD=1`). The pid files `/tmp/fd-e2e-user-<mac|sim-...>.lock` stay: one bench run per device.

**Per-device locks** (two simulators). `/tmp/fd-agents-e2e.lock` keeps its meaning for agents
outside the bench: the simulator "iPhone" and the Mac test app. Besides it the bench takes one
lock per driven resource, always in this order: `/tmp/fd-agents-e2e.lock` when it drives the
Mac app or "iPhone", `/tmp/fd-agents-e2e-mac.lock` for the Mac app, then
`/tmp/fd-agents-e2e-<simulator slug>.lock` (`-iphone`, `-iphone-duo`). So
`E2E_SIM=iPhone node scripts/e2e-user/run.mjs ...` waits for the same lock as before, and a
`--no-mac` run on "iPhone Duo" takes only `/tmp/fd-agents-e2e-iphone-duo.lock` and runs next to
it. `E2E_LOCK_HELD=1` still means the caller holds `/tmp/fd-agents-e2e.lock`; the other locks
are the bench's own. An agent that drives "iPhone Duo" by hand wraps it in
`until mkdir /tmp/fd-agents-e2e-iphone-duo.lock ...`.

**Two lanes at once.** A run on a simulator other than "iPhone" defaults to port 47960 (lane
ports are 30 apart: daemon, +1 iOS command server, +2 explore control server, +3 cut proxy,
+10.. `second_daemon`) and to the folder `design/e2e/<date>-<lane>-<simulator slug>`. Its
throwaway daemon dir is its own (`mktemp`), the build dir is shared and only read (`--no-build`),
and the app is uninstalled and installed on its own simulator only. Crash reports: a simulator
app crash counts only on its own simulator (its UDID in the report); while another bench run is
alive, a Mac process crash counts only for the run whose daemon or Mac app had that pid (the run
that drives the Mac also owns its build's app and reports without a pid). `run.jsonl` has a
`crash_of_other_lane` row for each report left to the other lane.

**Sharded run** (`--shard-ios "iPhone,iPhone Duo"`). One command builds once (build lock), then
starts one bench per simulator with `--no-build` and waits for both:

    node scripts/e2e-user/run.mjs --lane nightly --shard-ios "iPhone,iPhone Duo"

The first simulator's lane also drives the Mac app (port `--port`, default 47930) and runs every
scenario that needs the Mac, every pairing variant (`mode: pairing`: A10, A3, A4, E6), E6 and H4,
the references, the UI score and the explore sessions. The others (port +30 each, `--no-mac`)
share the iPhone-only and daemon-only scenarios with it: longest first, each to the least loaded
lane, from the last known durations (`ms` of each `results.json` row, else the step times of
`run.jsonl`, newest run first), or by count when none is known. In pairing mode every lane that
drives an iPhone runs A2 first (the first lane keeps it where the file order puts it, after
A10); `optional_devices: [mac]` lets A2 skip its Mac steps on a lane without the Mac app. Each
lane writes its own folder, `<out>/lane-<simulator slug>/` (report, `results.json`, `run.jsonl`,
`lane.log`, shots); the parent writes the merged `report.md` and `results.json` in `<out>`: same
format, rows in the run's order, one A2 row per lane (the second lane's titles end with
`[iPhone Duo]`), evidence paths prefixed with the lane folder, plus `perf.json` and
`ui-score.json` of the first lane. Ctrl-C or SIGTERM on the parent stops both lanes, each
cleaning up its own simulator, daemon and locks.

**Pairing lane: the iPhone stays paired.** In pairing mode (nightly) every iPhone scenario that
relies on the app's saved pairing (not the `mode: pairing` variants, not a scenario whose every
launch passes `-FONDATION_DAEMON_URL`, A11) first checks that the iPhone is paired to its lane's
daemon: it is once A2 passed, and no longer after another pairing variant (A3, A4, E6, A10) or when
the welcome screen shows (a simulator left unpaired). Then the bench pairs it again through a link
(`ios_auto_paired` row in `run.jsonl`), so `--only AR1` or `--only NAV1,G3` works without A2. When
that fails, or while A2 is still to come in the run, the scenario fails at once with "iPhone not
paired to the bench daemon: <why>"; a step that times out on the welcome screen says "iPhone not
paired (welcome screen shown)".

**Captures.** Every screenshot step and reference waits for the screen to settle: captures are
repeated (up to 8, 400 ms apart) until two in a row show the same picture (under 0.2 % of the
pixels differ, so a caret or a spinner still settles). A blank capture (one flat color: a window
not drawn, a hidden window) never counts; still blank after 8 tries fails the step. The Mac
capture is the app's largest on-screen window by id (`windowid onscreen`). `run.jsonl` has one
`shot` row per capture (settled or not, tries, size).

**References** (`--references`, nightly). Each reference waits for the element that proves its
screen (`fd.message.assistant`, `fd.approval.card`, `fd.error.card`, `fd.plan.card`,
`fd.question.card`, `fd.composer.stop`, `fd.settings.view`) and for `fd.thread.view` = the
expected thread; without it the reference is not captured (a `-WRONG-SCREEN.png` is kept for
the record) and the run gets a `REFS` row in FAIL. iOS: light and dark (simulator appearance,
launched with `-fondation.mobile.colorScheme system`), sizes large and accessibility-extra-large.
Mac: light and dark (the daemon's `theme` setting, restored after), named
`mac-ref-<screen>-<light|dark>.png`. The approval reference uses a fresh supervised thread whose
approval nobody answers (the seeded one expires after the replay agent's 300 s); the bench
denies it once the references are taken, so no later scenario sees it.

**Holding an approval** (daemon steps). `respond_approval: <decision>` with `hold_ms: <n>` waits
for the approval (`timeout_ms`, default 10 s), keeps it pending `n` ms, fails if anything else
answered it meanwhile, then answers. `hold_approval: { ms, timeout_ms }` never answers: it waits
for the approval and checks it is still pending after `ms` (sets `${approval}`). A thread created
in Auto-accept or Full access approves by itself: hold approvals on `mode: supervised` threads.

**A dictation without a microphone** (DV1, DV2, DV3, DA1, DA2, DA3). Never the microphone of the Mac. Debug builds of both apps read
`FONDATION_DICTATION_SOUND` (launch argument on iOS, environment on the Mac): seconds of quiet room and of voice in turn,
`"3 0.3 2 1"` being 3 s of room, a syllable of 0.3 s, 2 s of room and 1 s of voice, then the room until the take ends. The
word `call` between two numbers pauses the take there, as a phone call does, until Resume. The daemon answers with
`fixtures/speech-helper.mjs`, one word per voice in order (alpha, bravo, charlie...), so lost, repeated or swapped sound shows
in the text. It is set with `daemon: { restart: "SIGTERM", env: { FONDATION_SPEECH_HELPER, FONDATION_SPEECH_DIR } }`; the
teardown gives `env: {}`. The folder needs a file named `ggml-tiny.bin` (empty), and the app
`-dictation.engine mac` (iOS) or the default `pref.voice.transcriber whisper` (Mac).
With the word `live` in the list, the words also come one by one while the voice speaks, as Apple's live recognition gives them on a
phone. One in five is missed there, and the text of the engine puts it back: the text changes and grows when a segment is final (DA1, DA3).

**A first launch** (SK2). Nothing is kept of the Mac: `fresh: true` in a `launch` step of the iPhone, `E2E_FRESH_CACHE: "1"` in
the `env` of one of the Mac. Only the caches of the bench app go, its settings stay. With `freeze: true` before it, the loading
state stays long enough for a picture.

**A jump of one frame on the Mac** (ET1). With `FONDATION_PLACE_PROBE=<file>` a Debug app writes where each message is, one JSON line
per layout pass that moves or resizes it. `checks/places.mjs <file> --from <ms> --to <ms>` fails when one of them left its place.
A place replaced in the same drawing of the app (`d`), or within 4 ms, was never on screen and does not count. With `--film`, a place that lasted less than 100 ms counts only when the film of `checks/film.mjs` (40 frames per second) shows it. `--follow 1`, while the last message is written: all goes up by what it grows.

**A request without an account** (AP1, AP2, AP3). `fixtures/request-agent.mjs` asks for one permission per turn: `/ask <name>`,
then a word of the scenario, then `after <seconds>`. Nothing runs, whatever the answer. Outside the app, the iPhone has
`notification: <text>` with `hold: true`, `notification_center: true`, `system_visible`, `system_gone` (`exact: true` for all
the words), `system_tap`, `previews: "Never"` and `push: { title, body, category, thread, occurrence }`, a push that the
simulator gives to the app.

**The service away** (daemon step). `service: stop`, then `service: start` on the same data. `freeze` keeps the connections open instead.

**A command that prints for a while** (CMD1, SD1, WK3, WK4, WK5, WK6). `fixtures/command-agent.mjs` is an agent that speaks ACP: it is
registered with `daemon: { post: "/api/providers" }`, and `/build <n>` in a message makes it print n numbered lines, one per
half second. `/build <n> write <m>` then makes it write an answer that counts to m at the same pace.
`/mixed <n>` makes it search, edit a file, then run two commands at once, of which the second one fails after n lines (WK6).
`lines: "line 001"` with `at_least`, `at_most` or `exactly` reads that output on screen, Mac or iPhone, and fails
when a line is missing, doubled or out of order. A hole that closes within `timeout_ms` passes, with its time in the journal.
`${proxy}` is the address of the cut proxy: a Mac app launched with `FONDATION_DAEMON_URL: "${proxy}"` is cut by `net` too.

**Rows of the chat** (iPhone). Every scenario that ends with the app in front reads its tree and fails when a row of the
chat is drawn over the next one by more than 2 pt (`lib/rows.mjs`). Rows that open or close have 3 s to come to rest.
`ios: { rows: "apart" }` runs the same check in the middle of a scenario (WK3).

**Pictures from “Photos…” on the Mac, without the panel.** In a Debug build, each choice of “Photos…” takes the next file of
`FONDATION_PICK_PHOTOS` ("path|path"), in the `env` of the Mac app (IM2). `fixtures/ios-dictations.sh <thread id> <n>` passes when
the iPhone app keeps the audio of exactly that many takes of this chat (DV4).

**A host that says no** (net step). `net: { refuse: "/api/dispatch" }` answers 500 (or `status`) to every POST on that path, in
the daemon's place, until `net: { allow: true }`, which fails when nothing was refused (DR3, DR4).

**A slow host** (net step). `net: { rate: 40000 }` lets that many bytes a second through, all connections together, until
`rate: 0`. `net: { sent: <name> }` keeps how many came through so far in `vars.<name>` (MD4, MD5).

**What a press did, read from the system.** `ios: { footprint: <name> }` keeps the memory of the app in MB (MD5).
`fixtures/ios-saved.sh photos|files|cache <file>` finds a file with the same bytes on the disk of the simulator (MD4, MD5).
`mac: { full_screen: "<picture>" }` waits for a window of the app that covers a whole display and takes its picture (MD2).

**Reduce Motion** for one launch, in a Debug build: the argument `-FONDATION_REDUCE_MOTION 1` on iOS, `FONDATION_REDUCE_MOTION: "1"`
in the `env` of the Mac app. The setting of the simulator or of the Mac does not change.

**The first message, frame by frame** (FM1, FM2). `lib/first-line.py` follows its first line in the run's film and fails on a blank
frame, a jump, a move after it came to rest, or a hole in the film while it moves. With `--fade` nothing may move at all.

**The message field and the keyboard, frame by frame** (KB3). `lib/keyboard-film.py` follows the row of buttons of the field in
the run's film, up and down, and fails when it goes past one of its two places, turns round, or jumps.

**A press and its result.** `press: <target>` with `then: { value: "Expanded" }`, `{ visible: <target> }` or
`{ gone: <target> }` presses once and waits for that result (`timeout_ms`, default 3 s). It fails when the result does not come,
when it was there before the press, and for every AXPress error but -25200: that one also comes when the press worked and
replaced the pressed element, so the result decides and the code is kept in the journal (`lib/press.mjs`).

**Context menus.** `menu: <target>` with `choose: <item>` opens the context menu of the target (right click on the Mac, long
press on the iPhone) and chooses the item with exactly those words. The step says that the item was chosen: check what it did.
`E2E_AX_BIN` names a `mac-ax` outside the build folder, compiled there when it is missing, for a run with `--no-build` on a build
whose own `mac-ax` is older than a command the scenario needs.

**Touch targets** (iOS step). `min_size: <target>` with `size` (default 44) fails unless the
element's frame is at least that wide and tall (BT1).

**A cut control** (iOS step). `inside: <target>` with `of: <target>` fails when the first one goes past the top or
the bottom of the second one: a button that a panel cuts (MC1). `of: "screen"` is the whole screen (MEM1).
With `sides: true`, nor past its left or right edge: a picture half out of a row that scrolls (ART2).

**Rows over each other** (iOS step). `above: <target>` with `below: <target>` fails unless the first
element ends before the second one starts. The timeline places its rows itself, so a row with a wrong
height draws over its neighbours while every label is still found (PL1). `by: <pt>` asks for that
much room between the two (MC1).

**Distance to the bottom** (iOS step). `bottom_gap: <target>` with `max: <pt>` fails when the element
ends further than that from the bottom of the screen (HB1: the new chat's composer).

**Same place** (iOS and Mac step). `place: <target or list>` with `as: <name>` keeps where the first of these
targets on screen is in the open chat; `same_place: <name>` with `within: <pt>` (default 2) fails when it moved
or is gone (ET1 at the end of a turn, RC1 and RC2 after a 10 s cut).

**Open menu** (Mac step, TS6). `menu_shot: <target>` with `item: <row>` opens the menu, waits for the row and closes the
menu without a choice. `name: <picture>` takes the menu, which `screenshot` never shows. The value is the height of the row:
`as: <name>` keeps it, `taller_than: <pt>` fails when the row is not higher.

**Wheel** (Mac step, DA1). `wheel: <target>` with `by: <points>` and `events: <n>` (default 10) turns the wheel over an element:
over 0 goes up, under 0 goes down. The iPhone has `swipe` with `on: <target>`.

**Frames lost in a scroll** (Mac step, no scenario yet: issue #30). `scroll_rounds: { base, with, probe, at_end }` scrolls two
chats of the sidebar in turn, up and back to the end, and compares the late frames that `FONDATION_FRAME_PROBE` counted
(Debug builds only). It passes when the second chat loses at most `max_diff` ms per second more (default 5). A round counts
only on a quiet Mac: no build lock, no compiler above 5 % of a processor, a load under 25. The run's own build ticket does not
count as a build when `E2E_BUILD_TICKET` holds its text. `earlier: <n>` presses "Show earlier turns" that many times before
each round. After `minutes`, or after `quiet_ms` of waiting, `at_least` good rounds of each chat still give a verdict (default:
all `rounds`). With fewer, or when the first chat moves by more than `max_diff` by itself, the step fails and says no figure.
The rounds are in `${out}/scroll-rounds.json`.

**PUT** (daemon step). `put: <path>` with `body` sends a PUT (EXT1 turns an extension off and on: `put: /api/extensions/<id>`).

**Cleanup** (daemon steps). A scenario that creates state leaves none behind: its `teardown`
undoes it. `delete: <path>` sends a DELETE to the bench daemon (404 counts as done, `optional`
ignores other errors). `delete_bot: <id> | [<ids>] | "all"` denies an approval still open on
the bot's home thread, then deletes the bot with its inbox and journal; an id whose variable was never set (setup failed before it) is
skipped. J1 and J2 delete their bots, so G3 run after them audits the same screens as alone.
Every iOS scenario also starts in portrait (the bench rotates the simulator back first).

**UI score** (`--score`, nightly). `ui-grid.md` is applied by `claude -p` to the references
only, three times in parallel. `ui-score.json` (version 2) keeps every grading (`runs`) and per
capture the three sums, their median and the median of each criterion. The gate fails the run
when a capture's median is lower than its median in the previous run of the same lane (a
previous score without medians is not compared).

**Tests** of the pure helpers (PNG reading, settled capture, medians, build freshness, locks,
lane split, merged report, crash attribution):
`node --test scripts/e2e-user/lib/bench.test.mjs`.
