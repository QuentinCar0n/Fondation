# Settings scroll performance (2026-12-20)

Report: "scrolling in Settings is laggy on macOS" (installed build fb807671, advanced mode).

## Method

- Bench inside the app: `SettingsPerfProbe` (Mac app), inert unless `FONDATION_PERF_SETTINGS=<out.json>`.
  For every Settings page: open it, measure 3 s idle (main run loop busy time), then scroll it down and
  back up at 1500 pt/s, frame by frame from the display link (`FrameRecorder`, `RunLoopBusyRecorder`
  in FondationKit `ChatPerfProbe.swift`). A hitch is a frame later than 1.5 refresh intervals.
- Release build, bundle id `com.ultra.fondation.mac.perf`, unsigned, throwaway home (`CFFIXED_USER_HOME`)
  and throwaway empty daemon on port 7611, advanced mode, 120 Hz display. Launch environment:
  `FONDATION_ALLOW_TEST_HOOKS=1 FONDATION_DAEMON_URL=http://127.0.0.1:7611 FONDATION_DAEMON_DATA_DIR=<dir>
  FONDATION_NO_HELPER_LAUNCH=1 FONDATION_NO_STOP_HOTKEY=1 FONDATION_NEWTHREAD=1 FONDATION_SETTINGS=1
  FONDATION_PERF_SETTINGS=<out.json> FONDATION_PERF_EXIT=1`, arguments
  `-onboarding.completed YES -fondation.ui.mode advanced`. Optional `FONDATION_PERF_SETTINGS_PAGES=general,agents`.
- Profiles with `sample` (symbols from the dSYM). Synthetic SwiftUI test app for isolation.
- Raw JSON: `design/perf/settings-scroll-2026-12-20/` (`before.json`, `after.json`).

## Findings

1. Only one page is really bad: **General** in advanced mode, 12,500 pt tall (General, Appearance, Chat,
   Voice and Keybindings on one page). 549 hitches in one pass, p50 17.9 ms, p95 26.3 ms, worst 87 ms,
   main thread 97 % busy. Every other page has 0 to 2 hitches. Idle cost is nil on every page (no timer
   or store update redraws a page while nobody scrolls).
2. The profile: on every scrolled frame SwiftUI places the whole page again
   (`UnaryChildGeometry` -> `_FlexFrameLayout.placement` -> `explicitAlignment` -> `childGeometries`
   -> `StackLayout.prioritize`). Almost no app code runs (no body work, no IO, no formatting).
3. Ruled out by measurement: the custom scroll bar and `onScrollGeometryChange`, `defaultScrollAnchor`,
   `scrollIndicators`, the main window around the Settings overlay (same numbers in a window of its own),
   hover tracking, `ScrollViewReader` ids, `Group(subviews:)` sections.
4. Isolated in a synthetic SwiftUI app (170 rows, 10,000 pt): plain rows scroll at 12 % CPU with 0 hitches.
   One native segmented `Picker` per row: 96 % CPU, 522 hitches. A native popup or switch per row: about
   57 % CPU. The same rows in a `LazyVStack`: 1 hitch. AppKit-backed controls (segmented pickers,
   switches, popups, menus) laid out in a long non-lazy page are what costs, in proportion to how many
   of them the page holds.
5. Keybindings is 7,400 pt of the General page (about a hundred rows with a menu, a popover anchor and
   keycaps each). Without it the page drops to 71 hitches.

## Changes

- Keybindings rows in a `LazyVStack` (same divider and card), so rows far from the viewport are not laid out.
- Explicit alignment guides on the Settings column (same values as the defaults): removes the per-frame
  alignment query on the whole page seen in the profile.

## Results (one pass down and up, 1500 pt/s, 120 Hz)

| Page | Hitches before | after | p50 ms before | after | main busy before | after |
|---|---|---|---|---|---|---|
| General (advanced) | 549 | 372 | 17.9 | 11.4 | 97 % | 89 % |
| Agents | 2 | 0 | 8.3 | 8.3 | 67 % | 58 % |
| Others | 0 to 2 | 0 to 2 | 8.3 | 8.3 | 2 to 34 % | 1 to 30 % |

General is better but still not smooth. Not shipped, measured:

- The whole Settings column as a `LazyVStack`: General 110 hitches (p50 8.3 ms), but Agents rises from
  0 to 33 hitches with 110 ms spikes when a large section is built, and the content height becomes an
  estimate (the scroll bar jumps). Search jumps to a row inside a section not yet built would stop at the
  section.

## Second pass: General under target (same day)

Decision from the owner's side: keep the page structure (no split), draw `SSegmented` in SwiftUI, make
Appearance, Chat and Voice rows lazy, keep the root a plain stack. Target: General under about 60 hitches
per pass and p95 under 20 ms, no other page worse.

What the measurements showed (each line is one bench pass, General page, 120 Hz):

1. SwiftUI `SSegmented` plus lazy rows in every Appearance, Chat and Voice section: no gain
   (382 hitches against 356). Lazy section rows were even harmful once Keybindings was a plain stack
   again (357 hitches, 450 ms spikes): **not shipped**.
2. Each page of the group alone scrolls with 0 to 4 hitches. Together they reach 380. Appearance plus
   Keybindings alone already gives 238. The cost is not a control count: a lazy container that changes
   its children while scrolling (Keybindings rows coming into view, the 30 fps previews of the
   Working indicator cards in a `LazyVGrid`) makes SwiftUI lay the whole page out again, and that pass
   costs in proportion to every view on the page.
3. The five Working indicator previews tick 30 times a second while visible. In a plain stack they never
   stop (no `onDisappear` while scrolling), so the whole page was laid out again 30 times a second even
   scrolled far away (452 hitches in that configuration).
4. Building a Keybindings row parsed every binding and every catalog condition again (`whenVariables`
   and conflict lookup per row), `SText` made a new `NSLayoutManager` per body and `SFont.ui` built a
   new `NSFont` from a descriptor per call.
5. Upper bounds with same-size stand-ins: removing every native switch saves about 25 hitches, every
   native popup about 35. The native segmented control costs 70 to 230 hitches against about 40 for the
   SwiftUI one in the final configuration.

Changes:

- `SSegmented` drawn in SwiftUI with the native metrics read off renders (24 pt, equal segments,
  5.5 pt corners, 12 pt padding, track and inactive fills, 1 pt separators hidden next to the selection,
  selection in the tint when the window is key and gray otherwise, press and hover feedback, focus ring
  and left/right arrows with Full Keyboard Access, VoiceOver tab group with the selected trait).
  Pixel diff of every Settings render against the native control: only antialiasing inside the control.
- Keybindings rows back in a plain stack, with one `RowContext` (known condition variables, bindings by
  shortcut) shared by every row.
- `SFont.ui` and `SText` cache what they measure (`Mutex`, by size and weight).
- Working indicator previews animate only while on screen (`onScrollVisibilityChange`); off screen the
  same row is shown at rest, same size.

Results (Release perf build, one pass down and up at 1500 pt/s):

| Page | Hitches 0ec5cfe1 | after | p95 ms 0ec5cfe1 | after | worst frame 0ec5cfe1 | after |
|---|---|---|---|---|---|---|
| General (advanced) | 348 to 361 | 45 to 51 | 26.4 to 27.3 | 8.3 | 74 to 76 ms | 50 to 81 ms |
| Agents | 0 | 0 to 1 | 8.3 | 8.3 | 8.3 | 16.7 |
| Others | 0 to 2 | 0 to 1 | 8.3 | 8.3 | 16.7 | 16.7 |

The remaining hitches are single frames (16.7 ms) plus one or two spikes per pass when Appearance's
theme cards come into view. Raw JSON: `before2.json`, `after2.json` (all pages) and `after2-general.json`.
Runs where the scroll did not start (`travelled_pt` 0) are discarded.
