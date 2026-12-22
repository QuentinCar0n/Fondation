# iOS buttons, 2026-12-21 (agent C)

Simulator "iPhone Duo" (iOS 27, 466 x 678 pt, its navigation and tab bars sit in a side rail),
bench daemon with the seeded threads, Debug build of the working tree. Two passes:

1. **Inventory.** On each screen the accessibility tree (XCUITest `tree`) was read and every
   button, switch, cell, field and menu item on screen was listed with its frame and label:
   213 distinct controls on 27 screens. A control under 44 x 44 pt or without a label is flagged.
   VoiceOver's own view was checked with `-FONDATION_A11Y_DUMP` where XCUITest disagreed.
2. **Presses.** The main controls of each screen were pressed and the result read back from the
   tree (the page that opened, where Back landed, the menu items, the daemon's record for questions
   and approvals). Regression scenarios: BT1 (buttons), QU1 (questions and approvals), US2 (Usage).

Response time: every press below drew its result in the next capture (under 1 s, including the
XCUITest round trip of about 1 s). A simulator does not prove 120 Hz on a phone; motion was not
measured in this pass (agent A owns the transitions).

Result key: **OK**, **Fixed** (fixed in this pass, with the commit), **Open** (left, with why).

## Home (new chat)

| Button | Result | Fix |
|---|---|---|
| Account and "Chats ›" (`fd.chats.avatar`) | OK: opens the full list | |
| Recent chats (5 rows, `fd.home.recent.*`) | OK: open the thread, 44 pt tall | |
| Composer + (`fd.composer.mode`) | OK: menu Camera, Photos, Files, Connectors, Skills, Permissions, devices | |
| Model (`fd.composer.model`) | OK: opens the model menu | |
| Mic | OK: label "Start voice input", 44 pt | Not pressed: needs the microphone permission prompt (machine rule) |
| Send (`fd.composer.send`) | OK: disabled while empty; sends and opens the thread (NAV1) | |
| Project chip (`fd.newchat.project`, rail) | Open: 46 x 36 pt | In A's files (side rail layout) |

## Full list

| Button | Result | Fix |
|---|---|---|
| Account (`fd.settings.open`) | OK: signed out opens sign-in, its Settings button leads on | |
| Notifications (`fd.chats.notifications`) | OK: opens the notice sheet, its Close closes it | |
| New chat (`fd.chats.list.close`) | **Fixed**: its right half did nothing | List swipe-back strip lay over the header (see Search) |
| Search row (`fd.sidebar.search`) | OK: shows and focuses the field | |
| Search Close (system X) | **Fixed**: did nothing, even tapped twice | The 28 pt swipe-back strip on the list's right edge covered the header; it now starts under the header and is 16 pt wide (MobileChatsPager, agent A agreed) |
| Bots › (`fd.chats.more.bots`) | OK: opens Bots, Back returns | Open: 41 x 32 pt target |
| New bot (`fd.chats.bots.new`) | OK: 64 x 70 pt | |
| Health row | **Fixed**: when the app opened on the full list, the first page pushed from it replaced the list, so Back from Health went to the new chat | A page pushed from the launch list goes on top of it; a double tap no longer pushes the page twice (MobileLaunchRoute) |
| Archived chats row | OK: opens the sheet | |
| Thread rows, double tap | OK: one thread pushed (BT1 counts `fd.thread.view` = 1) | |
| Projects, project rows, Recent options | OK | "Recent" header 300 x 32 pt (a disclosure header, the whole row) |
| Tab rail Chats, PR / Issues, Usage | OK: 44 x 58 pt | |

## Archived chats (sheet)

| Button | Result | Fix |
|---|---|---|
| Archived row | **Fixed**: a tap did nothing (choices only on long press) | A tap opens Unarchive and Delete, same as the long press; VoiceOver hint added |
| Unarchive (seeded thread) | OK: back in the list (daemon checked in BT1) | |
| Options menu (filter, sort, refresh) | OK | |
| Done | OK: closes | |

## Health

| Button | Result | Fix |
|---|---|---|
| All / None ("Allow every category", "Allow no category") | **Fixed**: 17 x 18 and 37 x 18 pt | 44 x 44 pt each (BT1 asserts it) |
| Per group All / None | **Fixed**: 31 x 14 pt | 44 pt touch area, header keeps its height |
| Category tiles (14) | OK: 318 x 44 pt, toggle | |
| Back | OK: returns to the list | XCUITest reads no label; VoiceOver reads "Back, button" (checked) |

## Thread

| Button | Result | Fix |
|---|---|---|
| Thread actions (`fd.thread.menu`) | OK: Rename, Unpin, Share, Model, Autonomy, Coordinator, Files, New terminal, Review changes, Computers, Copy Link, Archive, Delete | Open: 56 x 36 pt in the rail |
| Files (menu) | OK: Files panel opens, `README.md` opens a preview (Preview / Source segments) | |
| Panel close (`fd.panel.close`) | OK: back to the thread | |
| + > Files | OK: system document picker | It shows in light mode in a dark app (system) |
| Copy, Share, Fork, Read aloud under a reply | **Fixed**: 32 x 32 pt | 44 pt touch targets, the row keeps its height and the first icon its place |
| "Ran 1 command" | OK: unfolds | 358 x 28 pt (full-width row) |
| Back | **Open**: no Back button on iPhone Duo in a thread (edge swipe only) | Side rail layout in A's files; reported to A |
| New chat (pencil) | OK: back to a fresh new chat (NAV1) | |

## Questions and approvals (QU1, daemon record checked)

| Case | Result |
|---|---|
| Single choice, double tap on Submit | OK: one answer, right text, run completes, no error |
| Multiple choice | OK: answer holds the checked options only, state announced |
| Free text | OK |
| Form with two questions, answered elsewhere while open | OK: card leaves the phone |
| Turn stopped while open | OK: card goes, composer returns |
| App killed with a question pending | OK: card back after relaunch, one answer |
| Two questions at once, phone on a third chat | OK: no stray card; one answered, the other untouched |
| Approval, double tap on Approve | OK: one decision |
| Approval answered elsewhere | OK: buttons go |
| Submit / Dismiss double tap | **Fixed**: guard so a second tap before the redraw never sends twice |
| Plan approval, secret request, network cut while sending | Not tested: replay agent has no trigger; network cut needs the Direct mode proxy |

## Settings (every page opened, Back checked)

| Page | Result | Notes |
|---|---|---|
| Close (`fd.settings.close`) | OK: 44 pt | |
| Account header menu | OK: Sign in, AI accounts | |
| AI accounts, Usage & limits, Computers, Notifications, General, Chats & projects, Extensions, Archived chats, Advanced, Help, About | OK: each opens, Back returns to the Settings home | |
| Search settings field | **Fixed**: had no accessibility label | "Search settings" |
| Sign-in e-mail field | **Fixed**: had no accessibility label | "E-mail address" |
| Computers: Add computer (+) | Open: 25 x 36 pt | |
| Computers: "Sign in to Fondation Connect" | Open: 307 x 19 pt text button | |
| Extensions: Permissions | Open: 278 x 25 pt | |
| Switches (Notifications, Extensions, About, General) | OK: system switches | |

## PR / Issues and Usage

| Button | Result | Fix |
|---|---|---|
| Pull requests / Issues segments | Open: 116 x 32 pt | |
| Saved views, More filters, state, involvement, label filters | Open: 30 pt tall chips | |
| Search (PR) | Open: 27 x 36 pt | |
| Usage account bars | OK: open the account details | Open: 34 pt tall (bars 8 pt apart) |
| Usage pace mark | **Fixed**: the line crossed the percent ("82|%") | Two short ticks on the bar's edges |
| Usage period switch pressed quickly (advanced) | **Fixed**: a cancelled request could show its failure on the new period | Failure of a cancelled or older period is dropped; error reset on period change |
| Usage after a failed refresh | **Fixed**: leaving the page could mark values stale | Cancellation is not a failed refresh |

## Not pressed

Mic (permission prompt), Camera and Photos pickers, Delete on a real thread (seeded Unarchive only),
Bots creation flow beyond its first sheet, automations pages, every row of every Settings page
(pages opened and inventoried, not each control pressed), rotation (iPhone Duo is fixed),
Reduce Motion and Reduce Transparency, memory warning.

## Count

Controls inventoried (size and label read from the accessibility tree): 213 on 27 screens.
Pressed and checked: about 75 (the rows above, plus every Settings page opened and closed).
Broken: 14. Fixed: 13. Left open: 1 (no Back button in a thread on iPhone Duo, agent A's side rail
layout), plus 11 small targets under 44 pt listed above as Open.

Runs (iPhone Duo): BT1 PASS (design/e2e/2026-12-21-c-bt1), US2 PASS and QU1 PASS up to the plan
case, since removed (design/e2e/2026-12-21-c-robust2).

## Also seen, outside this pass

- The bench daemon's Usage page showed the owner's real account names and limits (Claude, SKA,
  Augura) when no fixture is given: the usage limits route reads this Mac's real accounts. Report
  for agent D (daemon).
- XCUITest lists the new chat page's controls while the full list covers it; VoiceOver does not
  (checked with the accessibility dump). Not a user-facing bug.
