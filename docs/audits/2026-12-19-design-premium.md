# Fondation: premium visual audit, Mac and iOS (2026-12-19)

Goal set by the maintainer: a design system that is "cohérent et luxueux". This audit judges the look and feel of the Mac and iOS apps the way a premium studio would (reference bar: Things 3, Linear, Arc, Apple's own apps). Read-only: no code changed, no simulator booted.

Out of scope here, covered by the parallel audits: the token inventory (`2026-12-19-design-system-tokens.md`) and the component inventory (`2026-12-19-design-system-components.md`). Structure, vocabulary and flows are in [`2026-12-18-design-review.md`](2026-12-18-design-review.md). This document stays on visual quality and sends inventory work to those reports.

Guidance applied: the `apple-design`, `swiftui-design-principles` and `mobile-native` skills (the last one is web-only, so only its platform principles apply).

## 0. Evidence and its gaps

Real renders used:
- iPhone, light and dark: [`2026-12-19-contrast/shots/`](../../design/e2e/2026-12-19-contrast/shots/) (home, chats, thread, approval).
- iPhone and Mac flows: [`2026-12-18-final-proof/shots/`](../../design/e2e/2026-12-18-final-proof/shots/), [`2026-12-18-nightly/shots/`](../../design/e2e/2026-12-18-nightly/shots/), [`2026-12-19-c5/final-3/shots/`](../../design/e2e/2026-12-19-c5/final-3/shots/).
- Frames of the proof video `~/Desktop/fondation-preuve-2026-12-18.mp4` (Mac and iPhone side by side, frames at 3 s, 12 s, 66 s and a tile every 8 s).
- SwiftUI source of each screen.

The bench itself cannot prove a visual change today:
- 21 of 23 `mac-*.png` shots in the nightly run, and most Mac shots in the final proof, are 500 x 500 blank white files (5,365 bytes). Example: [`mac-C1-done.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-C1-done.png).
- Every `ios-ref-*` shot (approval, running, plan, question, error, markdown) shows the sign-in screen, not the state it is named after. The `-light-` files render dark. Example: [`ios-ref-approval-light-large.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-ref-approval-light-large.png).
- There is no Mac light-mode shot at all.

Capture code: `scripts/e2e-user/run.mjs:677-697`. Fixing this is change P0-6 below, because every other change needs it for proof.

## 1. Verdict

Fondation has the bones of a premium product: a real motion vocabulary (`FMotion`, `Motion.swift:10-22`), a semantic haptics vocabulary (`Haptics.swift:30-43`), AA contrast in both schemes since `d0e3cc60`, Liquid Glass on iOS chrome, a calm iPhone home, and concentric radii already worked out (`MobileType.swift:24-29`). What keeps it from feeling luxurious is **dispersion**. Each screen was built well on its own, with its own sizes, accent and button. Seen together they read as several products. Owning *one* accent, *one* type scale, *one* primary button and *one* status signal per state would do more for the feel than any new visual idea.

Measured dispersion (literal values in source):

| | iOS app | Mac app | FondationKit |
|---|---|---|---|
| Distinct `.system(size:)` values | 17 | 28 (8.5, 9.5, 11.5, 12.5, 13.5...) | 27 |
| Literal `.system(size:)` calls | 212 (+1,571 `.scaled`) | 1,349 vs ~107 `FStyle.*` font tokens | n/a |
| Distinct corner radii | 20 (`MSRadius` used 23 times, literals 249) | 15 | 18 |
| Ad hoc animation curves (all targets) | 206 literal curves vs 128 `FMotion`/`MobileMotion` uses | | |
| Button styles | 931 `.buttonStyle(.plain)` with local styling, 47 `.borderedProminent`, 14 custom press styles | | |

## 2. Findings that break coherence

Each finding names the screen, the evidence and the code. Tags give the axis.

**C1. Five accents where there should be one.** *(color restraint)*
The default theme's accent is Indigo (`AccentPalette.swift:37`, dark `#8EA5FD`). But:
- The plan card's approve button is hard-coded terracotta, and its labels are hard-coded French in an English UI: `SharedViews.swift:1299-1306`. Render: [`mac-ref-plan.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-ref-plan.png) (orange "Approuver et exécuter" next to an indigo "Réviser").
- Mac onboarding primaries use the old default blue `0x356AF4`: `WelcomeView.swift:980-981`. Render: [`mac-A1-empty.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-A1-empty.png) ("Choose folder…", "Start").
- iOS "Pair now" is system blue: `QRScannerView.swift:69-81`. Render: [`ios-A3-truncated.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-A3-truncated.png).
- iOS has a second indigo, `MStyle.indigo #A3B3FF` (`MobileColors.swift:69`), next to `MStyle.primary` (`:38`). It also has `sky` for Working (`:67`). Swipe actions add system indigo, blue and teal (`MobileChatsList.swift:1911-1919`).

The result: on [`ios-G3-chats-dark.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G3-chats-dark.png), "New bot", "Working 1m" and the selected tab are three different blues.

**C2. The primary button has six faces.** *(components, hierarchy)*
- Monochrome capsule: "Allow", "Sign in to Fondation Connect".
- Pale indigo with white text: "Retry now".
- Dark indigo tint: "Add environment".
- System blue: "Pair now".
- Terracotta: plan approval.
- Tiny periwinkle chip: Mac "Retry".

Compare [`ios-G2-dark.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G2-dark.png), [`ios-A2-approval-code.png`](../../design/e2e/2026-12-19-contrast/shots/ios-A2-approval-code.png) and [`mac-ref-error.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-ref-error.png). The approval card's monochrome capsule is the best of these and should become the rule.

**C3. One state, two signals.** *(density, calm)*
- The iOS approval card is followed by a bottom pill "Needs your OK · git push origin main" that repeats it: [`ios-G2-light.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G2-light.png). Code: `MobileTurnActivityLive.swift:65`, `MobileThreadStatusLine.swift`.
- The Mac inline error row offers Retry, and the "Failed · The agent couldn't respond · Retry" pill under it offers Retry again: [`mac-ref-error.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-ref-error.png). Code: `TimelineFailureRow.swift:318-322`, `ThreadStatusStrip.swift:66`.

**C4. The status strip ignores the theme.** *(color, parity)*
It uses `Color(white: 0.15 / 0.96)` and `Color.primary.opacity`, at `ThreadStatusStrip.swift:77-78`, and system `.red` at `:92`. With the Claude or Codex theme, it is the one surface that keeps the default greys.

**C5. Same model, two names.** *(Mac and iOS coherence)*
iOS shows "Replay V1 (Local)" and Mac shows "Replay v1 (Local)": [`f66` video frame](#0-evidence-and-its-gaps), [`ios-G2-dark.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G2-dark.png), [`mac-ref-plan.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-ref-plan.png). iOS capitalizes each word itself at `MobileComposerViews.swift:207-218` (and again at `MobileShell.swift:876-881`). Mac uses `ComposerSendTarget.displayModel`.

**C6. Message actions in a different order on each platform.** *(coherence)*
- iOS: copy, share, branch, speaker, time.
- Mac: copy, speaker, branch, reply, time.

Renders: [`ios-A5-first-thread.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-A5-first-thread.png) and [`mac-ref-plan.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-ref-plan.png).

**C7. Two neutral families and two materials side by side on Mac.** *(materials, color)*
- `FondationPalette` is a warm "Anthropic-inspired" paper ramp (`Theme.swift:3-55`, `#0D0D0C`, `#FAF9F5`). The default tokens are cool and use pure `#000000` (`FondationTheme.swift:97-103`).
- The Mac sidebar is behind-window vibrancy (`FondationMacApp.swift:6-15`), right next to a flat pure-black canvas. The sidebar therefore changes color with the wallpaper: mid grey in [`mac-ref-plan.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-ref-plan.png), near black in the proof video.

The brand canvas is not stable.

**C8. Mac selection is said three times, iOS never.** *(restraint)*
The open chat gets an accent fill, a 45 % accent stroke and a 3 pt accent bar, at `FondationMacApp.swift:1642-1652`. Render: [`mac-ref-error.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-ref-error.png). Apple apps use one fill.

**C9. Tab bar glyphs from two families.** *(iconography)*
Chats and Usage are SF Symbols that switch to `.fill` when selected. Pull requests is a rasterized custom `FIcon` with its own stroke weight that never fills: `MobileNativeRoot.swift:191-203, 701-706`. Render: [`ios-G3-chats-light.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G3-chats-light.png) (the PR glyph is visibly thinner and off-baseline).

**C10. No type scale, no radius scale in practice.** *(typography, micro-details)*
See the table in section 1. Mac sizes go down to 8.5 pt and use half-points (11.5, 12.5, 13.5) that no reader can tell apart. iOS defines `MSRadius.card = 19` and `inner = 8` (`MobileType.swift:26-29`), then uses 20 other literal radii.

**C11. The destructive swipe reads as a friendly action.** *(status color)*
"Delete" renders lavender and "Archive" purple in [`ios-F3-swipe.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-F3-swipe.png), although the button has `role: .destructive` (`MobileChatsList.swift:1300`). A parent tint probably wins over it. Delete must be red.

**C12. Onboarding mixes two alignments and two titles.** *(alignment, hierarchy)*
On iOS a left-aligned wordmark and tagline sit above a centered bold "Welcome to Fondation" (`MobileScreensBrandMark.swift:24-38`, `MobileMiscWelcome.swift:24`). Render: [`ios-ref-approval-dark-large.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-ref-approval-dark-large.png). The Mac welcome is left-aligned throughout, so the two platforms greet differently.

**C13. Mac welcome says everything twice.** *(density)*
The setup checklist and the numbered sections 1 to 3 below it cover the same steps. "Choose folder…" appears twice in two styles: primary at `WelcomeSetupChecklist.swift:162`, outline at `WelcomeView.swift:218`. "Start" is clipped at the window's bottom edge. Render: [`mac-A1-empty.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-A1-empty.png).

## 3. Findings where luxury is missing

**L1. Pure black on Mac.** *(materials, depth)*
A `#000000` canvas on an LCD Mac, with a pure-black right panel and a vibrancy sidebar, gives three flat slabs and no depth: [`mac-ref-plan.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-ref-plan.png). Apple's dark windows sit near `#1E1E1E`, and Linear near `#0F0F10` with lighter raised surfaces. Pure black suits OLED iPhones (iOS already uses `#0A0A0A`, which is right), not Mac windows.

**L2. Empty, loading and error states have no composition.**
- Mac right panel: a single grey "No changes" line pinned to the top of a 540 pt void (`SurfaceViews.swift:230`).
- Mac running turn: an 8 pt spinner alone at the left edge of the transcript, with the meaning carried by the pill below. Render: [`mac-ref-settings-access.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-ref-settings-access.png).
- iOS "Environment unavailable": the header is gone, the text is placed with magic numbers (`.padding(.horizontal, 50)`, `.padding(.top, 230)` at `MobileChatsList.swift:472-490`), there is no symbol, and the two buttons have unequal weight. Render: [`ios-A2-approval-code.png`](../../design/e2e/2026-12-19-contrast/shots/ios-A2-approval-code.png).

A premium empty state is a centered group: symbol, title, one line of text, one primary action. It sits at the optical center.

**L3. "Retry now" fails contrast.** *(dark parity)*
`.borderedProminent` draws white on the dark Indigo `#8EA5FD`, about 2.4:1 (`MobileChatsList.swift:480-481`). The accent system already computes a correct `onAccent` (near black on that color, `AccentPalette.swift:30`), but system prominent buttons do not use it.

**L4. The chat list carries quiet noise.** *(density, restraint)*
Render: [`ios-G3-chats-dark.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G3-chats-dark.png).
- Every row repeats the same provider logo at 75 % opacity (`MobileThreadRowLanes.swift:78-82`), even when all rows share one provider.
- Every idle row starts with a checkmark.
- The section headers use three syntaxes: "Pinned", "Chats ⌄ +" and "Projects 1".
- A "Bots / + New bot" accent row sits above all of them.

Things 3 shows status only when it differs from the default.

**L5. Floating surfaces don't share one elevation language.** *(materials, depth)*
- iOS home stacks three surfaces at the bottom, each with its own radius and treatment: continue card, project chip, composer. Render: [`ios-G3-home-light.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G3-home-light.png).
- Cards combine fill, 0.5 pt stroke and sometimes a shadow (54 `.shadow(` call sites with ad hoc values).
- Mac Settings is an in-window dimmed card ([`mac-A2-paired.png`](../../design/e2e/2026-12-19-c5/final-3/shots/mac-A2-paired.png)) although a native `Settings` scene exists (`FondationMacApp.swift:189` vs the overlay at `:477`). That reads as a web modal.

**L6. Motion is tokenized but not governed.** *(motion)*
`FMotion` is good: short, low bounce, Reduce Motion aware. But 206 call sites bypass it:
- Mac alone uses 15 durations from 0.08 to 2.4 s.
- Spring damping ranges from 0.72 to 0.9 for similar moves.
- The iOS hero loops a 4 s breathe plus a glow pulse (`MobileScreensBrandMark.swift:146-165`) while the composer is idle. Calm, but it is one more moving thing on a resting screen.
- `FMotion.bounce` (bounce 0.3) is too lively for a tool used all day. Apple keeps overshoot for gestures that carry momentum.

**L7. Haptics are a strength.** *(motion, haptics)*
They are semantic (send, stop, approve, decline, turnDone, failure) and centralized, with no direct `UIFeedbackGenerator` calls in the apps. Keep the rule: a haptic fires on the same frame as its visual (approve: card collapse and success together).

**L8. Micro-details.** *(truncation, optical alignment, hairlines)*
- Mac sidebar: the status word steals the title's width ("Approbation en att…" next to "• Needs you"). The account footer truncates to "Dev build: account…". Render: [`mac-ref-plan.png`](../../design/e2e/2026-12-18-final-proof/shots/mac-ref-plan.png).
- iOS at AX5: the composer's send button is clipped off the right edge: [`ios-G1-AX5.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-G1-AX5.png).
- iOS pairing toast covers the navigation bar and leaves a clipped half-button at the left: [`ios-A2-approval-code.png`](../../design/e2e/2026-12-19-contrast/shots/ios-A2-approval-code.png).
- Pairing sheet: a square `.roundedBorder` field, red system error text, and monospace mixed into centered body copy (`QRScannerView.swift:55-81`). Render: [`ios-A3-truncated.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-A3-truncated.png).
- Mac composer: a two-letter "RE" monogram box for the model. iOS shows no mark. The diff gutter numbers do not align across files on iOS ([`ios-D1-diff.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-D1-diff.png)).
- "Pair this iPhone" is an underlined web-style link: [`ios-ref-approval-dark-large.png`](../../design/e2e/2026-12-18-final-proof/shots/ios-ref-approval-dark-large.png).

**L9. Hierarchy by size more than by weight.** *(typography)*
- iOS welcome jumps from a 12 pt tagline to a bold ~30 pt title.
- Mac first-run copy sits at 11 and 12 pt, too small for the screen that sets the first impression.
- Mac Settings has small grey buttons ("View policy", "Revoke") that are hard to tell from labels.

**L10. The identity is borrowed.** *(brand)*
- The theme picker offers the default theme, "Claude" and "Codex" under borrowed names (`FondationTheme.swift:11-26`).
- The base palette is documented as "Anthropic-inspired" (`Theme.swift:3`), and the greeting as "Claude style" (`MobileScreensBrandMark.swift:89`).
- Settings copy compares the app with another product ([`mac-A2-paired.png`](../../design/e2e/2026-12-19-c5/final-3/shots/mac-A2-paired.png)).

Luxury brands own their voice. Inspiration can stay in code comments. Product names of other apps should leave the UI, and the default theme should carry Fondation's name.

**L11. Light and dark parity.** *(good, with gaps)*
What works: the approval card inverts cleanly (black "Allow" in light, white in dark), and the home and chats pass AA in both schemes ([`ios-G3-home-light.png`](../../design/e2e/2026-12-19-contrast/shots/ios-G3-home-light.png) vs [`-dark`](../../design/e2e/2026-12-19-contrast/shots/ios-G3-home-dark.png)).

What breaks it:
- The Indigo `onAccent` failure (L3).
- The theme-less status strip (C4).
- No Mac light evidence at all.

## 4. Design direction for Fondation

### Principles
1. **One voice per meaning.** One accent, one primary button, one status signal per state, one name per thing on both platforms.
2. **Quiet by default, loud only when you are needed.** Neutral rows. Color appears only for "needs you", "failed" and the primary action.
3. **Depth through light, not lines.** Raised surfaces are a step lighter (dark mode) or a soft shadow (light mode). A surface gets either a hairline or a shadow, never both plus a stroke.
4. **Native first, branded second.** System materials, SF Symbols, Dynamic Type and native Settings. The brand lives in the accent, the wordmark and the rhythm.
5. **Motion confirms, never decorates.** Critically damped by default, bounce only after a flick, nothing loops on a resting screen except a working indicator.
6. **Same product, platform manners.** Same words, order, colors and icons. Density and type size follow each platform.

### Type scale
Weights: regular, medium, semibold only. Tracking is negative only at 20 pt and above.

| Role | iOS (Dynamic Type) | Mac | Use |
|---|---|---|---|
| Display | 28/34 semibold, -0.4 | 24/30 semibold, -0.4 | Home greeting, welcome title (one per screen) |
| Title | 20/25 semibold | 17/22 semibold | Screen and empty-state titles, sheet titles |
| Headline | 17/22 semibold | 13/18 semibold | Card titles, section headers |
| Body | 17/24 regular | 13/18 regular (transcript 14/21) | Messages, rows, settings labels |
| Callout | 15/20 regular | 12/16 regular | Row second line, chips, composer controls |
| Footnote | 13/18 regular | 11/14 regular | Timestamps, metadata, helper text |
| Caption | 11/13 medium, +0.2 | 10/13 medium, +0.2 | Badges, keycaps, counts (floor; nothing smaller) |
| Mono | Body -2 pt, user mono font | 12/18 | Code, paths, IDs |

No half-point sizes. iOS maps each role to a `UIFont.TextStyle` in `.scaled` (its `relativeTo` argument already exists).

### Spacing scale
A 4 pt grid: **4, 8, 12, 16, 20, 24, 32, 48**. A value of 2 is allowed only for optical nudges inside a control.
- iOS: screen margin 16 (20 on Plus/Max and iPad compact). Row padding 12 vertical, 16 horizontal. Between sections 24. Inside cards 16.
- Mac: sidebar row 8 by 12. Panel padding 16. Transcript column max 720 with 24 margins. Between sections 24.

Radii, always `.continuous`:
- iOS: capsule for buttons and chips, inner 8, row 12, card 19 (the existing `MSRadius`), sheets left to the system.
- Mac: 6 for controls, 8 for rows, fields and chips, 12 for cards and popovers, 16 for the composer.

### Palette with roles
Three text greys, five surfaces, one accent, four status colors. Everything else is derived or removed.

| Role | Light | Dark (iOS / Mac) | Rule |
|---|---|---|---|
| canvas | `#FFFFFF` | `#0A0A0A` / `#141415` | Mac never pure black |
| raised (card, composer) | `#F7F7F8` | `#161617` / `#1C1C1E` | Step up in lightness, no stroke in dark |
| overlay (popover, menu) | system | system | Native materials |
| selected fill | accent 10 % | accent 16 % | The only selection signal |
| hairline | black 8 % | white 9 % | 0.5 pt iOS, 1 px Mac |
| text primary / secondary / tertiary | `#0A0A0A` / `#5E5E5E` / `#8A8A8A` | `#F5F5F5` / `#9E9E9E` / `#6E6E6E` | Already AA where it carries content |
| accent (user-chosen, default Indigo) | `#4353D6` | `#8EA5FD` | Primary action, links, focus, send, selection. Text on it uses `onAccent` |
| needs you | amber `#9C5B00` | `#FFB900` | One amber everywhere |
| working | text secondary + animated glyph | same | No separate blue |
| failed / destructive | `#E7000B` | `#FF6467` | Errors, delete, revoke |
| done | `#007A55` | `#5EE9B5` | Transient check only, never a resting row color |
| diff add / remove | green / red at 12 % fill | 16 % fill | Diff only |

Remove from the default theme: terracotta, the old blue `0x356AF4`, `MStyle.indigo`, `sky`, system blue, indigo and teal for actions. Claude and Codex themes may keep their accents through the same `accent` role.

### Elevation
| Level | What | iOS | Mac |
|---|---|---|---|
| 0 | Canvas, transcript | flat | flat, sidebar vibrancy |
| 1 | Cards, inline request cards, grouped settings | raised fill, hairline in light only | raised fill, hairline in light only |
| 2 | Floating chrome: composer, tab bar, toolbar groups, status pill | Liquid Glass (`glassEffect`) | `.regularMaterial` and 1 px top highlight |
| 3 | Popovers, menus, toasts | system | system, shadow `y 8 blur 24 black 18 %` in light |
| 4 | Modal | system sheet with scrim | sheet or native window (Settings in the `Settings` scene) |

Never stack glass on glass. Dark mode elevates by lightness and shadows at most 20 % black.

### Motion curves and durations
Keep the names in `FMotion` and retune them. Every animation in the apps goes through one of these:

| Token | Curve | Use |
|---|---|---|
| `press` | easeOut 0.12 s, scale 0.97 | Button and row press, hover fill (Mac) |
| `fade` | easeInOut 0.18 s | Content swaps, tab changes, everything under Reduce Motion |
| `snappy` | spring response 0.28, damping 1.0 | Toggles, insertions, pills, size changes |
| `panel` | spring response 0.35, damping 1.0 | Panels, drawers, sheets, inspector |
| `momentum` | spring response 0.3, damping 0.8, gesture velocity handed off | Swipe release, drag to dismiss |
| `success` | spring response 0.3, damping 0.75 on the check glyph only | Approve, turn done |
| loop | at least 4 s per cycle, one loop per screen | Working indicator only |

Interruptible by default: never block input during a transition. Every haptic fires on the frame of its visual.

### Icon rules
1. SF Symbols only. The exceptions are provider and brand logos, drawn in color only where they identify a provider (pickers, settings), never repeated on every row.
2. Weight follows the adjacent text: regular next to body text, medium next to medium labels. Size by text style (`.imageScale` or the same font), never a free point size.
3. Outline in navigation and toolbars. `.fill` only for the selected tab and status glyphs. Use hierarchical rendering for two-tone glyphs.
4. One symbol per concept on both platforms (copy `doc.on.doc`, branch `arrow.triangle.branch`, archive `archivebox`, needs you `hand.raised`).
5. Toolbar glyphs are 17 pt on iOS and 13 pt on Mac, with 44 pt and 28 pt targets.
6. Icons are monochrome. Color comes only from the status palette.

## 5. Prioritized changes

Each change lists its files, the expected visual result and how to verify it. "Pair" means a before and after screenshot of the same scenario and scheme.

### P0: breaks coherence on core paths
| # | Change | Files | Visual result | Verify |
|---|---|---|---|---|
| P0-1 | One accent in the default theme | `SharedViews.swift:1299-1306` (drop terracotta, localize labels); `WelcomeView.swift:980-981` (drop `0x356AF4`); `QRScannerView.swift:69-81`; `MobileColors.swift:67,69` (alias `indigo` and `sky` to accent or status roles); `MobileChatsList.swift:1911-1919` | Every primary action and link is Indigo, or the user's accent. No orange, blue or teal actions | Pairs: `mac-ref-plan`, `mac-A1-empty`, `ios-A3-truncated`, `ios-G3-chats-dark`. Repeat with the Rose accent: every primary follows it |
| P0-2 | One primary button: the monochrome capsule of the approval card, accent variant for send and confirm, with `onAccent` text | New shared style in FondationKit used by `MobileChatsList.swift:480-483`, `TimelineFailureRow.swift:318-322` (`FErrorRetryButton`), `QRScannerView.swift:81`, `WelcomeView.swift` `OnbButton.primary`, plan card | "Retry now" readable (≥ 4.5:1). Same height, radius and weight everywhere | Pairs: `ios-A2-approval-code` (env unavailable), `mac-ref-error`, `ios-G2-dark`. Contrast script on the button pixels |
| P0-3 | One signal per state: hide the bottom status pill while the inline card or row for the same state is on screen | `ThreadStatusStrip.swift`, `MobileThreadStatusLine.swift`, `MobileTurnActivityLive.swift:65`, `TimelineFailureRow.swift` | Approval shows only its card. A failed turn shows one Retry | Pairs: `ios-G2-light`, `mac-ref-error`. The e2e asserts one `Retry` element |
| P0-4 | Status strip on theme tokens | `ThreadStatusStrip.swift:77-78, 92` | The pill matches the composer surface in every theme and scheme | Pairs under the Claude theme, light and dark |
| P0-5 | Red destructive swipe, role-mapped swipe colors | `MobileChatsList.swift:1300, 1305, 1911-1919` (and any parent `.tint` that overrides `role: .destructive`) | Delete red, archive neutral grey, pin and unread accent | Pair: `ios-F3-swipe` |
| P0-6 | Make the bench capture real states | `scripts/e2e-user/run.mjs:677-697` (Mac window capture, iOS ref navigation, appearance switch) | Mac shots are real windows. `ios-ref-*` show their state. Light files are light | Every `*-ref-*` file is over 20 KB and differs from the sign-in reference. Add a Mac light set |

### P1: the luxury step
| # | Change | Files | Visual result | Verify |
|---|---|---|---|---|
| P1-1 | Mac canvas off pure black, raised surfaces by lightness | `FondationTheme.swift:97-103` (`fondationDark`), `Theme.swift:12-55` (merge the warm `FondationPalette` into one neutral ramp), `RightSurface.swift` | Sidebar, canvas and panel read as three layers with depth, stable across wallpapers | Pair: `mac-ref-plan` dark, on a light and a dark wallpaper |
| P1-2 | Type scale tokens and migration: `FType.display...caption` per platform. No half-points, nothing under 10 pt Mac or 11 pt iOS | `MobileType.swift`, `FStyle.swift`, `AppFonts.swift`, then the screens in order: thread, sidebar, composer, settings, welcome | Clear rhythm, fewer sizes. Mac welcome legible | Lint: count of distinct `.system(size:)` values goes to 8 or fewer per app. Pairs: `mac-A1-empty`, `ios-G3-chats-light` |
| P1-3 | One selection signal on Mac | `FondationMacApp.swift:1642-1652, 1729` | Selected row is a soft accent fill only | Pair: `mac-ref-error` sidebar crop |
| P1-4 | Empty, loading and error template (symbol, title, one line, one action, optical center) | `MobileChatsList.swift:472-500`, `SurfaceViews.swift:230`, Mac running state in `MacChrome.swift` timeline, `ThreadLoadFailedView.swift` | Centered, composed states. Header kept on iOS | Pairs: env unavailable (iOS), right panel "No changes", running turn (Mac) |
| P1-5 | Quiet chat list: provider mark only when providers differ; no leading check on idle rows; one section header syntax ("Title  count", trailing action) | `MobileThreadRowLanes.swift:78-82`, `MobileChatsOrganized.swift`, `MobileBotsStrip.swift` | Rows carry title, time and only exceptional status | Pairs: `ios-G3-chats-light` and `-dark` |
| P1-6 | Govern motion: retune `FMotion` per section 4, migrate the 206 literal curves, stop the idle glow pulse | `Motion.swift`, `MobileScreensBrandMark.swift:146-165`, the Mac call sites | Calmer, consistent feel. Same spring for the same kind of move | `grep` shows zero literal curves outside `Motion.swift`. Screen recording of send, approve, open panel, swipe at 0.25x |
| P1-7 | Same model label and same message action order on both platforms | `MobileComposerViews.swift:207-218`, `MobileShell.swift:876-881` (use `ComposerSendTarget.displayModel`); message action rows on iOS and Mac | "Replay v1 (Local)" everywhere. Actions: copy, branch, read aloud, share or reply, time | Proof video frame pair Mac and iPhone (the `f66` scenario) |
| P1-8 | Settings in the native Mac `Settings` window | `FondationMacApp.swift:189, 477`, `SettingsView.swift` | Native window with toolbar tabs. No dimmed in-window card | Pair: `mac-A2-paired` |

### P2: finish
| # | Change | Files | Visual result | Verify |
|---|---|---|---|---|
| P2-1 | One radius scale; retire literal radii | `MobileType.swift:24-29` (extend `MSRadius`), Mac equivalent in `FStyle.swift` | Concentric corners everywhere | Lint: no literal `cornerRadius:` outside the token files |
| P2-2 | Tab bar: SF Symbol for Pull requests (`arrow.triangle.pull`) with a fill state | `MobileNativeRoot.swift:191-203, 701-706` | Three glyphs of one family, same weight and baseline | Pair: `ios-G3-chats-light` tab bar crop |
| P2-3 | Onboarding: one centered hierarchy on iOS (wordmark, title, text, steps, one button, text button). Mac welcome without the duplicate sections, and "Start" inside the window | `MobileMiscWelcome.swift`, `MobileScreensBrandMark.swift:24-38`, `WelcomeView.swift`, `WelcomeSetupChecklist.swift:162` | Calm first impression, same structure on both platforms | Pairs: iOS sign-in (light and dark), `mac-A1-empty` |
| P2-4 | Elevation rules: no fill plus stroke plus shadow on one surface; one home bottom stack radius family | Cards in `ApprovalCard.swift`, `MobileHomeContinueCard.swift`, `SharedViews.swift` | Fewer outlines, more depth | Pair: `ios-G3-home-light` and `-dark` |
| P2-5 | Micro-details: sidebar title wins over the status word (status as a dot when space is short); AX5 composer fits; toast clears the nav bar; pairing field on the app field style; diff gutters aligned | Mac sidebar row (`FondationMacApp.swift` around 1560-1640), composer controls on iOS, `MobileBanners.swift`, `QRScannerView.swift:55-81`, `MobileScreensReview.swift` | No clipped or truncated chrome | Pairs: `ios-G1-AX5`, `ios-A2-approval-code`, `mac-ref-plan` sidebar |
| P2-6 | Own the identity: rename the default theme to Fondation, keep Claude and Codex as optional looks without product names in the UI, drop the comparison wording | `FondationTheme.swift:11-26`, Settings copy in `SettingsPagesGeneral.swift` | The product speaks as itself | Text search of the UI strings. Settings > Appearance pair |

## 6. How to verify the whole pass
1. With P0-6 fixed, run `scripts/e2e-user/run.mjs` in light and dark, Large and AX5, Mac and iPhone. Archive the shots as the baseline under `design/e2e/<date>-premium-before/`.
2. After each P0 or P1 item, rerun only the scenarios named in its row and add the pair to `design/e2e/<date>-premium-after/`.
3. Record one side-by-side Mac and iPhone video like the 2026-12-18 proof: send, approve, fail and retry, swipe, open Changes. Review it at 0.25x for motion and haptic sync.
4. Lint gates to add in CI: distinct font sizes per app, literal radii, literal animation curves, and accent leaks (`terracotta`, `0x356AF4`, `Color.blue`, `systemIndigo`) outside the token files.
