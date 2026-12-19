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

# Wave 2

The owner reviewed Today and listed what still felt dead or wrong, then asked for the screens the
first wave left in the old look. Scenario: `scripts/e2e-user/scenarios/J2.yaml`, seeded by
`scripts/e2e-user/fixtures/bots-demo.sh` (six past days of finished work, nine journal actions).
Shots: `design/e2e/2026-12-19-bots-redesign-2/round-N/shots/`.

## Decisions

- **Today hero.** One number (things done today) in a ring. The ring fills against the goal, the
  larger of a usual day and what is done plus what is planned, so a full ring always means the
  goal was reached. A faint tick marks the usual day. A sentence says how the day goes ("Busier
  than usual", "On pace", "All done"). Secondary facts appear only when they say something; all
  zeros collapse to "Nothing waiting".
- **Usual day.** The daemon's Today feed now carries seven days of finished turns (`history`). A
  usual day is the mean once three days had work; before that the card does not pretend.
- **Work done.** A 7 day chart with an axis and an average line once three days had work, else a
  24 hour chart once three hours had work, else a sentence and a small sparkline.
- **Timeline titles.** The slash command is stripped; the source says Scheduled, You, the channel,
  On its own, or nothing.
- **Times** follow the user's 12 or 24 hour setting everywhere (`Date.FormatStyle` with the locale).
- **Tabs.** One solid segmented control (`BotSegmentedTabs`) on iPhone, iPad and Mac, also used for
  the engine choice.
- **Settings.** Grouped solid cards, a coloured rounded-square glyph per row (Apple Health
  settings), a footer under each section. The Mac sheet shows the name as text until clicked.
- **Journal.** Actions in words ("Read window", "List apps"), app names instead of bundle ids,
  minutes not seconds, an orange symbol tile when an action has no capture.
- **Bot cards** lose the tinted top band: on dark tints it read as a broken border.

## Round 1

Shots `round-1/`. Found and fixed:

1. iPhone bot page still showed the native picker (the phone route builds its own header). Fixed.
2. 12 hour times ("12:31 AM") wrapped in the Today timeline. Fixed with `BotTimelineRow`.
3. Journal rows showed `read_window`, `com.apple.Notes`, seconds and empty grey thumbnails. Fixed.
4. Dark tab thumb looked darker than its track. Fixed with a lighter solid thumb.
5. Mac shots of settings pages all showed the first page: the launch opens the bot twice and the
   page applied only to the first sheet. Fixed.
6. Mac settings sheet opened with the name selected. Fixed.
7. Mac shots ran with every bot stopped (the issue step came first). The scenario now resumes.
8. Settings > Bots on Mac needs advanced mode; the scenario turns it on for that shot only.
9. Channels: section "Telegram" over a row "Telegram". The switch now reads "Use Telegram".
10. Engine choice used the native segmented picker. Now the shared control.
11. Accessibility size: the Today fact icon ran into its value; the Work done caption truncated
    the title. Fixed.

Reviewed and kept: hero "Busier than usual" with the ring full and the usual tick, "3 on a usual
day", "Nothing waiting", the 7 day chart with Avg, clean titles with "You", the Journal summary
(Actions 9, Asked you 5, Went wrong 2, Typical 650ms), settings glyphs and footers, New bot cards,
issue card.

Left for DataVisuals (not changed here, Bots copies instead): `TimelineRow` needs a wider time
column for 12 hour clocks; `DataCard` header truncates its title at accessibility sizes when it
has a timestamp; the "Avg" label of `TrendChart` can sit on a bar.

## Round 2

Shots `round-2/`. Round 1 fixes confirmed: Mac settings pages open on their page, the name is
text, the Mac shots run with bots resumed, Settings > Bots shows in advanced mode, the Journal
reads in words with symbol tiles, the bot cards have no band, the engine choice uses the shared
control. Found and fixed:

1. Today said "3 on a usual day" while the week chart said "Avg 4 things": the usual day took the
   seven days before today, the chart six days and today. The usual day now takes the same six
   days the chart shows, rounded to a whole thing like the chart's label.
2. At accessibility sizes the four tabs truncated to "Ch...", "To...". Labels stop growing at
   xxLarge, as the system segmented control does, and a long press shows them large.
3. Settings > Bots on Mac listed `com.agilebits.onepassword7` and `com.bitwarden.desktop`: apps
   that are not installed now get a readable name too.
4. The Bots list said "1 working" while the only busy bot was waiting on an approval (its card
   says "Needs you"). The count line now says "1 needs you".

Reviewed and kept: the Journal activity bars alternate bar and dash because the demo actions fall
in every other bucket (honest data). The Mac Channels page keeps the system settings look of the
Mac sheet, the same as every other Mac settings page.

## Round 3

Shots `round-3/`. Round 2 fixes confirmed: Today reads "A usual day's work, done" with "4 on a
usual day" next to the chart's "Avg 4 things"; the tabs keep whole words at accessibility sizes;
Settings > Bots names 1Password 7 and Bitwarden. One gap left:

1. The Bots list still said "1 working": Ops' turn runs while its approval waits, so the daemon
   status is working. The count line now uses the same status words as the cards.

No other meaningful gap on iPhone (light, dark, large text) or Mac (light, dark).

## Round 4

Shots `round-4/` (J2, J1 and G3 in one run). J2 and J1 pass; the round 3 count fix shows "Needs
you". G3 failed on Chats: the "Your bots" cards kept their emoji badge, count and "done today" as
separate texts in the accessibility tree, so the audit checked contrast on an emoji and clipping
on cards scrolled off the strip. Each bot card is now one element ("Scout, Sleeping, 4 things
done today").

## Round 5

Shots `round-5/`. J2 and J1 pass. G3 still failed on Chats in that run only because J1 and J2 had
left five bots (two cards scrolled off screen) and a pending approval (the bell badge); the
scenarios run in name order in the nightly, so G3 comes first there. G3 alone (`round-5-g3/`):
Chats light and dark have no issue. It fails on the thread screen (contrast of code blocks and
the model chip), outside the Bots screens, left to the thread owner.

No meaningful gap left on the Bots screens. Shots of the final state: `round-5/shots/`.
