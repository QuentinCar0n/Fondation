# Bots redesign: review log

Date: 2026-12-19. Follows `docs/design/2026-12-19-data-visual-language.md` (cited as **L**, with its
section numbers). Shots: `design/e2e/2026-12-19-bots-redesign/round-N/shots/`, produced by the bench
scenario `scripts/e2e-user/scenarios/J1.yaml` (three bots on the bench daemon: Scout did four tasks,
Ops waits for an approval, Atlas is paused), iPhone in light, dark and accessibility-extra-large,
Mac in light and dark.

## Design decisions

- **A bot is a living thing with a daily rhythm.** Today opens on one sentence ("All clear" or
  "2 things need you, waiting for your OK for 12 min"), then the day at a glance, highlights and a
  timeline, then the lists that ask for action.
- **Glance card** (`BotGlanceCard`): one ring of the day's work (green, done against everything
  touched today; a second blue ring for the spend against the daily cap on a native bot), the count
  in the centre, then four facts: Needs you, Now, Next run, Spend (native) or Queue (provider).
- **Hues for bots** (L3): green = work done, orange = activity per hour and the timeline, teal = the
  bot spoke first, purple = quiet checks, blue = spend, graphite = what comes next. Amber is never a
  chart mark: it stays the "Needs you" word, dot and ring (FStatus).
- **Highlights** (`BotHighlights`): sentences from `BotDayDigest.highlightItems` ("Did 4 things
  today", "Busiest around 10:00", "Used 90% of today's spend cap") with their proof (hour bars, a
  spend against cap comparison). The waiting fact is the amber banner, not a highlight card.
- **Timeline** (`BotDayTimelineCard`): Flighty-style rows (tabular time, dot on a rail in the event
  hue), a "Now" mark in the accent, then the next runs. The card opens the conversation, which keeps
  the old "Done today" rows' action reachable.
- **Bots as cards** (`BotSummaryCard`): the face, name, status word, the last 12 hours as bars and
  "N done today"; a 3 pt band of the bot's own tint along the top edge gives each bot its colour
  without tinting the card.
- **Journal** (`BotJournalSummaryCard`): actions, asked you, went wrong, typical duration and the
  activity bars above the actions, which sit on one solid card.
- **Accent, not pink.** The fixed proactive pink left the primary buttons and sparkles: they follow
  the user's accent (Indigo by default), as the design system asks.

## Shared pieces

All in FondationKit, outside `DataVisuals/` (not edited): `BotDayDigest.swift` (pure, tested),
`BotDayViews.swift` (glance, stat, highlights, needs-you banner, timeline, summary card),
`BotJournalVisuals.swift` (journal summary). No change to DataVisuals was needed.

`BotActivityBars` (in `BotDayViews.swift`) wraps `Sparkline` so an hour range with no activity
draws a flat track instead of full bars. The bench gained `scripts/e2e-user/tools/wincap.swift`,
which captures the Mac test app's window by its process path (the bench's own Mac capture gave
blank 500x500 frames).

## Round 1 (invalid)

The bench reused an old build: it reads `os.tmpdir()/fd-e2e-build`, which outside the sandbox is
under `/var/folders`, not `/tmp`. The Mac shots were blank frames. One real finding survived:

1. **Needs you disagreed with itself.** Ops showed "Needs you" under its name, while Today said
   "All clear". The provider's own approval lives in the thread, not in the bot's feed.
   Fix: `BotDayDigest(waitingElsewhere:)` counts the open cards of the bot's thread; Today shows an
   "An action waits in the chat" row with an Open button (iOS and Mac).

## Round 2

Shots: iOS light, dark, accessibility-extra-large; Mac light and dark (wincap).

1. **Strip and list said "0 done today" for a bot that did four things** (L1, data must be true).
   The proactive poller skipped its first pass when the app was not connected yet, then waited a
   full minute. Fix: while not connected it looks again every 2 s.
2. **Empty hours drew full bars** (L5, a mark must mean something). `Sparkline` scales a flat
   series to full height. Fix: `BotActivityBars` draws a flat track when every hour is zero.
3. **The tint band ran past the card corners** (L4, solid layers). The 3 pt shape could not hold a
   16 pt corner radius. Fix: a plain band clipped by the card shape.
4. **Two highlight cards showed the same chart** ("Work done" and "Activity", one active hour).
   Fix: "Busiest around" appears only when the work spread over two hours or more, and draws no
   chart (the bars sit on "Work done").
5. **Accessibility size: the "Updated" stamp was cut to "Update..." and "done" ran over the ring**
   (L8). Fix: no stamp at accessibility sizes, a 148 pt ring, the ring centre capped at xxxLarge.
6. **iOS Today mixed two card widths and radii**: the data cards had a double margin; the proactive
   card and "Coming up" were list cells with the system radius. Fix: no extra row inset; the
   proactive card and "Coming up" are solid data cards (same 16 pt radius), rows inside with
   hairlines. "Needs you" stays list rows to keep the swipe actions.
7. Mac Today and Journal: no meaningful gap. The Journal is empty on the bench (replay bots do not
   use the computer), so the summary card is checked only in code and tests.

## Round 3

The round 2 fixes hold: the strip and list show the real counts (Scout 4, Ops 1, Atlas 0), quiet
hours draw a flat track, the Today cards share one width and radius, and the accessibility glance
card fits (ring 148 pt, no cut stamp).

1. **Bots list (iPhone): square corners showed behind each card.** The zoom transition source
   painted a square card fill. Fix: it uses the card radius, as the strip already did.
2. **Strip at accessibility sizes: "Needs you" was cut.** Fix: the status wraps to two lines at
   accessibility sizes.
3. **New bot sheet: the proactive mark was still the fixed pink.** Fix: the accent (iOS and Mac).
4. Mac Today, Journal and Settings: no meaningful gap.

## Round 4

The round 3 fixes hold: no square corners behind the list cards, the proactive mark follows the
accent, the strip status wraps at accessibility sizes (the second card is cut only by the screen
edge of the horizontal strip). Mac Today, Journal and Settings unchanged and clean.
No meaningful gap left: the review stops here.

Final shots: `design/e2e/2026-12-19-bots-redesign/round-4/shots/`.
