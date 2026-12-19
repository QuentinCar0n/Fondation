# Health redesign: review rounds

Contract: `docs/design/2026-12-19-data-visual-language.md`. Screenshots:
`design/e2e/2026-12-19-health-redesign/round-N/`.

Two capture paths:
- **Stills** (`FD_HEALTH_RENDER=<dir> swift test --filter HealthRenderTests`): every screen, phone and
  Mac widths, light and dark, sample data. ImageRenderer draws system controls (segmented picker,
  switches, borderless buttons) as a yellow placeholder and macOS ignores Dynamic Type, so stills
  check layout, colour, type and charts, not controls or text scaling.
- **Simulator and Mac app**: the real controls, the navigation bar and Dynamic Type, under the shared
  E2E lock.

## Round 1 (stills, 2026-12-19)

Compared point by point with the contract.

| Area | Gap | Fix |
|---|---|---|
| Colour | Today rings: steps and exercise are both Activity, so two orange rings side by side. | Rings are one category each: steps, sleep, mindful minutes (exercise when there is no mindfulness data). |
| Type | Today legend read "12,947 steps / 10,000": the unit sat in the middle. | Number, then "/ 10,000 steps". |
| Type | Sentences wrapped inside a duration ("7 h" on one line, "27 min" on the next). | No-break spaces inside every sleep duration and highlight duration. |
| Colour | Sleep goal label "8 h 0 min". | Whole hours print as "8 h". |
| Charts | Dimmed bars in dark mode read muddy brown at 40 %; avg and goal labels collided with bars. | Dimmed bars 50 % (dark) / 42 % (light); avg and goal labels on a card-coloured capsule. |
| Charts | Sparkline lines were jagged polylines. | Smooth midpoint curves (no overshoot past the data). |
| Surfaces | Mac Accounts: switches sat right after the label instead of the trailing edge. | Label stretches, switch on the trailing edge. |
| Density | Agent reads were a plain list. | A timeline (time, dot in accent or red for refused, what was read). |
| Dynamic Type | Metric cards keep the sparkline beside the number at accessibility sizes. | Chart moves under the number at accessibility sizes. |

Not a gap: system controls show as placeholders in stills (checked on device in the next rounds).

## Round 2 (stills, 2026-12-19)

Stills: `round-2/stills/` (before) and `round-2/stills/after-*` (home and sleep after the fixes).

| Area | Gap | Fix |
|---|---|---|
| Charts | Line sparklines (heart rate, weight) looked like seismographs: 30 noisy points stretched to full height, so a 1 kg wobble looked dramatic. | 14 points, like the bars, and a line spans at least 20 % of its level, so small changes read small. |
| Colour | Past bars in dark sparklines read brown, not orange. | Past bars at 78 % (dark) / 55 % (light); today stays full. |
| Type | "0% vs usual" read like missing data. | A flat change says "Same as usual". |
| Type | Sleep stage rows printed "0 h 22 min". | Under an hour prints "22 min". |
| Density | Sleep chart card kept 30 pt of empty space above its legend (room meant for the scrub callout, which sleep places under the legend). | 4 pt for sleep. |
| Charts | Goal label on the sleep chart sat on a half transparent capsule over the last bar, giving a muddy block. | Opaque card-coloured capsule. |
| Surfaces | Mac: the Today card was half empty (rings plus a narrow legend on a 1000 pt card). | The three goals sit in a row when the width allows. |
| Surfaces | Mac: highlights in three columns left the fourth card alone on its row. | Two columns (minimum 420 pt), so four highlights make a 2 x 2 block. |

Known, kept: the goal label still covers the top 10 pt of the last sleep bar; moving it outside the plot is for round 3.

## Round 3 (iPhone simulator, 2026-12-19)

Captures: `round-3/ios-*` (Health home in dark, light and accessibility extra large in both
schemes; Steps and Sleep details in light). Launch: `-FONDATION_SCREEN health -FONDATION_HEALTH_DEMO 1`,
light mode through the app's own setting (`-fondation.mobile.colorScheme light`; the phone app is dark by
default and ignores the system appearance).

Confirmed on device: the D/W/M/6M/Y picker and the Home/Chats/Records/Accounts picker render as real
segmented controls; the system navigation bar takes over the title on scroll; the floating tab bar
clears the last card; VoiceOver reads the rings as one element ("Steps, 129 percent of goal. Sleep,
105 percent ...") and each goal row as one button.

| Area | Gap | Fix |
|---|---|---|
| Dynamic Type | Card titles truncated at accessibility sizes ("Resting Hear..."), and the Today date read "Saturday,...". | Titles wrap up to three lines; the timestamp moves under the title. |
| Dynamic Type | Highlight values split across lines ("7 h 28" / "min", "2" / "sessions") with the label pushed right. | At accessibility sizes the label goes under the value. |
| Charts | Sleep goal label covered the top of the last bar (known from round 2). | The label sits in the axis gutter as "Goal" at the line's height. |

Not done on device this round: Records and Accounts (the back navigation missed between captures);
both were checked as stills in rounds 1 and 2.

## Round 4 (Mac app renderer, 2026-12-19)

Captures: `round-4-mac/` (the Mac app's own `FONDATION_RENDER_HEALTH` pass: Home, empty Home, opt-in,
Accounts, Steps, Sleep, Resting heart rate and Weight details, the sidebar row, light and dark) and
`round-4-mac/after/` (Accounts after the fix). Pages sit on the layered page / card backgrounds
(#141415 / #1C1C1E in dark) and follow the user's accent.

| Area | Gap | Fix |
|---|---|---|
| Density | Mac Accounts: the agent read timeline rows drifted about 80 pt apart; the rail line stretched each row to the card's spare height. | Timeline rows keep their own height. |

Checked, no gap: Home (two-column highlights, metric grid by category, Today goals in a row), the
empty state with its two-step explainer, the opt-in page, the sleep month chart with the goal label in
the gutter, the stage breakdown.
