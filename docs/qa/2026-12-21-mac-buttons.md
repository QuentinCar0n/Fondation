# Mac buttons and robustness, 2026-12-21 (agent D)

Debug build of the working tree, bench daemon with replay providers only (no real account),
driven by `scripts/e2e-user/run.mjs --lane nightly --no-ios`. Output and screenshots:
`design/e2e/2026-12-21-mac-buttons/`.

## Method

1. **Inventory (static).** Every `Button`, `Toggle`, `Menu`, `contextMenu` and
   `keyboardShortcut` under `apple/Apps/FondationMac/Sources` was listed by file and grouped by
   screen (206 files, about 73,600 lines): 958 button sites, 43 toggles, 75 menus,
   28 context menus, 106 keyboard shortcuts, 89 test identifiers. Icon-only buttons without a
   spoken label were flagged (5).
2. **Presses (bench).** The main path controls were pressed on the running app and the result read
   back from the accessibility tree, with a time limit per press. Regression scenarios:
   **BT2** (buttons and navigation), **QU2** (questions, approvals, plans), **US3** (Usage).
3. **Robustness.** Double clicks (raced presses), answers sent twice, answers to a closed card,
   daemon restart, app relaunch with a pending question, narrow window, dark theme, quick period
   switches. Daemon side: unit tests in `fondation-orchestrator`.

Buttons per screen (static count of button sites): Settings 256, PR and Issues 175, right panel
121, composer 89, app shell 75, Activity and Usage 71, sidebar 54, Bots 50, Home 20,
Automations 19, chat timeline 17, palette 4, notices 2, Health 1.

Result key: **OK**, **Fixed** (with the commit), **Open** (left, with why).

## Sidebar and navigation (BT2)

| Button | Result | Fix |
|---|---|---|
| Chat row (`fd.sidebar.thread.*`) | OK: opens the chat, its first message drawn within the time limit | |
| Chat rows clicked three times fast on two rows (raced) | OK: lands on the last row clicked, no blank page | |
| Back / Forward (cmd+[ , cmd+]) | OK: return to the previous and next chat | |
| New chat (`fd.sidebar.newThread`) | OK: opens Home with the composer | |
| Row clicked during its insertion animation | Open (bench only) | A click on a row just inserted at the top hits the row under it while the list slides; scenarios wait 800 ms |

## Chat header and composer (BT2)

| Button | Result | Fix |
|---|---|---|
| Chat menu (`fd.thread.menu`) | OK: opens, Esc closes | |
| Model (`fd.composer.model`) | OK: opens the model menu, Esc closes | |
| Composer Stop button | Open: no spoken label | In `FondationMacApp.swift` (agent B's file), report only |
| Diff scope menu | Open: exposes a second chevron element to VoiceOver | Cosmetic, left |

## Right panel (BT2)

| Button | Result | Fix |
|---|---|---|
| New tab (`fd.panel.newTab`) | OK: opens the launcher | |
| Launcher Files, Terminal | OK: open their tab | |
| Tab (`fd.panel.tab.*`) | **Fixed**: the tab's close button carried the same identifier as the tab and came first in the tree, so a press on the tab's identifier closed it | Identifier set before the overlay; the close button gets `fd.panel.tabClose.<key>` (7e769e7d) |
| Cmd+W on Files | OK: closes the active tab | |
| Cmd+W inside a terminal | OK by design: asks "Close this terminal?" in a modal alert (Settings > General, on by default) | Scenarios close the terminal tab with its close button: the alert blocked every later step of run 4 |
| Icon button in `MacChrome.swift` | Open: no spoken label | Agent B's file, report only |

## Usage (US3, BT2)

| Button | Result | Fix |
|---|---|---|
| Cmd+U, open and close | OK | |
| Period buttons pressed fast | **Fixed**: each press started a load; an older period's result or error could land on the newer one | One load at a time, the previous one cancelled (0b98cba9) |
| Refresh (`fd.usage.refresh`) | **Fixed**: when the daemon did not answer, the old limits stayed as if fresh | "Showing the last limits read" notice with Retry (6e78088c) |
| Close (`fd.usage.close`) | **Fixed**: no spoken label | "Close usage" label and tooltip (6e78088c) |
| Warm visits | OK: no loading state on the second and third visit | |
| Dark theme, window 720 x 520 | OK | |
| Daemon restarted, then Refresh | OK | |
| Bench daemon and real accounts | **Fixed** (serious): the bench daemon read this Mac's real provider accounts for Usage | Replay-only test configuration returns no account card (c10ffecb) |
| Limits cache on disk | **Fixed**: an empty report never cleared the old filled copy, which came back at each launch | Empty report removes the disk copy (29d2b7f9) |
| Figures and charts under Reduce Motion | **Fixed**: springs ran | `FMotion.pick` (6e78088c) |

## Settings (BT2)

| Button | Result | Fix |
|---|---|---|
| Cmd+, | OK: opens Settings | |
| Sidebar rows Account, General, Notifications, Agents, Projects, Extensions, About | **Fixed**: no identifiers, page not readable by tests | `fd.settings.nav.<page>` (eb236e37), page title in the view's spoken label (29d2b7f9) |
| Esc | OK: back to the chat | |

## Palette and search (BT2)

| Button | Result | Fix |
|---|---|---|
| Cmd+K | OK: opens the palette, Esc closes | |
| Cmd+F | OK: opens find | |
| Esc on find | Open: the "Find in thread" bar was still open in the next scenario (screenshot above) | Not investigated |

## Questions, approvals and plans (QU2)

**QU2 did not get past its first part on the bench.** In runs 3, 4 and 5 the click on a chat
created a moment before in supervised mode does not open it: the row is hovered, the chat on screen
stays the previous one, and the question card cannot appear (`shots/mac-QU2-fail-1-1797900335085.png`).
Chats created without a mode (BT2, US3) open with the same click. Not explained by 17:00: it may be
a real bug on the main path (a new chat that does not open on click), to check by hand. The cases
below were fixed in code and checked by unit tests and by reading, not pressed on the bench.

| Case | Result | Fix |
|---|---|---|
| Plan approved twice, or a decision on another chat's plan | **Fixed**: the daemon took a second decision | Refused with "This plan was already answered." (orchestrator test `a_plan_takes_one_decision_only`) |
| Plan buttons | **Fixed**: French labels, both buttons live after a press | "Approve and run", "Revise", one decision only (134d7425) |
| Answer refused, or daemon stopped while sending | **Fixed**: card stuck as sending, attachments lost | Card usable again, attachments put back (134d7425) |
| Option picked just before switching chats | **Fixed**: sent to the chat now on screen | Sent to the question's own chat (134d7425) |
| Answer sent twice, answer to a closed card, answer after restart (daemon) | OK: existing daemon tests (B9, B10, chat chaos restart) | |
| Single and multiple choice clicked twice, other chat, answered from the phone, app relaunched, turn stopped, daemon restarted (Mac UI) | Not run | Written in QU2, blocked at part 1 |

## Accessibility and motion

| Item | Result | Fix |
|---|---|---|
| Add project Back arrow | **Fixed**: no label | eb236e37 |
| Automation queue "More actions" menu | **Fixed**: no label | eb236e37 |
| Automation templates Close | **Fixed**: no label | eb236e37 |
| Activity loading pulse, bot Today cards, attachment tray | **Fixed**: animated under Reduce Motion | eb236e37 |

## Measures (bench run 5, Debug build)

Chat row click to its first message 0.7 to 1.3 s (the click itself takes about 1.2 s in the bench
driver); Back and Forward 0.4 to 0.6 s; panel launcher 51 ms, tabs 0.1 s; Usage open 83 ms warm,
249 ms after a cold miss of 1 s in one run; Settings 851 ms to open, 0.16 to 0.66 s per page;
new chat 416 ms. Before this pass these screens had no identifiers, so no earlier figure exists.

## Counts

- Pressed on the bench: 45 buttons and keys (BT2 34, US3 11). QU2 pressed 1 (the chat row).
- Broken found: 21. Fixed: 16. Left open: 5 (two unlabeled buttons in agent B's files, one
  duplicate chevron element, Esc on find, a new supervised chat not opening on click).

## Not tested

200 chats, very long chats, minimum window size below 600 x 400, Increase Contrast, keyboard-only
navigation, sleep and wake, secret requests in the UI, form questions with attachments in the UI,
several real accounts and limits reached (no real accounts on the bench by rule), very large
numbers in Usage, PR and Issues (175 button sites), Bots, Automations beyond the labels above,
context menus.
