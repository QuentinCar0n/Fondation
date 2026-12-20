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

## Next step (needs a decision)

The remaining cost is the native controls of Appearance, Chat and Voice on the same 12,500 pt page.
Options: split the advanced General page back into separate pages (each about 1,500 to 5,000 pt, all
smooth today), or draw the short segmented choices (`SSegmented`) in SwiftUI instead of a native
`NSSegmentedControl` (look to be matched), or make each section's rows lazy like Keybindings.
