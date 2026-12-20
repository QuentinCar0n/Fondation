# Design System Implementation Plan (Mac, iOS, FondationKit)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** one clean, coherent and luxurious design system shared by the Mac app, the iOS app and the widgets, with every step proven by tests and before/after screenshots.

**Architecture:** a single token source `FD` in `FondationKit/DesignSystem/` (colors as dynamic colors, type, space, radius, opacity, shadow, material, motion), fed by `ThemePalette` data per theme, scheme and platform. Views read semantic names only. Shared components in FondationKit render per platform with `#if os(macOS)`; app code keeps screens and composition.

**Tech Stack:** SwiftUI (macOS 26, iOS 26), FondationKit and FondationWidgetCore (SwiftPM, Swift Testing), XcodeGen, the E2E bench `scripts/e2e-user/run.mjs` (Node, no npm deps), a Swift CLI for image diffs.

**Spec (merged, read all three):**
- `docs/audits/2026-12-19-design-system-tokens.md` (cited as **T**, section numbers as T5, T7...)
- `docs/audits/2026-12-19-design-system-components.md` (cited as **C**)
- `docs/audits/2026-12-19-design-premium.md` (cited as **P**, findings C1..C13, L1..L11, changes P0-1..P2-6)

---

## Open decisions (answer before Phase 2)

Phase 0 and Phase 1 do not depend on these. Each Phase 2 step names the decision it needs.

| # | Question | Options | Recommendation |
|---|---|---|---|
| D1 | The accent colour | (a) keep the user-chosen `AccentPalette` with Indigo `#4353D6` / `#8EA5FD` as default; (b) a new Fondation signature hue; (c) monochrome graphite default | **(a)**. Indigo already passes AA on every tested surface (T5). "One accent" means every primary action, link, switch, focus ring, send and selection reads `FD.Accent.base`, so the user's accent choice (a feature, kept) reaches all of them. Terracotta, the old blue `0x356AF4`, system blue, `MStyle.indigo`, `sky` and swipe indigo/teal leave the default look. Working stops being a separate blue: secondary text plus the animated glyph (P section 4). |
| D2 | The "Needs you" amber | (a) `FStatus.needsYou` `#9C5B00` / `#E0A030`; (b) `MStyle.warning` dark `#FFB900`; (c) keep a second "warning" amber | **(a)**, one amber for Needs you only. It is the widget value already, passes AA on every theme surface including Claude (T5). `FondationPalette.amber`, `StatusCapsule` progress `#FFB020/#D97706` and `MStyle.warning` alias to it when they mean "needs you"; non-blocking warnings use secondary text plus `exclamationmark.triangle`, no colour. |
| D3 | Off-scale spacings 10, 14, 20 (about 1 040 uses) | (a) add all three to the scale; (b) 4 pt grid `2, 4, 6, 8, 12, 16, 20, 24, 32, 48` (20 joins, 10 and 14 snap); (c) keep them as named layout metrics forever | **(b)**. 20 is on the 4 pt grid and P already uses it for margins. 10 snaps to 8 in dense rows and 12 elsewhere, 14 snaps to 12 or 16, decided per file with screenshot review (step 2.8). 2 stays for optical nudges inside a control, 6 stays for Mac control insets. |
| D4 | Theme names and borrowed wording ("Claude", "Codex", "Anthropic-inspired", "Claude style", the comparison wording in Settings) | (a) keep; (b) own Fondation identity: "Fondation" (default), "Atelier" (warm ivory and coral), "Mono" (near black, monospaced status); (c) product names only in code comments | **(b)**. No other product's name in UI copy or token names. Stored raw values (the earlier default theme id, `claude`, `codex`) stay readable so saved preferences and `FONDATION_THEME` keep working (no feature lost). The comparison wording becomes "Every setting and control. Off keeps Fondation simple." Provider names (Claude, Codex) stay where they name the real provider (model picker, accounts, provider logos): that is data, not identity. |
| D5 | Mac window background | (a) pure black `#000000` (today); (b) layered: canvas `#141415`, raised `#1C1C1E`, sidebar vibrancy kept; (c) system `windowBackgroundColor` (~`#1E1E1E`) | **(b)**. Pure black reads as three flat slabs on an LCD (P L1). Layered gives depth by lightness, stays darker than system grey for a premium feel, and lets the settings surface (`1D1D1D` today) align with "raised". iOS keeps `#0A0A0A` (OLED). Light mode unchanged (`#FFFFFF` canvas, `#F7F7F8` raised). The translucent sidebar setting stays. |
| D6 | Dynamic Type cap (`Font.scaled` clamps at 1.4x, `MobileType.swift:13`) | (a) keep 1.4x everywhere; (b) remove the cap everywhere; (c) no cap on content text, cap only fixed chrome, switch layouts at accessibility sizes | **(c)**. Messages, rows, settings, cards and empty states grow to AX5; tab bar labels, composer controls, badges and keycaps cap at `.accessibility2` with `dynamicTypeSize(...)`; layouts switch on `dynamicTypeSize.isAccessibilitySize`. G1 (AX5) must pass, including the clipped send button (P L8). |

---

## Global Constraints

- Never remove a feature. Deleting code with zero call sites is allowed (step 1.2 lists it). Merging two entry points that do the same thing keeps the action reachable.
- English for UI copy. No em dash character (U+2014) in code, docs, commits or UI strings.
- No commit attribution lines. Commit only the step's files, never `git add -A`. Another agent may be committing E2E fixes on the same branch.
- No git worktrees. One simulator per family, reuse `"iPhone"` by name, `simctl shutdown` at the end.
- Stored keys and identifiers do not change: `FondationThemeID` raw values, settings keys, `fd.*` accessibility ids (new ids are added to `scripts/e2e-user/CONTRACT.md`).
- Debug hooks added for the bench sit inside `#if DEBUG` and pass `scripts/check-debug-hooks.sh`.
- `scripts/check-file-size.sh` stays green after each step.
- The E2E bench holds lock files under `/tmp/fd-e2e-user-*.lock`: wait for the nightly run to release them, never delete a lock you did not create.

## Shared verification (referenced by every step)

- **V-kit:** `swift build --package-path apple/Packages/FondationKit && swift test --package-path apple/Packages/FondationKit` (add `--filter` as the step says).
- **V-mac:** `cd apple/Apps/FondationMac && xcodegen generate && xcodebuild -project FondationMac.xcodeproj -scheme FondationMac -destination 'platform=macOS,arch=arm64' build`
- **V-ios:** `cd apple/Apps/FondationMobile && xcodegen generate && xcodebuild -project FondationMobile.xcodeproj -scheme FondationMobile -destination 'generic/platform=iOS Simulator' build`
- **V-widget:** same project, `xcodebuild -project FondationMobile.xcodeproj -target FondationWidgets -sdk iphonesimulator build`
- **V-e2e <ids>:** `node scripts/e2e-user/run.mjs --only <ids>`
- **V-shots:** `node scripts/e2e-user/run.mjs --only A1 --references --refs-out design/e2e/ds/<step>/<before|after>` on the commit before and after the step, then `swift scripts/e2e-user/tools/shotdiff.swift design/e2e/ds/<step>/before design/e2e/ds/<step>/after`.
  - **Zero-pixel step:** the diff reports 0 changed pixels on every pair (status bar and clock masked).
  - **Visual step:** the diff writes `montage/<pair>.png` (before | after | diff); attach the named pairs to the commit message body by path and review them.
- **Lint gates:** `DesignTokenLintTests` (literal counts per file never rise) and `ContrastTests` (no new failing pair; the known-debt list only shrinks). Both run inside V-kit.

## Review Focus

Failure modes the audits imply that no single step's test catches. Each has its test in the step named.

1. **Light shots that are dark, or shots of the wrong screen.** A green zero-pixel diff on two identical wrong screenshots proves nothing. Test in step 0.1: `shotcheck` rejects blank, uniform, 500x500, or sign-in-looking refs, and light files with mean luminance under 0.5.
2. **Non-default accent and non-default theme.** Steps tested on Indigo plus the default theme only will leak on Rose or under Atelier. Test in step 0.4: the ref matrix includes accent Rose and the three themes; ContrastTests iterates all 8 accents.
3. **The accent-tinted selected row.** Text checked on `#383839` passes, but the live row is an accent mix (T5 "Selected row rule"). Test in step 0.3: ContrastTests computes `selected` from the accent mix of each palette.
4. **Accessibility text sizes.** Type and spacing steps that look right at Large clip at AX5. Test in steps 2.7a to 2.7c: G1 at AX5 plus `ios-ref-*-accessibility-extra-large` pairs.
5. **Reduce Motion.** Raw curves ignore it today on the Mac. Test in step 2.9: a source scan rejects literal curves outside `Motion.swift`, plus a manual check with Reduce Motion on for send, approve, open panel and swipe.

---

## Phase 0: Guardrails (5 steps)

No product pixel changes. Steps 0.1 to 0.3 make the bench trustworthy; 0.4 records the baseline; 0.3 and 0.5 add the two lint tests.

### Step 0.1: Shot validator and diff tool

**Files:** Create `scripts/e2e-user/lib/shots.mjs`, `scripts/e2e-user/tools/shotdiff.swift`. Modify `scripts/e2e-user/run.mjs` (call the validator after every `screenshot()` in `references()`, lines 660-710).

**Interfaces:** Produces `checkShot(file, { appearance, kind }) -> { ok, reason, width, height, meanLuma, uniqueColors }` and the CLI `swift shotdiff.swift <dirA> <dirB> [--mask statusbar]` printing `pair changedPixels` per file and exit 1 on any missing pair.

- [ ] Test first: run `node -e 'import("./scripts/e2e-user/lib/shots.mjs").then(m=>console.log(m.checkShot("design/e2e/2026-12-18-final-proof/shots/mac-C1-done.png",{appearance:"dark",kind:"mac"})))'`. Expected `ok:false, reason:"blank 500x500"`. Same for `ios-ref-approval-light-large.png` with `appearance:"light"`: expected `ok:false, reason:"dark pixels in a light shot"`.
- [ ] Implement `checkShot`: read PNG size from the IHDR chunk; decode via `sips -s format bmp` into `$TMPDIR` for luminance and colour count (no npm). Reject: size 500x500, under 20 KB, fewer than 64 distinct colours, light shot mean luma < 0.5, dark shot > 0.35.
- [ ] Implement `shotdiff.swift` with CoreGraphics: same-size check, per-pixel RGBA compare, mask top 54 pt on iOS and nothing on Mac, write a three-panel montage PNG for each changed pair.
- [ ] Verify: the two commands above fail as expected; `shotdiff` of a directory against itself prints 0 for every pair.
- [ ] Commit `scripts/e2e-user/lib/shots.mjs scripts/e2e-user/tools/shotdiff.swift scripts/e2e-user/run.mjs`.

**Pixels:** none. **Parallel:** with 0.3 and 0.5. 0.2 starts after 0.1 (it needs the validator).

### Step 0.2: Fix the Mac and iOS reference captures

Known symptoms (P section 0): Mac shots are 500x500 blank white, `-light-` iOS shots render dark, `ios-ref-*` show the sign-in screen, no Mac light shots exist.

**Files:** Modify `scripts/e2e-user/lib/mac.mjs:138-144` (`screenshot`), `scripts/e2e-user/lib/ios.mjs:93,172-179`, `scripts/e2e-user/run.mjs:660-710`, `apple/Apps/FondationMac/Sources/FondationMacApp.swift:405-411` (`preferredScheme`), the iOS root that applies the colour scheme (`apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift` around the launch-argument reader at :414), `scripts/e2e-user/CONTRACT.md` (document the new env).

- [ ] Root cause first, logged in the commit body: print the `windowid` value and `screencapture` exit for one Mac ref. Suspects: the AX helper returns a placeholder window id before the main window exists; Screen Recording permission missing for the runner. For iOS: print `simctl ui appearance` and the app's stored `theme` setting; suspect the app's `preferredColorScheme` from the daemon setting `theme = "dark"` overriding the simulator appearance, and the ref launch reaching the account sign-in gate because the ref pass does not pass the seeded sign-in launch arguments the scenarios use.
- [ ] Test first: `V-e2e A1 --references` with the 0.1 validator. Expected FAIL listing every ref file.
- [ ] Add a Debug-only override `FONDATION_APPEARANCE=light|dark` read in both apps where the scheme is resolved (env on Mac, launch argument or env on iOS), inside `#if DEBUG`.
- [ ] Mac capture: wait until `windowid` returns the main window (poll up to 5 s for a window larger than 600x400), capture with `-l<id>`, and if the validator still fails, retry once with `screencapture -R` from the AX window frame.
- [ ] iOS capture: launch refs with the same seeded sign-in and pairing arguments as the scenarios, wait for `fd.thread.*` or the screen's anchor id before the shot, pass `FONDATION_APPEARANCE` together with `simctl ui appearance`.
- [ ] Mac refs loop over `light` and `dark`.
- [ ] Verify: `V-e2e A1 --references` passes the validator on every file; `scripts/check-debug-hooks.sh` green; V-mac, V-ios.
- [ ] Commit the listed files.

**Pixels:** none in product (debug hook only). **Parallel:** after 0.1; parallel with 0.3 and 0.5.

### Step 0.3: Hard-coded literal counter test

**Files:** Create `apple/Packages/FondationKit/Tests/FondationKitTests/DesignTokenLintTests.swift`, `apple/Packages/FondationKit/Tests/FondationKitTests/Resources/design-token-baseline.json` (declare it as a test resource in `Package.swift`).

**Interfaces:** Produces `DesignTokenLint.scan(root: URL) -> [String: [Category: Int]]` with `Category = hex, rawColor, opacity, fontSize, padding, spacing, radius, animation, shadow, material`. Root found like `SettingsKeyReaderTests.appleRoot`. Token definition files excluded (list in T section 3: FStyle, MobileColors, FondationTheme, AccentPalette, Motion, Haptics, FStatus, FondationUI, Theme, DiffColors, MobileType, MobileSettingsKit, and later `DesignSystem/*`).

- [ ] Test first: `@Test func noFileGainsLiterals()` compares `scan` to the baseline and fails with `"<file> <category> 12 > 11"`. Run with an empty baseline: expected FAIL on 426 files.
- [ ] Implement the regexes from T section 3 ("Patterns" paragraph) exactly; write the baseline with `DESIGN_LINT_WRITE=1 swift test --filter DesignTokenLintTests`.
- [ ] Add `@Test func totalsMatchTheAudit()`: totals within 2 % of T section 3 (hex 487, opacity 1 029, fontSize 4 580, padding 3 651, spacing 3 596, radius 830, animation 210, shadow 54, material 92). This proves the scanner reads what the audit counted.
- [ ] Add `@Test func baselineHasNoSlack()`: a file whose count dropped fails with "lower the baseline", so gains are locked in.
- [ ] Verify: V-kit `--filter DesignTokenLintTests` green.
- [ ] Commit the two files and `Package.swift`.

**Pixels:** none. **Parallel:** with 0.1, 0.2, 0.5.

### Step 0.4: Reference screenshots of every main screen

**Files:** Modify `scripts/e2e-user/run.mjs` `references()` (screen list, `--refs-out`, `--refs-set full|quick`), `scripts/e2e-user/CONTRACT.md`. Output to `design/e2e/2026-12-19-ds-baseline/` (committed).

**Matrix (full set):**
- Mac: home empty (welcome), sidebar with threads, thread markdown, approval, error, plan, question, running, right panel Changes (empty and with diff), command palette, Activity, settings General, Appearance, About, Access.
- iOS: sign-in, home, chats list, thread markdown, approval, error, plan, question, running, diff, usage, settings root, settings Appearance, pairing sheet, swipe actions open.
- Each in light and dark, theme Fondation. Approval, chats, home and settings Appearance also in Atelier and Mono, and with accent Rose. iOS approval, chats and home also at `accessibility-extra-large`.
- `quick` set: approval, error, chats or sidebar, settings Appearance, light and dark, default theme, for per-step use.

- [ ] Test first: `V-e2e A1 --references --refs-set full` with an empty screen list for one platform fails the "every listed screen has a file" check at the end of `references()`.
- [ ] Implement the screen list with `FONDATION_THREAD`, `FONDATION_SETTINGS_PAGE`, `FONDATION_SURFACE`, `FONDATION_TAB`, `FONDATION_OPEN_MENU`, `FONDATION_THEME` and `FONDATION_APPEARANCE`; accent through the existing accent setting in the seed.
- [ ] Verify: every file passes `checkShot`; open five at random and confirm the screen matches the name.
- [ ] Commit the script changes and the baseline folder (PNG only, no videos).

**Pixels:** none. **Parallel:** after 0.2. Phase 1 starts after 0.4.

### Step 0.5: All-pairs contrast test

**Files:** Create `apple/Packages/FondationKit/Tests/FondationKitTests/ContrastTests.swift`, `.../Resources/contrast-known-debt.json`.

**Interfaces:** Produces `WCAG.ratio(fg: UInt32, alpha: Double, bg: UInt32) -> Double` and `ContrastMatrix.pairs() -> [(theme, scheme, platform, accent, textRole, surfaceRole, ratio)]`. Text roles: palette `text, textStrong, textMuted, textDim, fg, fgMuted`, `MStyle.*` text tokens, status colours used as text, accent and `onAccent` for all 8 palettes plus Claude and Codex accents. Surfaces: `canvas, sidebar, selected (accent mix: mix(2E2E30, accentDark, 0.14) dark, mix(EAEAEB, accentLight, 0.10) light), pill, composerBg, cardBg, groupedCard, bubble, codeBg` and iOS `screen, card, groupedCard, chip, chipStrong, popover`.

- [ ] Test first: `@Test func noUnlistedFailure()` with an empty debt list. Expected FAIL with 49 entries matching T5 (for example `fondationMacDark.textDim on selected 1.94`).
- [ ] Write the debt JSON from the run; check it against T5 "Full table" by hand (49 FAIL).
- [ ] Add `@Test func debtOnlyShrinks()`: a listed pair that now passes fails with "remove from debt".
- [ ] Add `@Test func onAccentReadsOnEveryAccent()`: `onAccent` on `accent` is at least 4.5 for all palettes and schemes (catches P L3 "Retry now" 2.4:1 when a step applies it).
- [ ] Verify: V-kit `--filter ContrastTests` green.
- [ ] Commit the two files.

**Pixels:** none. **Parallel:** with 0.1, 0.2, 0.3.

---

## Phase 1: Zero-pixel steps (6 steps)

Every step here must give `shotdiff` 0 on the full baseline set, all themes and accents. Where an old value differs from its target role, keep it as a named legacy variant (no pixel change) and remove the variant in Phase 2.

### Step 1.1: `FD` token source as aliases

**Files:** Create `apple/Packages/FondationKit/Sources/FondationKit/DesignSystem/FDColor.swift`, `FDType.swift`, `FDLayout.swift`, `FDEffects.swift`, `apple/Packages/FondationKit/Sources/FondationWidgetCore/FDDynamicColor.swift`. Modify `apple/Apps/FondationMobile/Sources/MobileColors.swift` (`MobileDynamicColor` forwards to `FDDynamicColor`), `FondationWidgetCore/FStatus.swift` (`adaptive` uses it), `apple/Apps/FondationMac/Sources/SettingsComponents.swift` (`switchOn`, `switchThumbOn` use it). Test: create `.../Tests/FondationKitTests/FDAliasTests.swift`.

**Interfaces (produces, used by every later step):**
- `FD.Text.{primary, body, secondary, tertiary, disabled, onAccent, inverse, link}`, `FD.Surface.{canvas, sidebar, card, grouped, raised, field, code, bubble, chip, chipStrong, selected, hover, pressed, veil(_:)}`, `FD.Border.{subtle, default, strong, hairline, focus}`, `FD.Accent.{base, soft, text, on, focusRing, send, sendOn}`, `FD.Status.{needsYou, working, success, danger, warning, info, proactive}` each with `.fg` and `.fill`, `FD.Diff.{added, removed}`: all `Color`, dynamic (no `ColorScheme` argument).
- `FD.Space.{s1...s8}` = 2, 4, 6, 8, 12, 16, 24, 32 (20 and 48 join in step 2.8 per D3); `FD.Radius.{xs 4, sm 6, md 8, lg 12, xl 16, card (10 Mac, 19 iOS), inner 8}`; `FD.Opacity.{faint .04, veil .06, subtle .08, soft .12, medium .16, strong .25, half .5, high .7, opaque .85}`; `View.fdShadow(_ level: FD.Elevation)`; `FD.Material.{floating, bar, sheet}`; `FD.Type` roles with today's sizes (T6 "Semantic scale").
- `FDDynamicColor.make(light: UInt32, dark: UInt32, alpha: Double = 1) -> Color` for UIKit and AppKit.

- [ ] Test first: `FDAliasTests.everyAliasMatchesItsSource()` resolves each `FD` colour and its current source (`FStyle.x(scheme)`, `MStyle.x`) in light and dark, for each theme, and compares RGBA. Fails to compile until the files exist.
- [ ] Implement the aliases forwarding to the current tokens (T7 mapping table, column "Current").
- [ ] Verify: V-kit, V-mac, V-ios, V-widget, V-shots (0 pixels), lint baseline unchanged.
- [ ] Commit.

**Pixels:** none. **Parallel:** first step of the phase, alone.

### Step 1.2: Delete truly unused components

**Files:** `K/ConnectionStatusViews.swift` (`ConnectionStatusPill` only), `K/ThreadB2Cards.swift` (`ApprovalTextScrollBox`), `I/MobileBotsList.swift` (`MobileBotStatusDot`), `M/FondationMacSupportTypes.swift` (`PaletteRowStyle`), `M/ComposerControls.swift` (`ComposerMenuHeader`, `ComposerMenuRow`, `PermissionsMenuButton`), `M/ComposerTimelineExtras.swift` (`MoreComposerControlsButton`), `I/MobileThreadComposerControls.swift` (`MobileDictationButton`), `I/MobileScreensUploads.swift` (`MobileScreensUploadChips`). (Prefixes as in C: `K/` Kit sources, `M/` Mac sources, `I/` iOS sources.)

- [ ] Check first: for each type, `grep -rn "\bTypeName\b" apple` returns only its definition. Any other hit: drop that type from the step.
- [ ] Delete the definitions.
- [ ] Verify: V-kit, V-mac, V-ios, V-widget, V-shots (0 pixels).
- [ ] Commit.

**Pixels:** none. **Parallel:** with 1.3 and 1.4 (disjoint files; `ComposerControls.swift` and `ComposerTimelineExtras.swift` are not palette owners).

### Step 1.3: The default theme as data

**Files:** Create `DesignSystem/FDPalette.swift` (moves `ThemePalette` values, adds the default Mac and mobile palettes and the missing roles `chip, chipStrong, control, popover, overlay, dangerSoft, accentText`, status text pairs). Modify `K/FStyle.swift`, `K/FondationTheme.swift`, `I/MobileColors.swift`, `Tests/FondationKitTests/FondationThemeTests.swift`.

- [ ] Test first: `FondationThemeTests.defaultPaletteEqualsLegacyLiterals()` asserts, for each `FStyle.*` and `MStyle.*` token, that the palette value equals the historic fallback literal in light and dark (fails until the palette is filled).
- [ ] Fill `fondationMacLight/Dark`, `fondationMobileLight/Dark` from the live fallback literals; route every `FStyle.*`/`MStyle.*` read through the palette; delete the `themed(...) ?? literal` fast path. New roles get today's values per theme (MStyle chip under Claude keeps `#1F1F1F` here; theming it is step 2.5).
- [ ] Verify: V-kit, V-mac, V-ios, V-widget, V-shots (0 pixels, all three themes).
- [ ] Commit.

**Pixels:** none. **Parallel:** with 1.2 and 1.4. Hot file: `FDPalette.swift`, no other Phase 1 step writes it.

### Step 1.4: Absorb the local palettes (one commit per palette)

Order by risk: `ComposerDrawerStyle`, `PaletteColor`, `OnbColor`, `SettingsColors`, `MThread`, `AU`, `FondationPalette`, then `BotProactiveStyle`. Categorical and brand palettes (`AutomationColors`, `HealthPalette`, `ProjectIconPalette`, `AccountProviderStyle`, `DeviceConnectorIcon`, `MobileBotPhone` tints, `CWColor`, `FStyle.badgeTint`) move under `FD.Categorical` with unchanged values.

**Files per palette:** the owner file (`M/ComposerTriggers.swift`, `M/AddProjectSheet.swift`, `M/WelcomeView.swift`, `M/SettingsComponents.swift`, `K/MobileThreadCards.swift`, `M/ActivityPages.swift`, `K/Theme.swift`, `K/BotProactiveStyle` owner) plus one new file `DesignSystem/Legacy/FDLegacy+<Palette>.swift` holding the variants whose values differ from the target role. One legacy file per palette means no two commits share a file.

- [ ] Test first, per palette: `FDAliasTests.<palette>Unchanged()` compares each old function's output (captured as literals in the test) with the new `FD` or `FD.Legacy` value, light and dark, under all three themes.
- [ ] Rewrite each palette member as a one-line forward to `FD.*` (identical value) or `FD.Legacy.<Palette>.*` (different value). Keep the palette type as a deprecated shim.
- [ ] Verify each commit: V-mac or V-ios for the owner, V-kit, V-shots (0 pixels, all themes).
- [ ] Commit each palette separately.

**Pixels:** none (AU, MThread, PaletteColor and ComposerDrawerStyle stay on default values under Atelier and Mono until step 2.5). **Parallel:** the eight palette commits run in parallel with each other and with 1.2 and 1.3; they touch disjoint owner files and their own legacy file.

### Step 1.5: Rename call sites to `FD` (codemod per folder)

**Files:** all view files in three batches: Kit sources, Mac sources, iOS sources. Mark `FStyle.*`, `MStyle.*`, `SettingsColors.*`, `MobileMotion` with `@available(*, deprecated, renamed:)`. Drop the `MobileMotion` alias (`I/MobileZoomTransitions.swift:28`) in the iOS batch.

- [ ] Test first: record the deprecation warning count per target from the build log (`grep -c "is deprecated"`); it must fall to 0 in the target the batch covers.
- [ ] Codemod with the T7 mapping (same values only). Where `FStyle.text` and `FStyle.textStrong` differ from `FD.Text.primary`, map to `FD.Text.body` and `FD.Legacy.textStrong` (merged in 2.5).
- [ ] Verify each batch: its build, V-kit, V-shots (0 pixels), lint baseline unchanged or lower.
- [ ] Commit each batch.

**Pixels:** none. **Parallel:** after 1.2 to 1.4. The three batches run in parallel (disjoint folders).

### Step 1.6: Exact-value substitution of type, space, radius, opacity, shadow, material and motion

**Files:** view files, three batches as in 1.5, top files first (T section 3 "Top 25").

- [ ] Test first: lower the lint baseline target for the batch to the expected value (count of exact matches), so the test fails until the codemod runs.
- [ ] Replace exact matches only: `padding/spacing` 2, 4, 6, 8, 12, 16, 24, 32 to `FD.Space`; `cornerRadius` 4, 6, 8, 12, 16 to `FD.Radius`; opacity literals in the `FD.Opacity` set (never on text); `snappy(duration: 0.28)` to `FMotion.snappy`, other curves equal to an `FMotion` token; `.system(size: n)` on Mac and `.scaled(n)` on iOS where `n` equals an `FD.Type` role size today; exact shadow recipes to `fdShadow`.
- [ ] Verify each batch: build, V-kit, V-shots (0 pixels), lint baseline lowered and committed.
- [ ] Commit each batch.

**Pixels:** none. **Parallel:** after 1.5; the three batches in parallel.

---

## Phase 2: Intended visual changes (13 steps)

Each step lists the decision it needs, the before/after pairs to attach, and its E2E ids. Hot files: `DesignSystem/FDPalette.swift`, `FDColor.swift`, `FDType.swift`, `FDLayout.swift`, `contrast-known-debt.json`, `design-token-baseline.json`. Two steps that both write a hot file never run in parallel.

### Step 2.1: One accent (D1; P0-1, P C1, T finding 6)

**Files:** `K/SharedViews.swift:1299-1306` (plan card: drop terracotta, English labels "Approve and run", "Revise"), `M/WelcomeView.swift:980-981` (drop `0x356AF4`), `I/QRScannerView.swift:69-81`, `DesignSystem/FDColor.swift` (`MStyle.indigo` and `sky` aliases go to `FD.Accent` or `FD.Status`), `I/MobileChatsList.swift:1911-1919` (swipe tints), `M/SettingsComponents.swift` (`switchOn` reads `FD.Accent.base`), `M/ActivityPages.swift` (`AU.blue` legacy), `K/MobileThreadCards.swift` (`MThread.primary` legacy). Test: create `Tests/FondationKitTests/AccentLeakTests.swift`.

- [ ] Test first: `AccentLeakTests.noForeignAccentInViews()` scans view sources for `0x356AF4`, `0x346BF1`, `terracotta`, `Color.blue`, `.tint(.blue)`, `.indigo`, `.teal`, `systemIndigo`, `systemBlue` outside token files. Expected FAIL with the files above.
- [ ] Route each site to `FD.Accent.base` (text on it: `FD.Accent.on`; text-coloured links: `FD.Accent.text`). Working uses secondary text plus the animated glyph.
- [ ] Verify: V-kit, V-mac, V-ios, V-widget; V-e2e B1, C1, A1, A3, F3; V-shots pairs `mac-ref-plan`, `mac-A1-empty`, `ios-pairing`, `ios-chats-dark`, and the same with accent Rose (every primary follows it).
- [ ] Commit.

**Pixels:** yes. **Parallel:** with 2.11.

### Step 2.2: One primary button (P0-2, P C2, P L3)

**Files:** create `K/DesignSystem/FDButtonStyles.swift` (`FDPrimaryButtonStyle`: monochrome capsule from `ApprovalCard`, `.accent` variant with `FD.Accent.on` text; `FDSecondaryButtonStyle`). Apply at `I/MobileChatsList.swift:480-483`, `K/FErrorParts.swift` (`FErrorRetryButton`) and `K/TimelineFailureRow.swift:318-322`, `I/QRScannerView.swift:81`, `M/WelcomeView.swift` (`OnbButton.primary`), `K/SharedViews.swift` plan card.

- [ ] Test first: lint `borderedProminentOnlyInStyles()` in `AccentLeakTests` (no `.borderedProminent` outside `FDButtonStyles.swift`), failing on the listed sites; `ContrastTests.onAccentReadsOnEveryAccent` stays green.
- [ ] Implement the styles: same height (Mac 28, iOS 44 hit area), radius capsule, weight semibold, pressed `FMotion.press` (added in 2.9; use `FMotion.fade` until then).
- [ ] Verify: builds; V-e2e A1, A2, B4, C1; pairs `ios-env-unavailable`, `mac-ref-error`, `ios-approval-dark`; contrast of "Retry now" at least 4.5:1 measured on the after shot.
- [ ] Commit.

**Pixels:** yes. **Parallel:** after 2.1 (shares `MobileChatsList`, `QRScannerView`, `WelcomeView`, `SharedViews`). Parallel with 2.4 if `comm -12` of the two file lists is empty.

### Step 2.3: One signal per state (P0-3, P0-4, P0-5, P C3, C4, C8, C11, P1-5)

**Files:** `K/ThreadStatusStrip.swift:66,77-78,92,100` (theme tokens, `FStatus.failed` instead of `.red`, hide while the inline card or failure row for the same state is visible), `I/MobileThreadStatusLine.swift`, `I/MobileTurnActivityLive.swift:65`, `K/TimelineFailureRow.swift`, `M/FondationMacApp.swift:1642-1652,1729` (selected row: soft accent fill only), `I/MobileChatsList.swift:1300,1305` (Delete red via `role: .destructive`, Archive neutral, Pin and Unread accent; remove the parent `.tint` that overrides it), `I/MobileThreadRowLanes.swift:78-82` (provider mark only when providers differ in the list), `I/MobileChatsOrganized.swift` (no leading check on idle rows; one header syntax "Title  count" plus trailing action), `I/MobileBotsStrip.swift`.

- [ ] Test first: E2E assertion in `scenarios/C1.yaml` and `B4.yaml`: exactly one element labelled "Retry" on a failed turn, and no `fd.thread.statusLine` while `fd.approval.card` is on screen. Expected FAIL.
- [ ] Implement; the strip keeps its information when the inline element scrolls off screen (nothing is removed, only de-duplicated).
- [ ] Verify: builds; V-e2e B4, C1, C2, F3, H2; pairs `ios-approval-light`, `mac-ref-error` (sidebar crop too), `ios-swipe`, `ios-chats-light/dark`, Atelier light and dark for the strip.
- [ ] Commit.

**Pixels:** yes. **Parallel:** after 2.2.

### Step 2.4: One amber and adaptive status colours (D2; C step 3, T findings 5 and 6)

**Files:** `DesignSystem/FDPalette.swift` (status pairs adaptive: working, success, danger, needsYou), `K/Theme.swift` (`FondationPalette.amber` aliases `FD.Status.needsYou`), `K/StatusCapsule.swift:37`, `DesignSystem/FDColor.swift` (`MStyle.warning`), the amber sites (`M/ShellViews.swift:773`, `I/MobileThreadSideChatsRow.swift:60`, `M/SettingsPagesSystem.swift:512`, and the rest of the 57 from `grep -rn "FondationPalette.amber"`), `contrast-known-debt.json`.

- [ ] Test first: `AccentLeakTests.oneAmber()` scans for `0xE8AD4A`, `0xFFB020`, `0xD97706`, `0xFFB900` outside `FDPalette.swift`. Expected FAIL. `ContrastTests` entries `fondation_working/done/removed/stop on light` must leave the debt list.
- [ ] Implement per D2; non-blocking warnings get secondary text plus `exclamationmark.triangle`.
- [ ] Verify: V-kit, V-mac, V-ios, V-widget; V-e2e G2, E3, C5; pairs `ios-approval`, `mac-sidebar`, settings providers, light and dark.
- [ ] Commit.

**Pixels:** yes. **Parallel:** with 2.2 after the overlap check. Not with 2.5 (hot files).

### Step 2.5: Contrast and theme completeness (T step 3b and 5)

**Files:** `DesignSystem/FDPalette.swift` (`textDim` all themes, Mac `textMuted`, `MStyle.danger` light `C70009`, accent text variants for Claude `C6613F`/Codex green `0B7A5F`, chevron 0.6 alpha, iOS `chip, chipStrong, control, popover, overlay, dangerSoft` themed for Atelier and Mono), `DesignSystem/Legacy/*` (AU, MThread, PaletteColor, ComposerDrawerStyle variants removed: those screens now follow the theme), `M/SettingsComponents.swift` (`navMuted` alpha), the 109 `textDim` call sites (each becomes `FD.Text.tertiary` or `FD.Text.disabled`), `contrast-known-debt.json`.

- [ ] Test first: empty `contrast-known-debt.json` except `disabled` (exempt decorative). Expected FAIL listing the remaining pairs.
- [ ] Apply the replacement values from T5 "Failures that matter most"; on `surface.selected`, tertiary text draws as secondary (T5 "Selected row rule").
- [ ] Verify: V-kit (debt list empty), builds; V-e2e G2, G3; pairs on all three themes, light and dark: Activity, thread cards, command palette, sidebar selected row, settings.
- [ ] Commit (two commits: palette values, then call-site split).

**Pixels:** yes. **Parallel:** alone (hot files and wide call-site set).

### Step 2.6: Layered Mac background and elevation (D5; P1-1, P2-4, P L1, L5, T finding 9)

**Files:** `DesignSystem/FDPalette.swift` (Mac dark canvas `#141415`, raised `#1C1C1E`; settings surface aligned to raised; `FondationPalette` warm ramp merged into the Atelier palette), `DesignSystem/FDEffects.swift` (`FD.Elevation` 0 to 4 per P section 4: level 1 raised fill plus hairline in light only, level 2 `.regularMaterial` plus 1 px top highlight, level 3 shadow `y 8 blur 24 black 18 %` light, dark at most 20 %), `M/FondationMacApp.swift` (window background), `M/RightSurface.swift`, `K/ApprovalCard.swift`, `I/MobileHomeContinueCard.swift`, `K/SharedViews.swift` cards, the 54 `.shadow(` and 92 raw material sites (`M/MacChrome.swift:604,1685`, `M/ShellNoProject.swift:171`, `M/SidebarLimitRing.swift:197`, `M/WorktreeLayoutApproval.swift:110`, `M/ServerBrowserPanel.swift:175`, `M/ComposerTimelineExtras.swift:1041,1127`, `M/SettingsProviders.swift:178`, `M/ThreadDrafts.swift:119`).

- [ ] Test first: lint categories `shadow` and `material` baselines set to 0 outside `FDEffects.swift` and `GlassSurface.swift`. Expected FAIL.
- [ ] Implement; a surface carries either a hairline or a shadow, never fill plus stroke plus shadow; never glass on glass.
- [ ] Verify: builds; V-e2e A1, B1, D1; pairs Mac thread, right panel, settings, popover, light and dark, on a light and a dark desktop wallpaper; iOS home bottom stack.
- [ ] Commit.

**Pixels:** yes. **Parallel:** after 2.5 (hot file).

### Step 2.7: Type scale and Dynamic Type (D6; P1-2, P L9, T finding 7, C finding 7)

Roles (P section 4, reconciled with T6 and C7.2): `display, title, headline, body, callout, footnote, caption, mono`. iOS maps to text styles with `relativeTo:`; Mac sizes 24, 17, 13 semibold, 13 (transcript 14), 12, 11, 10, 12 mono. No half-points, nothing under 10 pt Mac or 11 pt iOS.

Three commits:
- **2.7a Kit and cap.** `DesignSystem/FDType.swift`, `I/MobileType.swift:8-13` (cap per D6), `K/FondationUI.swift` (`FPill.font`, `FSectionHeader.titleFont`), `K/FStatusViews.swift`, `K/ApprovalCard.swift`, `K/StatusCapsule.swift`, `K/ThreadStatusStrip.swift`, `I/MobileSettingsKit.swift:102,149`.
- **2.7b iOS screens.** The 212 `.system(size:)` to roles (top: `MobileScreensReview`, `MobileThreadGit`, `MobileScreensConnection`, `MobileMiscFiles`, `MobilePRDetail`, `MobileMiscWorkflows`), composer at AX5 (P L8).
- **2.7c Mac screens.** Half-points and sub-10 pt sizes to roles, in order thread, sidebar, composer, settings, welcome (`SurfaceViews`, `WelcomeView`, `ActivityPages`).

- [ ] Test first: `DesignTokenLintTests.distinctFontSizesPerApp()` at most 8 per app; fails today (17 iOS, 28 Mac).
- [ ] Implement each commit; remove `debt: [dynamicType]` from G3 screens that pass.
- [ ] Verify: builds; V-e2e G1 (AX5), G3, C1, C2, C3; pairs at Large and AX5: approval, chats, home, settings, `mac-A1-empty`, Mac thread.
- [ ] Commit three times.

**Pixels:** yes. **Parallel:** 2.7b and 2.7c in parallel after 2.7a. Not with 2.8 (same view files).

### Step 2.8: Spacing and radius scale (D3; P2-1, T finding 8)

**Files:** `DesignSystem/FDLayout.swift` (add 20 and 48; `FD.Radius` iOS capsule, inner 8, row 12, card 19; Mac 6 controls, 8 rows and fields, 12 cards and popovers, 16 composer; all `.continuous`), view files with 10, 14 and other off-scale values (T section 3 "Value spread").

- [ ] Test first: lint `radius` baseline 0 outside `FDLayout.swift`; `padding`/`spacing` literals of 3, 5, 7, 9, 10, 10.5, 11, 13, 14 at 0. Expected FAIL.
- [ ] Snap per D3, file by file, highest counts first; review each file's pairs before the next.
- [ ] Verify: builds; V-e2e quick lane; pairs for every screen in the quick set plus the files touched.
- [ ] Commit per batch (Kit, Mac, iOS).

**Pixels:** yes, small. **Parallel:** after 2.7; the three batches in parallel.

### Step 2.9: Motion governed (P1-6, P L6, T finding 10)

**Files:** `K/Motion.swift` (retune: `press` easeOut 0.12 scale 0.97, `fade` easeInOut 0.18, `snappy` spring 0.28 damping 1.0, `panel` spring 0.35 damping 1.0, `momentum` spring 0.3 damping 0.8 with gesture velocity, `success` spring 0.3 damping 0.75, `looping` at least 4 s; `bounce` kept as an alias of `momentum`), `K/FondationUI.swift` (`FInlineErrorBody`), remaining raw curves (`M/NewBotSheetView.swift`, `M/SidebarAccountBar.swift:174,263`, `M/MacAttachmentTray.swift:52,90`, `I/MobileShell.swift:127,135`, `I/MobileThreadB1Outbox.swift:152,160,195`, `I/MobileWhatsNew.swift:143,146` and the rest), `I/MobileScreensBrandMark.swift:146-165` (idle glow pulse stops while the composer rests; breathing kept only as the working indicator).

- [ ] Test first: lint `animation` baseline 0 outside `Motion.swift` (allowlist: dictation level `linear(0.08)`). Expected FAIL. `HapticsTests` unchanged.
- [ ] Migrate; haptics fire on the frame of their visual.
- [ ] Verify: builds; V-e2e C1, F3, H3; screen recording of send, approve, open panel, swipe at 0.25x on Mac and iPhone; same with Reduce Motion on (everything falls back to `fade`).
- [ ] Commit.

**Pixels:** timing only. **Parallel:** after 2.11 (shares `MobileScreensBrandMark.swift`); parallel with 2.10 if the overlap check is empty.

### Step 2.10: Empty, loading and error template (P1-4, P L2)

**Files:** `K/FondationUI.swift` (`FEmptyState`: symbol, title, one line, one primary action, optical center; new `FLoadingRows(count:rowHeight:)` appearing after 150 ms), `I/MobileChatsList.swift:472-500` (env unavailable: header kept, no magic paddings), `K/SurfaceViews.swift:230` (right panel "No changes"), Mac running turn in `M/MacChrome.swift`, `K/ThreadLoadFailedView.swift`.

- [ ] Test first: `FondationUITests.emptyStateHasOneAction()` (an `FEmptyState` with two actions does not compile: single `action` parameter); E2E A1 `fd.empty.addProject` still present.
- [ ] Implement and apply to the four screens.
- [ ] Verify: builds; V-e2e A1, A2, H1; pairs env unavailable (iOS), right panel empty, running turn (Mac), thread load failed.
- [ ] Commit.

**Pixels:** yes. **Parallel:** with 2.9 after the overlap check (`FondationUI.swift` is shared with 2.9's `FInlineErrorBody`: run 2.9's Kit part first or serialize).

### Step 2.11: Own identity (D4; P2-6, P L10)

**Files:** `K/FondationTheme.swift:14-30` (titles "Fondation", "Atelier", "Mono"; subtitles without product names), `K/UIMode.swift:30`, `K/Theme.swift:3` (comment), `I/MobileScreensBrandMark.swift:89`, `I/MobileHome.swift` ("Claude style" wording), the Mac and iOS Appearance pages, any other UI string from the search below.

- [ ] Test first: `IdentityWordingTests.noOtherProductNameInUIStrings()` scans string literals in view files for other product names, `Anthropic`, `Claude style`, and `Claude`/`Codex` inside theme titles or subtitles. Allowlist: provider identifiers and provider display names in model and account code. Expected FAIL.
- [ ] Change the copy; raw values `claude`, `codex` unchanged, the default theme id read as before.
- [ ] Verify: builds; V-e2e A1, G2; pairs settings Appearance (Mac, iOS), Advanced mode toggle row.
- [ ] Commit.

**Pixels:** yes (text). **Parallel:** with 2.1.

### Step 2.12: Platform parity and micro-details (P1-7, P2-2, P2-3, P2-5, P C5, C6, C9, C12, C13, P L8)

**Files:** `I/MobileComposerViews.swift:207-218`, `I/MobileShell.swift:876-881` (use `ComposerSendTarget.displayModel`), message action rows on both apps (order: copy, branch, read aloud, share or reply, time), `I/MobileNativeRoot.swift:191-203,701-706` (`arrow.triangle.pull` with fill state), `I/MobileMiscWelcome.swift`, `I/MobileScreensBrandMark.swift:24-38` (one centered hierarchy), `M/WelcomeView.swift` and `M/WelcomeSetupChecklist.swift:162` (one "Choose folder…" entry, checklist and numbered steps merged so every step stays reachable once; "Start" inside the window), Mac sidebar row (`M/FondationMacApp.swift` ~1560-1640: title wins, status becomes a dot when short), `I/MobileBanners.swift` (toast clears the nav bar), `I/QRScannerView.swift:55-81` (app field style, `FInlineError`), `I/MobileScreensReview.swift` (aligned diff gutters).

- [ ] Test first: E2E checks in A5 (same model label string on Mac and iPhone) and A1 (one `Choose folder` button, `Start` frame inside the window bounds). Expected FAIL.
- [ ] Implement, one commit per item group (labels and actions; tab bar; onboarding; micro-details).
- [ ] Verify: builds; V-e2e A1, A3, A5, D1, G1; pairs `mac-A1-empty`, iOS sign-in light and dark, `ios-G1-AX5`, `ios-pairing`, `mac-sidebar`, tab bar crop.
- [ ] Commit per group.

**Pixels:** yes. **Parallel:** after 2.3, 2.6, 2.7 (shares their files).

### Step 2.13: Settings in the native Mac Settings window (P1-8, P L5)

**Files:** `M/FondationMacApp.swift:189,477`, `M/SettingsView.swift`, `scripts/e2e-user/lib/mac.mjs` and scenarios that open settings.

- [ ] Test first: E2E A2 and G4 open settings through the Settings scene (Cmd+,) and find `fd.settings.*` ids in a window titled Settings. Expected FAIL.
- [ ] Move pages into the `Settings` scene with toolbar tabs; keep every page, search, deep link and the `FONDATION_SETTINGS_PAGE` hook working (the in-window sheet hook maps to opening the scene).
- [ ] Verify: V-mac; V-e2e A2, G4, plus every scenario that touches settings; pairs `mac-A2-paired`, settings pages.
- [ ] Commit.

**Pixels:** yes. **Parallel:** alone, last of the phase.

---

## Phase 3: Component library (12 steps)

Every component lives in FondationKit, takes a required accessibility label or visible title, sets ids through `fID`, and owns pressed, disabled (`FMetrics.disabledOpacity` 0.4), loading, focus, hover and selected states. APIs are those of C section 7.3. Each step migrates call sites behind wrappers first, then deletes the old type once it has zero call sites.

### Step 3.1: `fID` and the id contract

**Files:** `K/FondationUI.swift` (`View.fID(_ id: String, value: String? = nil)` wrapping `accessibilityIdentifier` and `e2eMarker`), `scripts/e2e-user/CONTRACT.md` (the 15 missing `fd.*` ids, C 5.2), lint in `DesignTokenLintTests` (`accessibilityIdentifier(` only inside `fID`; non-`fd.*` schemes counted with a baseline of 67 that only falls).
- [ ] Test first: `idsUseFID()` lint, failing with today's count. Then migrate. Verify: V-kit, builds, `node scripts/e2e-user/run.mjs --lane quick`. **Pixels:** none. **Parallel:** first, alone (touches id sites everywhere).

### Step 3.2: Approvals everywhere (C steps 6 and 7)

**Files:** `K/ApprovalCard.swift` (`ApprovalActions(size: .regular | .row)`, 44 pt on iOS, 28 pt trailing on Mac, `isSending`, Mac Cmd+Return Allow and Esc Not now when focused or latest), `I/MobileBotTodayTab.swift:208-226` ("Not now" not destructive, `fd.approval.*`), `M/BotTodayTab.swift:262`, `M/BotPage.swift:332` (retire the global monitor if the shortcut covers it), `K/DeviceConnectors.swift:938-942`, `M/SettingsRemoteDesktop.swift:50-51`, `K/TimelineMcpCards.swift:486`, `K/MobileThreadLinkRequest.swift:89`, `M/AccountConnectSettingsPage.swift:448-452`, `I/MobileAccountScreens.swift:446`, `M/WorktreeLayoutApproval.swift:70-120`, `M/SidebarAccountBar.swift:99,794`, `K/NoticeModel.swift:65` (strings from `ApprovalWords`).
- [ ] Test first: `ApprovalVerbsTests.everyApprovalUsesApprovalActions()` source scan for `Button("Allow`, `"Deny"`, `"Approve"` outside `ApprovalCard.swift`. Verify: V-kit, builds; V-e2e C1 to C6, G4, A2. **Pixels:** yes. **Parallel:** wave 1 with 3.6 and 3.10.

### Step 3.3: Status renderers (C steps 4 and 5)

**Files:** `K/FStatusViews.swift` (`FStatusMark` with the working animation, `FStatusLabel` adopted), `M/SidebarThreadStatus.swift:36-80`, `I/MobileChatsOrganized.swift:235-255`, `I/MobileChatsList.swift:89-118` (keyed by `FStatus`, not label strings), `I/MobileBotPhone.swift:189`, the status-dot sites in C section 4 except `M/SettingsComponents.swift` (`SStatusDot` moves in 3.8) and `M/BotPage.swift` (moves in 3.7); `K/StatusCapsule.swift` and `K/ThreadStatusStrip.swift` become one `FStatusCapsule`; `I/MobileConnectionPresence.swift:255`, `I/MobileScreensConnectionNotice.swift:99`.
- [ ] Test first: `FStatusViewsTests` cases for each mark and size; lint "no `Circle().fill` under 10 pt in views" baseline 67 to 0. Verify: builds, V-widget; V-e2e A5, B2, B4, H2, E3 (`fd.thread.status`, `fd.sidebar.thread.*` values unchanged). **Pixels:** yes. **Parallel:** wave 2 with 3.8.

### Step 3.4: Errors (C step 8)

**Files:** `K/FErrorParts.swift` (`FFieldError`), the 39 raw `Text(error)` sites (C section 4), one commit per area: Mac settings, accounts, PR sheets, chats list, thread panels, Kit cards.
- [ ] Test first: lint "`Text(` of a variable named `*error*` with a danger colour" baseline 39 to 0. Verify: builds; V-e2e A1, A3, B7. **Pixels:** yes. **Parallel:** wave 3 with 3.9.

### Step 3.5: One banner and one notice surface (C steps 9 and 10)

**Files:** create `K/FBanner.swift`; `M/ShellViews.swift:41,180`, `I/MobileBanners.swift:6`, `K/NoticeViews.swift:163`, `K/AppNoticeViews.swift:365`, `M/FondationMacApp.swift:3696`, `I/MobileShell.swift:2088`, `I/FondationMobileApp.swift:88`, `M/Toasts.swift:104`. Recommendation for the host: keep `NoticeSurfaceHost` (newer, carries `AppNoticeCard`), fold `NoticeBannerHost` placements into it.
- [ ] Test first: `fd.error.card` present on danger banners (E2E B4); only one notice host mounted per window (source scan). Verify: builds; V-e2e B4, E2b, E3, C5. **Pixels:** yes. **Parallel:** wave 4 alone (`MobileShell`, `FondationMacApp`).

### Step 3.6: Toasts (C step 19)

**Files:** `K/FToastCenter.swift` (kinds info, success, failure, loading; one action), `M/Toasts.swift`, `M/CloneToasts.swift`, `I/MobileActionFeedback.swift`.
- [ ] Test first: `FToastCenterTests` (queue, replace, action). Verify: builds; V-e2e F1. **Pixels:** small. **Parallel:** wave 1. (`M/Toasts.swift:104` belongs to 3.5: 3.6 leaves that line.)

### Step 3.7: Buttons, icon buttons, press styles, focus (C step 11, C 5.1, C 6.2 targets)

**Files:** create `K/FButton.swift` (`FButton`, `FIconButton` with a required label, `FPressStyle(.row/.capsule/.tile)`, built on `FDButtonStyles`); `M/SettingsComponents.swift` (`SButton`, `SIconButton`), `M/MacChrome.swift:764`, `K/SurfaceViews.swift:14` (`PanelIconButton`), `I/MobileShell.swift:2428`, `M/BotPage.swift`, the 24 press-style owners (C section 2), the 6 `focusEffectDisabled` sites, `isSelected` in `FSegment` (`M/ComposerControls.swift:1057`), `PanelIconButton(active:)`, `FIconButton(active:)`. iOS hit areas 44 pt (`MSInfoButton`, `MobileErrorBanner` buttons, `MThreadCopyButton`, `MobilePermissionChip`).
- [ ] Test first: `FondationUITests` (label is a required init parameter, compile-time); lint `focusEffectDisabled` 0, `buttonStyle(.plain)` baseline 414 that only falls. Verify: builds; V-e2e G3, G4; `mac-ax dump` shows focus and `isSelected`. **Pixels:** yes. **Parallel:** wave 5 alone (widest file set).

### Step 3.8: Settings core and native controls (C steps 12 and 15)

**Files:** create `K/FSettings.swift` (`FGroup`, `FSettingsRow`, `FSwitchRow` on native `Toggle`, `FSegmented(.native | .glass)`, `FSearchField`); `M/SettingsComponents.swift` (incl. `SStatusDot` to `FStatusMark`), `I/MobileSettingsKit.swift`, `M/ActivityPages.swift:1904,2782` (`AUSegmented`, `AUSwitch` with label and toggle trait), `M/ComposerControls.swift:1044`, `M/ModelPickerMinimal.swift`, `I/MobileNativeTabs.swift:596`, `I/MobileUsage.swift:665`, `M/BotWorkspaceSection.swift:283` (adds `fd.bot.segments`), `I/MobileBotWorkspace.swift:278`, `M/SettingsNavCards.swift:122`, `M/SettingsVoiceExtras.swift:199`, `M/SettingsProviderEditors.swift:201`.
- [ ] Test first: `FondationUITests` for `FSwitchRow` accessibility (label, value, toggle trait); AX tree `isSelected` on segments. Verify: builds; V-e2e B7, G1, G3, G4. **Pixels:** yes. **Parallel:** wave 2 with 3.3.

### Step 3.9: Pills, chips, label pills, avatars (C step 13)

**Files:** `K/FondationUI.swift` (`FPill(tint:)`, `FChip`, `FLabelPill`), `K/FAvatar.swift`; `M/BotPage.swift:442`, `I/MobileBotsList.swift:505`, `M/PullRequestDetailPage.swift:62`, `I/MobileMiscIssues.swift:79,92`, `I/MobilePRShared.swift:129,155`, `M/SidebarAccountBar.swift:362`, `M/MacChrome.swift:5,792`, `I/MobileShell.swift:2451`, `K/RemoteDesktopView.swift:798`.
- [ ] Test first: `BotAvatarTests` extended to `FAvatar` kinds. Verify: builds; V-e2e B1, D2; pairs bots list, PR detail, sidebar footer. **Pixels:** small. **Parallel:** wave 3 with 3.4 (3.4 must skip `MobileMiscIssues.swift` error sites until 3.9 lands, or the two serialize).

### Step 3.10: Kit timeline cards merged (C step 16)

**Files:** `K/MobileThreadCards.swift`, `K/MobileThreadARequestCards.swift`, `K/TimelineRequestCards.swift`, `K/TimelineMachineCards.swift`, `K/SharedViews.swift:1202`, `K/MobileMcpSignIn.swift`. One card per request type with platform layout; `MThread` legacy tokens and `MThreadButton`/`MThreadCopyButton` retired. `K/TimelineMcpCards.swift` and `K/MobileThreadLinkRequest.swift` move after 3.2 lands.
- [ ] Test first: Kit snapshot-free test that each request kind maps to exactly one card type (`TimelineCardKindTests`). Verify: V-kit, builds; V-e2e B1, C6, H1, H3. **Pixels:** small. **Parallel:** wave 1 (skips the two files owned by 3.2, then a follow-up commit after wave 1).

### Step 3.11: Empty and loading adoption, Mac/iOS twins (C steps 14, C 3.1)

**Files:** the 15 custom empty views and 8 skeletons (C section 2) to `FEmptyState`/`FLoadingRows`; twin pairs to one Kit view each: bot status text, `BotTag`, Today button, workspace segments (done in 3.8), number field, pause button, issue card, missing workspace card, limits skeleton and bar, progress ring, scroll-to-end, dictation waveform, theme and indicator pickers. Attachment chips keep two views (different interaction) and share the model and remove-button accessibility. Lists with row actions get the matching trailing swipe (C 6.2), mirroring their context menu.
- [ ] Test first: lint "types named `Mobile<X>` with a Mac `<X>` or `Mac<X>` twin" baseline 60 that falls to the justified list. Verify: builds; V-e2e A1, H1, F3, plus the quick lane. **Pixels:** small. **Parallel:** wave 6, split by pair (each pair is file-disjoint).

### Step 3.12: Close

**Files:** `design-token-baseline.json` (colours, motion, shadow, material at 0; allowlist documented for categorical palettes), deprecated shims `FStyle`, `MStyle`, `SettingsColors`, `FondationPalette`, legacy files deleted once they have zero call sites, `K/FondationUI.swift` header pointing at `DesignSystem/`.
- [ ] Test first: `DesignTokenLintTests.noDeprecatedTokenUse()` at 0. Verify: full V-kit, V-mac, V-ios, V-widget, `node scripts/e2e-user/run.mjs --lane nightly`, full ref set compared to `2026-12-19-ds-baseline` and archived as `design/e2e/<date>-ds-after/`, one side-by-side Mac and iPhone video (send, approve, fail and retry, swipe, open Changes). **Pixels:** none. **Parallel:** alone, last.

---

## Parallel groups

Rule: two steps run in parallel only if `comm -12 <(sort filesA) <(sort filesB)` is empty and neither writes a hot file the other writes. Run the check before launching; when it is not empty, serialize.

| Phase | Wave | Steps in parallel |
|---|---|---|
| 0 | 0-A | 0.1, 0.3, 0.5 |
| 0 | 0-B | 0.2 (after 0.1), with 0.3 and 0.5 if still running |
| 0 | 0-C | 0.4 alone |
| 1 | 1-A | 1.1 alone |
| 1 | 1-B | 1.2, 1.3, and the eight 1.4 palette commits |
| 1 | 1-C | 1.5 Kit, 1.5 Mac, 1.5 iOS |
| 1 | 1-D | 1.6 Kit, 1.6 Mac, 1.6 iOS |
| 2 | 2-A | 2.1, 2.11 |
| 2 | 2-B | 2.2, 2.4 (after overlap check) |
| 2 | 2-C | 2.3 alone |
| 2 | 2-D | 2.5 alone |
| 2 | 2-E | 2.6 alone |
| 2 | 2-F | 2.7a, then 2.7b and 2.7c |
| 2 | 2-G | 2.8 Kit, Mac, iOS |
| 2 | 2-H | 2.9, 2.10 (Kit part of 2.9 first) |
| 2 | 2-I | 2.12, then 2.13 |
| 3 | 3-A | 3.1 alone |
| 3 | 3-B | 3.2, 3.6, 3.10 |
| 3 | 3-C | 3.3, 3.8 |
| 3 | 3-D | 3.4, 3.9 |
| 3 | 3-E | 3.5 alone |
| 3 | 3-F | 3.7 alone |
| 3 | 3-G | 3.11 pairs in parallel |
| 3 | 3-H | 3.12 alone |

## Coverage map (audit item to step)

| Audit item | Step |
|---|---|
| P section 0 bench (blank Mac, dark light, sign-in refs, no Mac light), P0-6 | 0.1, 0.2, 0.4 |
| T step 0 lint and contrast tests | 0.3, 0.5 |
| T findings 1 to 4 (13 palettes, unthemed palettes, default theme fast path, iOS roles) | 1.1, 1.3, 1.4, 1.5, 2.5 |
| T finding 5, P L3 (contrast 49/131, onAccent) | 0.5, 2.2, 2.5 |
| T finding 6, P C1, P0-1 (accents) | 2.1 |
| C finding 3, D2 (ambers) | 2.4 |
| P C2, P0-2 (primary button) | 2.2, 3.7 |
| P C3, C4, C8, C11, P0-3/4/5, P L4, P1-3, P1-5 (one signal per state) | 2.3 |
| P C7, L1, L5, P1-1, P2-4, T finding 9 (background, elevation, materials, opacity) | 1.6, 2.6 |
| T finding 7, C finding 7, P C10, L9, P1-2, D6 (type, Dynamic Type) | 1.6, 2.7 |
| T finding 8, P2-1, D3 (spacing, radius) | 1.6, 2.8 |
| T finding 10, P L6, P1-6 (motion) | 1.6, 2.9 |
| P L2, P1-4, C step 14 (empty, loading) | 2.10, 3.11 |
| P L10, P2-6, D4 (identity) | 2.11 |
| P C5, C6, C9, C12, C13, L8, P1-7, P2-2, P2-3, P2-5 (parity, micro-details) | 2.12 |
| P1-8 (native Settings) | 2.13 |
| C finding 1 and unused types | 1.2, 3.3, 3.11 |
| C finding 4 (status dots) | 3.3 |
| C finding 5 (approval bypasses) | 3.2 |
| C finding 6 (errors, banners, notice hosts) | 3.4, 3.5 |
| C finding 8 (controls, press, disabled) | 3.7, 3.8 |
| C finding 9 (60 twins, two card families) | 3.10, 3.11 |
| C finding 10 (ids, focus rings, keyboard approvals) | 3.1, 3.2, 3.7 |
| C 6.2 (44 pt targets, swipe actions, Not now destructive) | 3.2, 3.7, 3.11 |
| P L7 (haptics) | kept; checked in 2.9 |
| T open decision 1 (`FStyle.text` body grey) | 1.5 keeps it as `FD.Text.body`; merged into primary in 2.5 only if the pairs show no loss |
| T open decision 3 (settings surface) | D5, 2.6 |
| T open decision 5 (switch follows accent) | D1, 2.1 |
