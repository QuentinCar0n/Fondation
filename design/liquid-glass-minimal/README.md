# Liquid Glass, minimal Health (2026-12-16)

The iPhone Health page now uses the system navigation chrome (Liquid Glass back button, large
title, glass "..." menu, interactive swipe back) and a quieter layout. The rest of the app was
audited for custom back buttons.

## Health (FondationKit/Health, shared by iPhone, iPad and Mac)

- **Navigation (iPhone, iPad)**: Health is no longer a full screen cover with a hand-made header.
  It is a route of the Chats stack (`MobileScreensRoute.health`), pushed by the heart button of
  the chats list. The page sets `navigationTitle("Health")` with the large title, and the "..."
  is a `Menu` toolbar item, so the back button, the swipe back and the glass are the system's.
  A metric page is pushed on the same stack (`navigationDestination(item:)`) with its own large
  title. A chat started from Health is pushed on top: back returns to Health.
- **Tabs**: Home, Chats, Records, Accounts are a native segmented `Picker` (glass on iOS 26 and
  macOS 26). The metric range (1W, 1M, 6M, 1Y) is a segmented `Picker` too.
- **Buttons**: one primary action per screen in `.glassProminent` (Sync now, Turn on Health, Ask
  about this), secondary actions in `.glass` (Sync now in Accounts, Go to Home, Delete data,
  Turn off Health), bordered styles before 26.
- **Empty Home**: icon, one-line title, one sentence, Sync now. No card, gradient, numbered badges
  or animated diagram.
- **Cards**: one surface (`healthSurface`, 12 pt radius, quiet fill, no border). Prompt cards are
  monochrome (muted symbol, no colored tile, no arrow). Section headers, records, agent access
  and category rows lost their per-metric colors; the charts keep them (they carry data).
- **Setup (Health off)**: title in the navigation bar on iPhone, the three promises as rows of
  one card, categories as plain rows with a check, All/None as text buttons, a plain note, then
  Turn on Health. "How sync works" shows two plain rows.
- **Mac**: keeps its own header (title, "..." menu, back link on a metric page), and gets the same
  segmented tabs, surfaces and glass buttons. Stills in `after/mac/` (rendered off screen from
  FondationKit, the app itself was not launched).

## Audit of pushed screens (FondationMobile)

| Screen | Before | After |
|---|---|---|
| Health | custom chevron, custom "..." circle, swipe back impossible (full screen cover) | system glass back and menu, swipe back |
| Review changes (`MobileScreensReview`) | back button hidden, custom chevron, swipe back did not work | system back, swipe back |
| Terminal (`MobileScreensTerminal`) | back button hidden, custom chevron, swipe back did not work | system back, swipe back |
| Settings, General and other settings pages | system | unchanged |
| Environments (incl. Mac section), Bots, Widgets, Account, Archive | system | unchanged |

Left as is on purpose: the task and settings editors hide the back button only while there are
unsaved changes (they ask before leaving); the browser and MCP app screens are full-bleed and draw
their own web controls; the Photos and zip viewers are in-sheet panels, not stack pushes; the
chat thread toolbar and the launch New chat screen were not touched.

## Captures

`before/` (build of the tree before this change) and `after/`, iPhone simulator, dark, against a
throwaway daemon (temporary data dir, replay provider, port 47931):

- `health-setup`, `health-home-empty`, `health-chats`, `health-records`, `health-accounts`
- after only: `health-home-data`, `health-home-data-scrolled`, `health-detail-steps`,
  `swipe-1-back-to-health`, `swipe-2-back-to-list`, `swipe-back-health.mp4`, `health-setup-bottom`
- `settings-root`, `settings-general`, `screen-environments`, `screen-bots`, `screen-review`,
  `screen-terminal`, and `*-after-swipe` (an edge swipe from x = 1): after, every one is back on
  the previous screen; before, Review and Terminal stay put.
