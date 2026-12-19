# Data visual language (Health and Bots)

Date: 2026-12-19. Status: contract. Both the Health redesign and the Bots redesign follow it.
Code: `apple/Packages/FondationKit/Sources/FondationKit/DataVisuals/` (one file per component,
`#Preview` in each, logic tested in `Tests/FondationKitTests/DataVisualsTests.swift`).

The goal is a top-tier data app look: rich, solid, calm. Data screens do not use Liquid Glass,
blur or translucency. System controls (navigation bar, segmented pickers, toolbar buttons) stay
native, so they keep their system look; the content we draw is solid.

## 1. What we learned from the references

Research notes, kept short. Values marked "measured" come from official documentation; the others
are from write-ups and screenshots and are treated as direction, not as numbers to copy.

**Apple Health (summary, highlights, metric detail).**
- Grouped layout: the page is the grouped background, cards are one level up, nested content one more
  level up (HIG Color, measured).
- Card header: symbol and title in the category colour, timestamp and chevron right aligned in
  secondary text. Below: a large rounded number, the unit smaller in secondary text.
- Highlights: one plain sentence above a small chart that proves it (for example two bars, this
  period against the usual one). Card charts have no grid and no labels; they preview the full chart,
  which keeps the same type, colour and marks (WWDC22 "Design an effective chart").
- Metric detail: D / W / M / 6M / Y picker, big number with its range, chart with a trailing y axis,
  bars from zero for totals and a zoomed band for measures (heart rate), whole plot is the scrub
  target, a "Show all data" list, an about text.
- Comparisons remove colour from the rest of the chart rather than adding colours.
- Activity rings are a system design: never reuse their look (red, green, cyan trio on black,
  overlapping laps) for other data (HIG Activity rings).

**Bevel (recovery, strain, sleep).**
- One hue per score, identical on the card, the detail and widgets; the score is always also a
  number. Dials and rings with the score centred in a bold rounded font. Editable home cards.
  Dark first, but a light theme exists.

**Flighty (dense live cards, timeline).**
- "One line per item", like a departure board: key information front and centre, boringly obvious.
- Tabular digits on every changing number, numeric content transitions, small uppercase status
  labels, capsule status badges, a progress track with dots at each end and the current position.
- Status colours carry meaning (on time, delayed, cancelled) and always come with words.

**Claude apps (calm, warm).**
- Restraint: few colours, generous padding (24 to 32 on cards), hairline borders (6 to 12 % ink),
  shadows barely there, serif display type at light weights, 4 pt base, 12 pt card radius on the web.
- Motion: 150 ms hover, 240 ms standard, 360 ms entrance; with Reduce Motion keep opacity changes only.

**Accessibility (official).**
- Text 4.5:1 (3:1 at 18 pt or bold 14 pt and up). Chart marks 3:1 against their background
  (WCAG 1.4.11). Never colour alone: add shape, an arrow, or words.
- Swift Charts: audio graphs by default, customise with `accessibilityChartDescriptor`; card charts
  hide from VoiceOver and the card carries one summary label. Labels in words ("June 6, 60 minutes").

## 2. Surfaces

- **Layers, not blur.** Page (grouped background) < card < inset well. Each layer is a solid fill.
  - iOS: page `#F2F2F7` light / `#000000` dark, card `#FFFFFF` / `#1C1C1E`, inset `#F2F2F7` / `#2C2C2E`.
  - Mac: page `#F5F5F7` light / `#141415` dark, card `#FFFFFF` / `#1C1C1E`.
  - Other themes (Atelier, Mono) derive page and card from their palette (`DataSurface`).
- **Hairline:** every card has a 0.5 pt border, black 7 % light, white 8 % dark. No drop shadow.
- **Radius:** card 16 pt on iOS, 12 pt on Mac (`DataMetrics.cardRadius`), continuous corners.
  Inset wells 10 pt. Capsules for pills and bars.
- **Padding:** 16 pt inside cards, 12 pt between cards, 16 pt page margin on iOS, 28 pt on Mac.
  28 pt between sections. All on the 4 pt grid.
- **Tappable cards:** the whole card is the target; pressed = 6 % ink overlay and 0.985 scale (no
  scale with Reduce Motion); Mac hover = 2.5 % ink overlay. A chevron in the header says it opens.

## 3. Colour

- **One hue per category**, fixed everywhere it appears (card header, chart, ring, detail, widget):

  | Health category | Hue | Bots use (suggested) |
  |---|---|---|
  | Activity | orange | runs, throughput |
  | Heart | red | failures, errors |
  | Sleep | purple | idle, quiet hours |
  | Body | blue | cost, budget |
  | Mindfulness | mint | success, healthy |
  | Workouts | green | completed work |
  | Respiratory / other | teal | messages, channels |
  | Neutral | graphite | the usual level, comparison baselines |
  | Brand | accent (user accent, Indigo by default) | the bot itself, primary actions |

- Each hue has four steps (`DataHue`), chosen per mode, never flipped:
  `mark` (bars, lines, ring strokes, 3:1 on the card), `ink` (text and icons in the hue, 4.5:1),
  `wash` (12 % light / 20 % dark fill behind an icon), `track` (empty part of a ring or bar).
- **Amber is not a data hue.** `#9C5B00` / `#E0A030` means "Needs you" only (FStatus).
- **Gradients:** only along a ring or arc stroke (a slightly deeper start into the mark) and as a
  fade under a line chart (mark at 22 to 30 % to clear). Never on card backgrounds.
- **Text:** primary `#1C1C1E` / `#F5F5F7`; secondary `#6C6C70` / `#98989F` (4.5:1 on card and page);
  tertiary `#A1A1A6` / `#6E6E73` for chevrons and decoration only, never for text that must be read.
- **Deltas** are secondary ink with an arrow and a signed percent. Green and red for "good" and "bad"
  are not used for deltas (a lower resting heart rate is good, a lower step count is not); the
  optional tint uses the category ink.

## 4. Typography

- **Numbers:** SF Pro Rounded, tabular digits (`DataType.hero`, `.number`, `.smallNumber`). Units
  follow the number in rounded semibold, smaller and secondary ("8,412 steps", "7 h 32 min").
- **Words:** SF Pro. Card titles subheadline semibold in the category ink. Highlight sentences
  title3 semibold. Section titles title3 bold. Captions footnote.
- **Page titles:** the system large title on iOS (navigation bar), 28 pt bold on Mac. Serif only
  under the warm theme with its serif option on (`DataType.pageTitle`): it is that theme's identity.
- All roles are built on text styles, so they follow Dynamic Type. Layouts switch to one column at
  accessibility sizes. Numbers may shrink to 70 % before truncating.
- Sentence case everywhere. Small uppercase labels only for dense status chips (Flighty style).

## 5. Data visuals

- **Ring gauge** (`RingGauge`): one ring, or up to three concentric rings with a gap, track always
  visible, round caps, a ring never laps past full (the number says "112%"). Hues from `DataHue`,
  never the system activity trio. Centre holds a number or a symbol.
- **Progress arc** (`ProgressArc`): a 270 degree dial for a score or a share of a budget, with optional
  threshold ticks.
- **Trend chart** (`TrendChart`, Swift Charts): bars for totals and counts (from zero), a line with
  a soft fill for measures (zoomed band, optional low...high band behind the line). Dashed average
  line labelled "Avg ...", dotted goal line in the hue labelled "Goal ...", latest point dotted,
  scrubbing dims the other bars to 40 % and shows a callout (date, value). Trailing y axis, 4 ticks,
  compact numbers; x axis labels in secondary ink. `compact: true` drops axes for cards.
- **Sparkline** (`Sparkline`): word-sized line or bars, last value dotted, no axes, hidden from
  VoiceOver (the row carries the numbers).
- **Timeline** (`TimelineRow`, `DayTimeline`): Flighty-style rows (tabular time, dot on a rail in the
  event hue, title, detail, trailing value) and a horizontal band of a night or a day with spans in
  lanes and hour ticks.
- **Highlight** (`HighlightCard`): header in the category hue, one sentence in plain words
  ("You slept 40 min more than usual this week."), then proof: two bars (this period in the hue,
  usual in graphite) or a sparkline. Sentences compare to the person's own usual level, never to a
  population, and never give medical advice.
- **Metric tile** (`MetricTile`): label, counting number, unit, delta against usual or a caption.
- **Section header** (`SectionHeader`): title, optional subtitle, optional trailing action.
- **Accessibility:** every chart has an audio graph (`accessibilityChartDescriptor`) or, in a card,
  one combined label with the value and the change in words ("12 percent higher than usual").
  Rings and arcs say "Steps, 84 percent of goal". Identity never rests on colour alone.

## 6. Motion

- Numbers count up from zero on first appear (0.8 s ease out, `DataMotion.count`).
- Rings, arcs and comparison bars fill on appear (spring 0.9 s, damping 0.86, `DataMotion.fill`).
- Range and selection changes: snappy 0.28 s (`DataMotion.change`); numbers interpolate.
- Card press: snappy 0.14 s.
- **Reduce Motion:** every appear animation is skipped and the final value shows at once; no scale
  on press; the skeleton shimmer stops. Numeric content transitions may stay (they are a crossfade).
- **Stills** (ImageRenderer captures) set `\.dataStill` and draw final values.

## 7. Density

- iPhone: one column of full-width cards, plus two-column grids for small tiles (rings, metric
  tiles). Mac: an adaptive grid (minimum 280 pt per card), content capped at 1040 pt and centred.
- A summary screen shows, in order: today at a glance (rings or hero tiles), highlights (2 to 4),
  then trends by category. Detail screens: picker, headline, chart, stats grid, extra breakdowns,
  about text, data list.
- One idea per card. A card holds one number, one chart and at most one line of context.

## 8. States

- **Empty:** the card or screen keeps its place; a symbol in the hue's wash, a title, one sentence,
  one action (`DataEmptyState`). Never a blank chart with axes.
- **Loading:** skeleton blocks the size of the content inside the same card (`DataSkeleton`), slow
  shimmer, static with Reduce Motion. First load only; refreshes keep the old data on screen.
- **Error:** a quiet card with a triangle, the cause in plain words, and Retry (`DataErrorState`).
  Never a red screen; never hide data that is still valid.
- **Sparse data:** draw the points there are; say "Only 2 readings in this range" under the chart.

## 9. Do and do not

- Do keep system controls native. Do not put glass, blur or materials behind data.
- Do use one hue per category. Do not colour text with a mark step, or use amber for data.
- Do show the number with every ring, bar and colour. Do not rely on colour alone.
- Do not copy any other product's names, icons, illustrations or exact layouts.
