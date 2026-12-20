# Design system audit: tokens layer (Mac, iOS, FondationKit)

Date: 2026-12-19. Branch `feat/bots`, after d0e3cc60. Read-only audit, no code changed.
Scope: `apple/Apps/FondationMac`, `apple/Apps/FondationMobile`, `apple/Packages/FondationKit` (with `FondationWidgetCore`).
Method: source reading, a literal scanner over every `.swift` file (Tests and Tools excluded, token definition files excluded from the "literal" counts), and a WCAG 2.x contrast script over every text token in light and dark. Scripts are reproducible from the rules given in each section.

## 0. Summary: the 10 findings that matter

| # | Finding | Impact |
|---|---|---|
| 1 | Colors have **one shared theme model** (`ThemePalette`, `FondationThemeStore`) but **13 parallel palettes** read or bypass it: `FStyle`, `MStyle`, `SettingsColors`, `OnbColor`, `PaletteColor`, `ComposerDrawerStyle`, `AU`, `MThread`, `FondationPalette`, `BotProactiveStyle`, `AutomationColors`, `HealthPalette`, `CWColor`. | Same intent, many values; fixes (like d0e3cc60) land in one palette and miss the others. |
| 2 | `AU` (351 uses, Mac Activity pages), `MThread` (89 uses, Kit thread cards), `ComposerDrawerStyle` (66), `PaletteColor` (43) and most of `OnbColor` (147) **ignore the Claude and Codex themes**: they return fixed default hex values. | Those screens stay default grey/blue under Claude or Codex. |
| 3 | The default theme has **no palette**: every `FStyle.*` and `MStyle.*` token carries its own fallback hex pair (fast path `themed(...) ?? literal`). `ThemePalette.fondationDark/fondationLight/fondationMobile` exist "for previews only" and already drift from the live values (e.g. palette `selectedRow` 0x383839 vs live accent mix). | Two sources of truth for the default theme. |
| 4 | iOS `MStyle.chip`, `chipStrong`, `control`, `popover`, `dangerSoft`, `overlay`, `inverseFg`, status colors are **not themed**: under Claude dark a chip is the default #1F1F1F on a #262624 canvas. | Visual mismatch on themes, and contrast is unchecked there. |
| 5 | Contrast: **49 of 131 text pairings fail 4.5:1**. Worst: `textDim` in every theme (1.94 to 3.88), Mac dark `textMuted` on the selected row (3.04) and pill (4.27), Fondation status constants used as text in light mode (`FStyle.removed` 3.30 on white, 84 uses; `FStyle.done` 1.95), `MStyle.tertiary` under Claude/Codex (2.19 to 3.65). | WCAG AA failures still live after d0e3cc60. |
| 6 | Six different "accent blue" values: AccentPalette indigo `4353D6/8EA5FD`, `fondationDark.accent 346BF1`, `OnbColor.accent 356AF4`, `SettingsColors.switchOn 2A6FDB/2B71D6` (does not read `AccentStore`, contrary to the AccentPalette.swift header), `MThread.primary 346BF1/1B4ED8`, `AU.blue 2D61E8`. | User accent choice is ignored on switches, onboarding, Activity and thread cards. |
| 7 | Typography: 35 distinct point sizes, about 4 580 raw sizes in views (Mac 1 899, iOS 1 747, Kit 934). Mac `SFont.ui` (553) and `.system(size:)` (1 349) coexist; iOS has 212 raw `.system(size:)` that bypass Dynamic Type next to 1 571 `.scaled(...)`. Only `MSType` (iOS, 225 uses) is a role scale. | No shared type ramp; G3 still carries `debt: [dynamicType]`. |
| 8 | Spacing and radius have tokens (`FMetrics`, `MSMetrics`, `MSRadius`) but they cover row metrics only: 40+ distinct spacing values in 7 247 `padding`/`spacing` literals and 26 distinct radii in 830 `cornerRadius` literals. `MSRadius.card`, `MSMetrics.hig.radius` and `FMetrics.cornerRadius` are the same 19 pt three times. | Rhythm drifts screen to screen (3, 5, 7, 9, 10.5, 11, 13 all present). |
| 9 | Opacity, shadows and materials have **no tokens**: about 1 030 `.opacity(0.x)` literals with 40+ distinct values, 54 hand-made `.shadow(...)`, 92 raw material or `glassEffect` calls next to `fondationGlass` and `GlassOpacity`. | Veils and elevations differ per screen and per platform. |
| 10 | Motion: `FMotion` is the documented single source, but the **Mac uses it 0 times** (102 raw curves) and FondationKit itself has 61 raw curves (e.g. `FInlineErrorBody` in FondationUI.swift uses `.snappy(duration: 0.2)`). iOS reads it under the alias `MobileMotion` (121 uses) but still has 47 raw curves (19 in MobileShell.swift). Haptics is clean: no direct UIKit generator outside Haptics.swift. | Reduce Motion is not honored on the Mac curves and on raw iOS ones. |

## 1. Token sources

| Category | Source (file) | Shape | Platforms | Uses |
|---|---|---|---|---|
| Theme model | `Kit/FondationTheme.swift`: `FondationThemeID`, `ThemePalette` (24 fields), `FondationThemeStore`, `FStyle.accent/onAccent/sendFill/sendGlyph/heading/status` | struct of `UInt32`, observable store | both | n/a |
| Colors, Mac + Kit | `Kit/FStyle.swift`: `enum FStyle`, 30 functions `(ColorScheme) -> Color` + 7 constants (`claude`, `working`, `done`, `added`, `removed`, `stop`, `surfaceDark`, `cardDivider`) | functions taking `ColorScheme`, fast-path literals | Mac, Kit (and 271 iOS uses) | 2 703 |
| Accent | `Kit/AccentPalette.swift`: `AccentPalette` (8 palettes), `AccentMath`, `AccentStore`, `FStyle.accentSoft/focusRing/accentHex` | | both | |
| Diff colors | `Kit/DiffColors.swift`: `DiffColorChoice`, `FStyle.diffAdded/diffRemoved` | setting-driven | both | |
| Colors, iOS | `Mobile/MobileColors.swift`: `enum MStyle` (26 tokens), `MobileDynamicColor` | static dynamic `Color` (UIColor provider) | iOS | 2 607 |
| Status | `WidgetCore/FStatus.swift`: `FStatus` (word, symbol, tone, needsYou amber `9C5B00/E0A030`) + `Kit/FStatusViews.swift` | enum | both + widgets | 82 |
| Tone | `Kit/FondationUI.swift`: `FTone` (system colors + amber + proactive pink) | enum | both | 10 |
| Legacy palette | `Kit/Theme.swift`: `FondationPalette` (Anthropic warm paper, own status colors) | functions + constants | both | 206 |
| Local palettes | Mac `SettingsComponents.swift` `SettingsColors` (32 fns, 677 uses), `WelcomeView.swift` `OnbColor` (147), `AddProjectSheet.swift` `PaletteColor` (43), `ComposerTriggers.swift` `ComposerDrawerStyle` (66), `ActivityPages.swift` `AU` (351); Kit `MobileThreadCards.swift` `MThread` (89), `BotProactiveStyle` (24), `AutomationColors` (22), `HealthPalette` (19), `AccountProviderStyle` (19), `BotStyle` (8), `GuestStyle` (4); iOS `Shared/CustomWidgetRenderer.swift` `CWColor` (24) | ad hoc | | |
| `mutedDecor` | `MStyle.mutedDecor` (`6E6E6E/838383`), strokes only | | iOS | 7 |
| Typography | Mac `FStyle.body/small/mono` (FStyle.swift), `SFont.ui` + `SText` (SettingsComponents.swift:561); theme `FStyle.heading` (serif for Claude) and `FStyle.status` (mono for Codex); Kit `FPill.font`, `FSectionHeader.titleFont/footerFont`, `AppFonts`, `MarkdownTextStyle`; iOS `Font.scaled` (MobileType.swift), `MSType` (MobileSettingsKit.swift), `MobileTextStyle`, `CWFont` | | | SFont 572, MSType 225, FStyle.small 100 |
| Spacing | `FMetrics` (FondationUI.swift, Mac/iOS `#if`), `MSMetrics` (iOS), `MobileRowMetrics`, `MobileChatRowMetrics`, `MobileTimelineMetrics`, `ThreadRowLayout`, `SidebarRowLayout`, `BotSettingsLayout`, `QuestionFormLayout`, `ThreadDetailsLayout`, `ComposerDrawerStyle.inset/overlap` | constants | | FMetrics 33, MSMetrics 155 |
| Radius | `FMetrics.cornerRadius` (10 Mac, 19 iOS), `MSRadius.card` 19 / `inner` 8 (MobileType.swift), `MSMetrics.appIconRadius` 8 / `innerRadius` | constants | | 23 + 33 |
| Shadows | none | | | |
| Materials | `fondationGlass` (GlassSurface.swift), `GlassOpacity` (Mac setting), `DeviceGlass` (DeviceLive.swift) | modifiers | | 15 + 13 |
| Opacity | none (only alpha baked into `MStyle.borderSubtle` 0.7, `MStyle.chevron` 0.42, `FStyle.controlFg` 0.8, `SettingsColors` veils) | | | |
| Motion | `Kit/Motion.swift` `FMotion` (snappy 0.28, spring 0.3/0.12, bounce 0.35/0.3, panel 0.32, fade 0.18, looping, pick); iOS `typealias MobileMotion = FMotion` (MobileZoomTransitions.swift:28) | | | FMotion 0, MobileMotion 121 |
| Haptics | `Kit/Haptics.swift` `Haptics` (6 levels, 8 moments, `.haptic` modifiers) | | iOS (no-op Mac) | 67 |

## 2. Duplicates (same value or same intent in several places)

### Colors

| Intent | Definitions found (dark / light) |
|---|---|
| Primary text | `FStyle.fg` F5F5F5/0A0A0A, `FStyle.text` E2E2E2/1A1A1A, `FStyle.textStrong` F9F9FB/000000, `MStyle.fg` F5F5F5/0A0A0A, `SettingsColors.strong` ECECEC/1A1A1A, `OnbColor.strong` F5F5F5, `AU.fg` F5F5F5/0A0A0A, `MThread.fg` F5F5F5/27272A, `ComposerDrawerStyle.text` F5F5F5/0A0A0A |
| Secondary text | `FStyle.fgMuted` A1A1A1/636363, `FStyle.textMuted` 8A8A8B/6E6E6E, `MStyle.muted` 9E9E9E/5E5E5E, `SettingsColors.muted` 9E9E9E/6B6B6B, `OnbColor.muted` A1A1A1, `AU.muted` A1A1A1/636363, `MThread.secondaryFg` 838383/6F6F79, `ComposerDrawerStyle.secondary` A1A1A1/636363 |
| Tertiary text | `FStyle.textDim` 6A6A6A/9A9A9A, `MStyle.tertiary` 8A8A8A/6B6B6B, `MThread.tertiaryFg` 818181/6F6F79, `OnbColor.footer` A1A1A1@0.7, `PaletteColor.subtitle` A1A1A1@0.7 |
| Decorative grey | `MStyle.mutedDecor` 838383/6E6E6E, `MStyle.chevron` 818181@0.42, `SettingsColors.navMuted` muted@0.85 |
| Canvas | `FStyle.canvas` 000000/FFFFFF, `MStyle.screen` 0A0A0A/FFFFFF, `SettingsColors.window` 1D1D1D/FFFFFF, `FondationPalette.contentBg` 0D0D0C/FAF9F5, `PaletteColor.panel` 010101 |
| Card | `FStyle.cardBg` 0C0C0C, `FStyle.surfaceDark` 0C0C0C (same), `MStyle.card` 111111/FAFAFA, `MThread.cardAlt` 111111/FCFCFC, `AU.card` 111111, `SettingsColors.card` 232323/FAFAFA, `SettingsColors.themeCard` 242424/F7F7F7, `FondationPalette.surfaceCard` 151514 |
| Grouped card | palette `groupedCard`, `MStyle.groupedCard` 1A1B1B/F2F2F3, `MThread.grouped` 1A1B1B/F4F4F5 |
| Field | `FStyle.composerBg` = `FStyle.newComposerBg` (identical bodies), `FStyle.fieldBg`, `SettingsColors.field` 262626/F2F2F2 |
| Hairline / border | `FStyle.border`, `divider`, `hairline`, `panelDivider`, `cardDivider`, `cardBorder`, `composerBorder`, `newComposerBorder`, `fieldBorder`; `MStyle.border`, `borderSubtle` (both read palette `divider`); `MThread.border/borderSubtle`; `FondationPalette.hairline/strongBorder`; `SettingsColors.hairline/rowDivider/divider/headerDivider/cardBorder/navBorder/panelBorder/fieldBorder/fieldBorderTop`; `AU.hairline/controlBorder`; `ComposerDrawerStyle.outline`; `FGroupBackground` stroke `primary@0.07` |
| Accent | `FStyle.accent`, `MStyle.primary`, `SettingsColors.switchOn` (fixed blue on the default theme), `OnbColor.accent` (356AF4 on the default theme), `MThread.primary/primaryText`, `AU.blue`, `FTone.accent` (`.accentColor`), `ThemePalette.fondation*.accent` 346BF1 |
| Accent soft | `FStyle.accentSoft` and `MStyle.primarySoft`: same formula copied |
| On accent | `FStyle.onAccent`, `MStyle.onPrimary`, `OnbColor.onAccent`, `SettingsColors.switchThumbOn` |
| Danger | `FStyle.removed` E5646B, `FStyle.stop` D9453F, `MStyle.danger` FF6467/E7000B, `FondationPalette.diffRed` E55A5E, `FTone.danger` `.red`, `FStatus` `.red` |
| Success | `FStyle.done` = `FStyle.added` 7DCA96, `FondationPalette.doneGreen` 45C983, `MStyle.emerald` 5EE9B5/007A55, `OnbColor.ready` 00D492, `BotProactiveStyle.green` 22C55E, `FTone.success` `.green` |
| Working / info | `FStyle.working` 7186D0, `FondationPalette.workingBlue` 5EA0F7, `MStyle.sky` 00BCFF/006DAE, `BotProactiveStyle.blue` 3B82F6 = `DiffColorChoice` blue |
| Amber | `FStatus.needsYouHex*` 9C5B00/E0A030, `MStyle.warning` 9C5B00/FFB900, `FondationPalette.amber` E8AD4A, `FTone.warning` `.orange`, `SettingsColors.highlight` C9A227/FFD84D |
| Claude coral | `FStyle.claude` = `FondationPalette.terracotta` = `claudeDark.accent` D97757 |
| Hex helpers | `FStyle.hex`, `MobileDynamicColor.uiColor`, `FStatus.rgb` + `FStatus.adaptive`, inline NSColor in `SettingsColors.switchOn/switchThumbOn`, `CWColor.hex`, `AutomationColors.hex` |

### Other categories

| Category | Duplicates |
|---|---|
| Typography | Mac caption: `FPill.font` 11 medium, `SFont.ui(11)`, `.system(size: 11)` (532 raw 11 pt). Body: `FStyle.body` 14 (5 uses) vs `SFont.ui(14)` vs `.system(size: 14)` (629). Small: `FStyle.small` 12.5 vs raw 12.5 (167). iOS body: `MSType.body` 16 vs raw `.scaled(16)` and `.system(size: 16)`. Section header: `FSectionHeader.titleFont` vs `MobileSectionTitleStyle` (MobileChatsHeader.swift:11). |
| Spacing | Row padding: `FMetrics.hPadding` = `MSMetrics.hig.hPad` = `textInset` = `footerInset` = `separatorTrailing`. `MSPage.spacing` 10.5 = `MSMetrics.rowIconGap` 10.5. |
| Radius | 19 pt: `FMetrics.cornerRadius` (iOS), `MSRadius.card`, `MSMetrics.hig.radius`. 8 pt: `MSRadius.inner`, `MSMetrics.appIconRadius`, `MSMetrics.innerRadius`. |
| Glass | `fondationGlass`, `GlassOpacity` backing, `DeviceGlass`, raw `.ultraThinMaterial` / `.regularMaterial` for the same floating capsules (ServerBrowserPanel.swift:175, ComposerTimelineExtras.swift:1041). |
| Motion | Hover fade written as `easeOut(0.2)` x33, `easeOut(0.18)` x19, `easeOut(0.12)` x16, `easeOut(0.15)` x10, `easeInOut(0.15)` x3: one intent, five curves. `snappy(0.28)` x7 re-types `FMotion.snappy`. |

## 3. Hard-coded literals in views

Counts exclude token definition files (FStyle, MobileColors, FondationTheme, AccentPalette, Motion, Haptics, FStatus, FondationUI, Theme, DiffColors, MobileType, MobileSettingsKit). Patterns: `hex` = `.hex(0x`, `adaptive(light: 0x`, `Color(red:`, `Color(.sRGB`, `NSColor(srgbRed`, `UIColor(red:`; `rawColor` = `Color.white/.black/.red...`; `fontSize` = `.system(size: N)`, `.scaled(N)`, `SFont.ui(N)`, `FStyle.heading(N)`, `FStyle.status(N)`; `padding` = `.padding(N)` / `.padding(.edge, N)`; `spacing` = `spacing: N`; `radius` = `cornerRadius: N`; `animation` = raw `.easeOut/.snappy/.spring/...` not through FMotion. There is no `Color(hex:)` initializer in the codebase: hex literals go through `FStyle.hex(0x...)`.

### Totals per area

| Area | hex | raw color | opacity | font size | padding | spacing | radius | animation | shadow | material |
|---|---|---|---|---|---|---|---|---|---|---|
| Mac app | 215 | 230 | 457 | 1 899 | 1 422 | 1 580 | 380 | 102 | 29 | 15 |
| iOS app | 88 | 161 | 311 | 1 747 | 1 556 | 1 357 | 249 | 47 | 10 | 44 |
| FondationKit | 184 | 189 | 261 | 934 | 673 | 659 | 201 | 61 | 15 | 33 |
| **Total** | **487** | **580** | **1 029** | **4 580** | **3 651** | **3 596** | **830** | **210** | **54** | **92** |

426 files contain at least one literal.

### Top 25 files (all categories)

| Total | File | hex | raw | opac | font | pad | spc | rad | anim | shad | mat |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 682 | Kit/SurfaceViews.swift | 10 | 15 | 45 | 221 | 183 | 156 | 43 | 2 | 5 | 2 |
| 421 | Mac/ActivityPages.swift | 16 | 48 | 45 | 92 | 90 | 91 | 26 | 8 | 3 | 2 |
| 257 | Mac/WelcomeView.swift | 11 | 10 | 5 | 94 | 58 | 68 | 9 | 1 | 1 | 0 |
| 255 | Mac/FondationMacApp.swift | 5 | 10 | 28 | 49 | 82 | 57 | 15 | 3 | 3 | 3 |
| 237 | Mac/ComposerTimelineExtras.swift | 2 | 6 | 24 | 70 | 56 | 45 | 22 | 5 | 5 | 2 |
| 216 | Mac/PullRequestDetailPage.swift | 9 | 3 | 9 | 67 | 50 | 67 | 11 | 0 | 0 | 0 |
| 210 | Mac/ComposerControls.swift | 9 | 0 | 20 | 54 | 73 | 39 | 14 | 1 | 0 | 0 |
| 167 | iOS/MobileMiscFiles.swift | 0 | 4 | 6 | 55 | 58 | 36 | 5 | 0 | 0 | 3 |
| 165 | iOS/MobileAttachmentTray.swift | 0 | 27 | 26 | 41 | 30 | 21 | 11 | 3 | 0 | 6 |
| 150 | Mac/SidebarAccountBar.swift | 12 | 13 | 23 | 25 | 27 | 22 | 16 | 7 | 5 | 0 |
| 149 | iOS/MobileMiscIssues.swift | 2 | 1 | 5 | 53 | 51 | 32 | 5 | 0 | 0 | 0 |
| 142 | iOS/MobileComposerViews.swift | 5 | 4 | 11 | 45 | 41 | 27 | 7 | 0 | 2 | 0 |
| 136 | iOS/MobileMiscWorkflows.swift | 0 | 0 | 9 | 54 | 37 | 29 | 7 | 0 | 0 | 0 |
| 136 | Mac/PullRequestGuideTab.swift | 8 | 4 | 7 | 43 | 26 | 35 | 13 | 0 | 0 | 0 |
| 135 | Mac/AutomationPage.swift | 0 | 2 | 2 | 47 | 33 | 37 | 14 | 0 | 0 | 0 |
| 132 | Mac/SettingsPagesSystem.swift | 4 | 8 | 11 | 31 | 35 | 37 | 6 | 0 | 0 | 0 |
| 128 | Kit/SharedViews.swift | 7 | 1 | 8 | 48 | 18 | 30 | 12 | 3 | 1 | 0 |
| 127 | iOS/MobilePRDetail.swift | 0 | 3 | 3 | 54 | 32 | 31 | 3 | 0 | 0 | 1 |
| 123 | Mac/MacChrome.swift | 6 | 13 | 16 | 26 | 21 | 18 | 13 | 3 | 3 | 4 |
| 123 | Mac/SettingsComponents.swift | 22 | 7 | 13 | 24 | 19 | 34 | 0 | 3 | 1 | 0 |
| 115 | Mac/ComposerTriggers.swift | 6 | 13 | 16 | 19 | 24 | 24 | 9 | 2 | 2 | 0 |
| 113 | iOS/MobileShell.swift | 0 | 4 | 8 | 14 | 41 | 22 | 4 | 19 | 0 | 1 |
| 109 | iOS/MobileScreensBrowser.swift | 0 | 2 | 7 | 32 | 29 | 29 | 8 | 0 | 1 | 1 |
| 106 | Mac/Palette.swift | 0 | 0 | 3 | 29 | 38 | 28 | 8 | 0 | 0 | 0 |
| 102 | Mac/ShellViews.swift | 0 | 0 | 4 | 47 | 19 | 23 | 8 | 1 | 0 | 0 |

Top hex files: Kit/MobileThreadCards.swift 30 (the `MThread` palette), iOS/MobileBotPhone.swift 22 (app brand tints, legitimate data), Mac/SettingsComponents.swift 22, Kit/DeviceConnectorIcon.swift 16 (brand icons, legitimate), Mac/ActivityPages.swift 16 (the `AU` palette), Mac/SidebarAccountBar.swift 12.

### Representative offenders (file:line)

| Kind | Example |
|---|---|
| Unthemed local palette | `Kit/MobileThreadCards.swift:11-20` (`MThread`: fixed hex for fg, secondary, primary); `Mac/ActivityPages.swift:6-20` (`AU`); `Mac/AddProjectSheet.swift:590` (`PaletteColor`); `Mac/ComposerTriggers.swift:613` (`ComposerDrawerStyle`) |
| Hex in token-ish wrapper | `Mac/SettingsComponents.swift:10-11` (`strong`, `muted` re-declare the default greys with other values); `Mac/WelcomeView.swift:977-1000` (`OnbColor` dark branch hard-coded) |
| Opacity on a token | `Kit/SurfaceViews.swift:39` `FStyle.textMuted(scheme).opacity(0.25)`; `Kit/SurfaceViews.swift:774` `FStyle.textDim(scheme).opacity(0.55)` (text below AA); `iOS/MobileAttachmentTray.swift:417` `MStyle.fg.opacity(0.85)` |
| Radius literal | `Kit/SurfaceViews.swift:27,730,731` (6, 8, 8); 183 uses of 8, 132 of 12, 103 of 6, 102 of 10 |
| Shadow literal | `Mac/MacChrome.swift:604` (`.black@0.45 r14 y14`), `Mac/MacChrome.swift:1685`, `Mac/ShellNoProject.swift:171`, `Mac/SidebarLimitRing.swift:197`, `Mac/WorktreeLayoutApproval.swift:110`: five popover shadows, five recipes |
| Raw material | `Mac/ServerBrowserPanel.swift:175`, `Mac/ComposerTimelineExtras.swift:1041,1127`, `Mac/SettingsProviders.swift:178`, `Mac/ThreadDrafts.swift:119` |
| Raw curve | `Mac/NewBotSheetView.swift:99,195,234` (`snappy(0.28)` = `FMotion.snappy`), `Mac/NewBotSheetView.swift:222`, `Mac/SidebarAccountBar.swift:174,263`, `Mac/MacAttachmentTray.swift:52,90`, `iOS/MobileShell.swift:127,135`, `iOS/MobileThreadB1Outbox.swift:152,160,195`, `iOS/MobileWhatsNew.swift:143,146`, `Kit/FondationUI.swift` (`FInlineErrorBody`, `.snappy(duration: 0.2)`) |
| Raw iOS font size | 212 `.system(size:)` in the iOS app (no Dynamic Type), next to `Font.scaled` |

### Value spread

| Category | Distinct values | Most used |
|---|---|---|
| Font size (pt) | 35 | 12 (1 261), 13 (726), 14 (629), 11 (532), 15 (297), 16 (232), 12.5 (167), 11.5 (128), 10 (124), 17 (111) |
| Spacing / padding (pt) | 40+ | 8 (1 270), 12 (878), 6 (792), 4 (654), 0 (579), 10 (565), 16 (546), 2 (378), 14 (251), 20 (224), 24 (151), 3 (122), 5 (121) |
| Corner radius (pt) | 26 | 8 (183), 12 (132), 6 (103), 10 (102), 16 (73), 4 (56), 14 (34), 20 (23), 7 (23), 5 (20) |
| Opacity | 40+ | 0.08 (97), 0.06 (60), 0.12 (57), 0.6 (55), 0.7 (53), 0.1 (48), 0.8 (44), 0.35 (40), 0.5 (35), 0.14 (35) |
| Curves | 40+ | easeOut 0.2 (33), easeOut 0.18 (19), easeOut 0.12 (16), snappy 0.2 (12), easeOut 0.15 (10), snappy 0.28 (7), spring 0.25 (7) |

## 4. Naming: same intent, different names on Mac and iOS

| Intent | Mac / Kit | iOS | Note |
|---|---|---|---|
| API shape | `FStyle.x(scheme)` function | `MStyle.x` dynamic static var | Mac needs `@Environment(\.colorScheme)` everywhere; iOS does not |
| Page background | `FStyle.canvas` | `MStyle.screen` | |
| Card | `FStyle.cardBg` | `MStyle.card` | |
| Primary text | `FStyle.fg` (also `text`, `textStrong`) | `MStyle.fg` | Mac has three primaries |
| Secondary text | `FStyle.fgMuted`, `FStyle.textMuted` | `MStyle.muted` | `MStyle.muted` reads palette `fgMuted` |
| Tertiary text | `FStyle.textDim` | `MStyle.tertiary` | `MStyle.tertiary` reads palette `textDim` (fails AA on themes) |
| Accent | `FStyle.accent` | `MStyle.primary` | `primary` also means "primary text" in SwiftUI (`.primary`) |
| Accent soft / on | `FStyle.accentSoft`, `FStyle.onAccent` | `MStyle.primarySoft`, `MStyle.onPrimary` | |
| Small fill | `FStyle.pill` | `MStyle.chip` | |
| Divider | `FStyle.divider`, `FStyle.border`, `FStyle.hairline` | `MStyle.border` (reads `divider`) | same word, different role |
| Danger | `FStyle.removed`, `FStyle.stop` | `MStyle.danger` | |
| Success | `FStyle.done`, `FStyle.added` | `MStyle.emerald` | iOS names a hue, not a role |
| Working | `FStyle.working` | `MStyle.sky` | same |
| Warning | `FStatus.needsYouColor` | `MStyle.warning` | same light hex, different dark |
| Fonts | `SFont.ui(size, weight)`, `FStyle.small` | `Font.scaled(size)`, `MSType.body` | |
| Radius | `FMetrics.cornerRadius` | `MSRadius.card`, `MSMetrics.radius` | |
| Motion | `FMotion` (unused) | `MobileMotion` | alias |
| Settings palette | `SettingsColors` | `MStyle` direct | |

## 5. Contrast

WCAG 2.x relative luminance, alpha composited over the surface. Threshold 4.5:1 (body text). Surfaces are the ones each token is drawn on: `canvas, sidebar, selectedRow, pill, composerBg, cardBg, groupedCard, bubble, codeBg` for palettes; `screen, card, groupedCard, chip, chipStrong, popover` for iOS. The default `selectedRow` and `bubble` are the live accent mixes with the default Indigo accent (`mix(2E2E30, 8EA5FD, 0.14)` dark, `mix(EAEAEB, 4353D6, 0.10)` light), not the `fondationDark` preview value. Result: **49 FAIL, 82 pass.**

### Failures that matter most

| Token | Worst ratio | Where it bites | Fix direction |
|---|---|---|---|
| `textDim` Claude dark `7A776F` | 2.58 (3.39 on canvas) | Mac dim text, iOS `MStyle.tertiary` under Claude | `9A978F` (AA on canvas, sidebar, cards) |
| `textDim` Claude light `9C9890` | 2.28 (2.73 on canvas) | same | `6F6B63` |
| `textDim` Codex dark `6B6B6B` | 2.84 (3.65 on canvas) | same | `828282` |
| `textDim` Codex light `9B9B9B` | 2.35 | same | `707070` |
| `textDim` Fondation Mac dark `6A6A6A` / light `9A9A9A` | 1.94 / 2.04 (3.88 / 2.81 on canvas) | 109 `FStyle.textDim` uses | `818181` / `6E6E6E` for AA `text.tertiary`; keep the old value as exempt `text.disabled` |
| `textMuted` Fondation Mac dark `8A8A8B` | 3.04 on selectedRow, 4.27 pill, 4.38 bubble (6.09 canvas) | sidebar meta on a selected row | `AAAAAB` (4.51 on the live selected row) |
| `textMuted` Fondation Mac light `6E6E6E` | 3.71 on selectedRow | same | `616161` |
| `fgMuted` Fondation Mac dark / light | 4.06 / 4.37 on the live selectedRow | d0e3cc60 checked `#383839`, not the accent-tinted row | check against the accent mix of every palette |
| `textMuted` Claude light `6F6C64` | 4.16 on selectedRow | | use `fgMuted 625F57` |
| `MStyle.tertiary` under Claude/Codex | 2.19 to 3.65 | iOS counts and times | follows `textDim` fix |
| `MStyle.tertiary` Fondation | 4.20 / 4.16 on chipStrong only | only if drawn on a chip | ok on screen and cards |
| `MStyle.danger` light `E7000B` | 4.26 groupedCard, 3.76 chipStrong | error text in cards | `C70009` (4.82 on chipStrong) |
| `FStyle.removed` `E5646B` (fixed) | 3.30 on white | 84 uses, error text; fails in light only | adaptive, light `C2353D` (5.06 on sidebar) |
| `FStyle.working` `7186D0`, `FStyle.done` `7DCA96`, `FStyle.stop` `D9453F` (fixed) | 3.49 / 1.95 / 4.31 on white | status text in light mode | adaptive status pairs |
| `OnbColor.footer`, `PaletteColor.subtitle` | 4.30 dark, 2.81 light | onboarding and palette subtitles | use `text.tertiary` |
| `SettingsColors.navMuted` light | 3.58 on field, 3.90 on window | Mac settings sidebar | drop the 0.85 alpha |
| Claude accent as text | 3.49 light sidebar, 3.70 dark selected row | links in Claude theme | darker text variant `accent.text` |
| Codex green accent | 3.20 on white | links with the Codex green option | `0B7A5F` text variant (5.30) |
| `MStyle.chevron` (0.42 alpha) | 1.7 | glyph, not text: needs 3:1 (non-text) and fails it too | 0.6 alpha or a solid grey |

Passing since d0e3cc60 (confirmed): `MStyle.muted`, `MStyle.sky`, `MStyle.warning`, `FStatus.needsYou` (light 4.80+ on cards), all 8 accent palettes on their tested surfaces (only sage, clay, saffron light drop to 4.4 on iOS `chipStrong`), `SettingsColors.strong/muted`, `AU.muted`, `ComposerDrawerStyle.secondary`, `MThread.secondaryFg` (4.52 to 4.55, no margin).

**Selected row rule.** On the accent-tinted selected row, any grey that reaches 4.5:1 is as light as `text.secondary` (`A5A29A` Claude dark, `6A665E` Claude light, `AAAAAA` and `616161` Fondation Mac). So a tertiary text cannot keep its step there: the target rule is "on `surface.selected`, tertiary text is drawn as `text.secondary`" (the row already signals selection), enforced by the contrast test, rather than a lighter tertiary everywhere.

### Full table
| Verdict | Token | Value | Worst | All surfaces |
|---|---|---|---|---|
| pass | `claudeDark.text` | `#E8E6DC` | min 9.24 on selectedRow | canvas 12.12, sidebar 13.30, selectedRow 9.24, pill 10.11, composerBg 10.57, cardBg 11.47, groupedCard 10.57, bubble 13.30, codeBg 13.30 |
| pass | `claudeDark.textStrong` | `#FAF9F5` | min 10.97 on selectedRow | canvas 14.39, sidebar 15.80, selectedRow 10.97, pill 12.00, composerBg 12.55, cardBg 13.62, groupedCard 12.55, bubble 15.80, codeBg 15.80 |
| pass | `claudeDark.textMuted` | `#A6A39A` | min 4.58 on selectedRow | canvas 6.01, sidebar 6.60, selectedRow 4.58, pill 5.01, composerBg 5.24, cardBg 5.69, groupedCard 5.24, bubble 6.60, codeBg 6.60 |
| FAIL | `claudeDark.textDim` | `#7A776F` | min 2.58 on selectedRow | canvas 3.39, sidebar 3.72, selectedRow 2.58, pill 2.83, composerBg 2.96, cardBg 3.21, groupedCard 2.96, bubble 3.72, codeBg 3.72 |
| pass | `claudeDark.fg` | `#F0EEE6` | min 9.95 on selectedRow | canvas 13.05, sidebar 14.33, selectedRow 9.95, pill 10.89, composerBg 11.38, cardBg 12.35, groupedCard 11.38, bubble 14.33, codeBg 14.33 |
| pass | `claudeDark.fgMuted` | `#A6A39A` | min 4.58 on selectedRow | canvas 6.01, sidebar 6.60, selectedRow 4.58, pill 5.01, composerBg 5.24, cardBg 5.69, groupedCard 5.24, bubble 6.60, codeBg 6.60 |
| pass | `claudeLight.text` | `#3D3D3A` | min 8.64 on selectedRow | canvas 10.34, sidebar 9.38, selectedRow 8.64, pill 9.05, composerBg 10.90, cardBg 10.90, groupedCard 10.90, bubble 9.38, codeBg 9.38 |
| pass | `claudeLight.textStrong` | `#141413` | min 14.62 on selectedRow | canvas 17.50, sidebar 15.87, selectedRow 14.62, pill 15.31, composerBg 18.43, cardBg 18.43, groupedCard 18.43, bubble 15.87, codeBg 15.87 |
| FAIL | `claudeLight.textMuted` | `#6F6C64` | min 4.16 on selectedRow | canvas 4.98, sidebar 4.51, selectedRow 4.16, pill 4.36, composerBg 5.24, cardBg 5.24, groupedCard 5.24, bubble 4.51, codeBg 4.51 |
| FAIL | `claudeLight.textDim` | `#9C9890` | min 2.28 on selectedRow | canvas 2.73, sidebar 2.47, selectedRow 2.28, pill 2.39, composerBg 2.87, cardBg 2.87, groupedCard 2.87, bubble 2.47, codeBg 2.47 |
| pass | `claudeLight.fg` | `#141413` | min 14.62 on selectedRow | canvas 17.50, sidebar 15.87, selectedRow 14.62, pill 15.31, composerBg 18.43, cardBg 18.43, groupedCard 18.43, bubble 15.87, codeBg 15.87 |
| pass | `claudeLight.fgMuted` | `#625F57` | min 5.06 on selectedRow | canvas 6.05, sidebar 5.49, selectedRow 5.06, pill 5.30, composerBg 6.38, cardBg 6.38, groupedCard 6.38, bubble 5.49, codeBg 5.49 |
| pass | `codexDark.text` | `#ECECEC` | min 12.81 on selectedRow | canvas 16.45, sidebar 15.98, selectedRow 12.81, pill 13.47, composerBg 15.18, cardBg 15.59, groupedCard 14.73, bubble 13.95, codeBg 15.18 |
| pass | `codexDark.textStrong` | `#FFFFFF` | min 15.13 on selectedRow | canvas 19.44, sidebar 18.88, selectedRow 15.13, pill 15.91, composerBg 17.93, cardBg 18.42, groupedCard 17.40, bubble 16.48, codeBg 17.93 |
| pass | `codexDark.textMuted` | `#9B9B9B` | min 5.44 on selectedRow | canvas 6.99, sidebar 6.79, selectedRow 5.44, pill 5.72, composerBg 6.45, cardBg 6.63, groupedCard 6.26, bubble 5.93, codeBg 6.45 |
| FAIL | `codexDark.textDim` | `#6B6B6B` | min 2.84 on selectedRow | canvas 3.65, sidebar 3.54, selectedRow 2.84, pill 2.99, composerBg 3.36, cardBg 3.46, groupedCard 3.27, bubble 3.09, codeBg 3.36 |
| pass | `codexDark.fg` | `#FFFFFF` | min 15.13 on selectedRow | canvas 19.44, sidebar 18.88, selectedRow 15.13, pill 15.91, composerBg 17.93, cardBg 18.42, groupedCard 17.40, bubble 16.48, codeBg 17.93 |
| pass | `codexDark.fgMuted` | `#9B9B9B` | min 5.44 on selectedRow | canvas 6.99, sidebar 6.79, selectedRow 5.44, pill 5.72, composerBg 6.45, cardBg 6.63, groupedCard 6.26, bubble 5.93, codeBg 6.45 |
| pass | `codexLight.text` | `#1A1A1A` | min 14.73 on selectedRow | canvas 17.40, sidebar 16.53, selectedRow 14.73, pill 15.27, composerBg 17.40, cardBg 17.40, groupedCard 15.82, bubble 15.68, codeBg 16.25 |
| pass | `codexLight.textStrong` | `#000000` | min 17.78 on selectedRow | canvas 21.00, sidebar 19.95, selectedRow 17.78, pill 18.43, composerBg 21.00, cardBg 21.00, groupedCard 19.09, bubble 18.93, codeBg 19.60 |
| pass | `codexLight.textMuted` | `#6B6B6B` | min 4.51 on selectedRow | canvas 5.33, sidebar 5.06, selectedRow 4.51, pill 4.68, composerBg 5.33, cardBg 5.33, groupedCard 4.85, bubble 4.80, codeBg 4.97 |
| FAIL | `codexLight.textDim` | `#9B9B9B` | min 2.35 on selectedRow | canvas 2.78, sidebar 2.64, selectedRow 2.35, pill 2.44, composerBg 2.78, cardBg 2.78, groupedCard 2.53, bubble 2.50, codeBg 2.59 |
| pass | `codexLight.fg` | `#0D0D0D` | min 16.45 on selectedRow | canvas 19.44, sidebar 18.46, selectedRow 16.45, pill 17.05, composerBg 19.44, cardBg 19.44, groupedCard 17.67, bubble 17.52, codeBg 18.14 |
| pass | `codexLight.fgMuted` | `#6B6B6B` | min 4.51 on selectedRow | canvas 5.33, sidebar 5.06, selectedRow 4.51, pill 4.68, composerBg 5.33, cardBg 5.33, groupedCard 4.85, bubble 4.80, codeBg 4.97 |
| pass | `fondationMacDark.text` | `#E2E2E2` | min 8.09 on selectedRow | canvas 16.21, sidebar 15.75, selectedRow 8.09, pill 11.38, composerBg 15.19, cardBg 15.10, bubble 11.66, codeBg 13.57 |
| pass | `fondationMacDark.textStrong` | `#F9F9FB` | min 9.97 on selectedRow | canvas 19.97, sidebar 19.40, selectedRow 9.97, pill 14.02, composerBg 18.72, cardBg 18.60, bubble 14.36, codeBg 16.72 |
| FAIL | `fondationMacDark.textMuted` | `#8A8A8B` | min 3.04 on selectedRow | canvas 6.09, sidebar 5.91, selectedRow 3.04, pill 4.27, composerBg 5.71, cardBg 5.67, bubble 4.38, codeBg 5.10 |
| FAIL | `fondationMacDark.textDim` | `#6A6A6A` | min 1.94 on selectedRow | canvas 3.88, sidebar 3.77, selectedRow 1.94, pill 2.73, composerBg 3.64, cardBg 3.62, bubble 2.79, codeBg 3.25 |
| pass | `fondationMacDark.fg` | `#F5F5F5` | min 9.61 on selectedRow | canvas 19.26, sidebar 18.71, selectedRow 9.61, pill 13.52, composerBg 18.05, cardBg 17.94, bubble 13.85, codeBg 16.13 |
| FAIL | `fondationMacDark.fgMuted` | `#A1A1A1` | min 4.06 on selectedRow | canvas 8.13, sidebar 7.90, selectedRow 4.06, pill 5.71, composerBg 7.62, cardBg 7.57, bubble 5.84, codeBg 6.80 |
| pass | `fondationMacLight.text` | `#1A1A1A` | min 12.65 on selectedRow | canvas 17.40, sidebar 16.25, selectedRow 12.65, pill 14.60, composerBg 17.40, cardBg 17.40, bubble 14.24, codeBg 15.55 |
| pass | `fondationMacLight.textStrong` | `#000000` | min 15.26 on selectedRow | canvas 21.00, sidebar 19.60, selectedRow 15.26, pill 17.62, composerBg 21.00, cardBg 21.00, bubble 17.19, codeBg 18.76 |
| FAIL | `fondationMacLight.textMuted` | `#6E6E6E` | min 3.71 on selectedRow | canvas 5.10, sidebar 4.76, selectedRow 3.71, pill 4.28, composerBg 5.10, cardBg 5.10, bubble 4.17, codeBg 4.55 |
| FAIL | `fondationMacLight.textDim` | `#9A9A9A` | min 2.04 on selectedRow | canvas 2.81, sidebar 2.63, selectedRow 2.04, pill 2.36, composerBg 2.81, cardBg 2.81, bubble 2.30, codeBg 2.51 |
| pass | `fondationMacLight.fg` | `#0A0A0A` | min 14.39 on selectedRow | canvas 19.80, sidebar 18.48, selectedRow 14.39, pill 16.61, composerBg 19.80, cardBg 19.80, bubble 16.20, codeBg 17.68 |
| FAIL | `fondationMacLight.fgMuted` | `#636363` | min 4.37 on selectedRow | canvas 6.01, sidebar 5.61, selectedRow 4.37, pill 5.04, composerBg 6.01, cardBg 6.01, bubble 4.92, codeBg 5.37 |
| pass | `fondationMacDark.controlFg(fg@0.8)` | `#F5F5F5@0.8` | min 9.18 on pill | canvas 12.04, composerBg 11.52, pill 9.18 |
| pass | `fondationMacLight.controlFg(fg@0.8)` | `#0A0A0A@0.8` | min 9.99 on pill | canvas 11.20, composerBg 11.20, pill 9.99 |
| pass | `MStyle.fg light` | `#0A0A0A` | min 15.59 on chipStrong | screen 19.80, card 18.97, groupedCard 17.70, chip 17.08, chipStrong 15.59, popover 19.80 |
| pass | `MStyle.fg dark` | `#F5F5F5` | min 13.17 on chipStrong | screen 18.16, card 17.32, groupedCard 15.83, chip 15.12, chipStrong 13.17, popover 16.60 |
| pass | `MStyle.muted light` | `#5E5E5E` | min 5.11 on chipStrong | screen 6.48, card 6.21, groupedCard 5.80, chip 5.59, chipStrong 5.11, popover 6.48 |
| pass | `MStyle.muted dark` | `#9E9E9E` | min 5.36 on chipStrong | screen 7.39, card 7.05, groupedCard 6.44, chip 6.15, chipStrong 5.36, popover 6.75 |
| FAIL | `MStyle.tertiary light` | `#6B6B6B` | min 4.20 on chipStrong | screen 5.33, card 5.11, groupedCard 4.76, chip 4.60, chipStrong 4.20, popover 5.33 |
| FAIL | `MStyle.tertiary dark` | `#8A8A8A` | min 4.16 on chipStrong | screen 5.73, card 5.47, groupedCard 5.00, chip 4.77, chipStrong 4.16, popover 5.24 |
| FAIL | `MStyle.mutedDecor light` | `#6E6E6E` | min 4.02 on chipStrong | screen 5.10, card 4.89, groupedCard 4.56, chip 4.40, chipStrong 4.02, popover 5.10 |
| FAIL | `MStyle.mutedDecor dark` | `#838383` | min 3.79 on chipStrong | screen 5.22, card 4.98, groupedCard 4.55, chip 4.35, chipStrong 3.79, popover 4.77 |
| FAIL | `MStyle.sky light` | `#006DAE` | min 4.35 on chipStrong | screen 5.53, card 5.30, groupedCard 4.94, chip 4.77, chipStrong 4.35, popover 5.53 |
| pass | `MStyle.sky dark` | `#00BCFF` | min 6.59 on chipStrong | screen 9.09, card 8.67, groupedCard 7.92, chip 7.56, chipStrong 6.59, popover 8.30 |
| FAIL | `MStyle.emerald light` | `#007A55` | min 4.22 on chipStrong | screen 5.36, card 5.14, groupedCard 4.79, chip 4.63, chipStrong 4.22, popover 5.36 |
| pass | `MStyle.emerald dark` | `#5EE9B5` | min 9.43 on chipStrong | screen 13.01, card 12.41, groupedCard 11.34, chip 10.83, chipStrong 9.43, popover 11.89 |
| pass | `MStyle.indigo light` | `#4F39F6` | min 5.09 on chipStrong | screen 6.46, card 6.19, groupedCard 5.78, chip 5.58, chipStrong 5.09, popover 6.46 |
| pass | `MStyle.indigo dark` | `#A3B3FF` | min 7.14 on chipStrong | screen 9.85, card 9.40, groupedCard 8.59, chip 8.20, chipStrong 7.14, popover 9.00 |
| FAIL | `MStyle.warning light` | `#9C5B00` | min 4.23 on chipStrong | screen 5.37, card 5.15, groupedCard 4.80, chip 4.63, chipStrong 4.23, popover 5.37 |
| pass | `MStyle.warning dark` | `#FFB900` | min 8.33 on chipStrong | screen 11.49, card 10.96, groupedCard 10.02, chip 9.57, chipStrong 8.33, popover 10.51 |
| FAIL | `MStyle.danger light` | `#E7000B` | min 3.76 on chipStrong | screen 4.77, card 4.57, groupedCard 4.26, chip 4.11, chipStrong 3.76, popover 4.77 |
| pass | `MStyle.danger dark` | `#FF6467` | min 4.97 on chipStrong | screen 6.85, card 6.54, groupedCard 5.98, chip 5.71, chipStrong 4.97, popover 6.27 |
| pass | `MStyle.primary_indigo light` | `#4353D6` | min 4.80 on chipStrong | screen 6.09, card 5.84, groupedCard 5.45, chip 5.25, chipStrong 4.80, popover 6.09 |
| pass | `MStyle.primary_indigo dark` | `#8EA5FD` | min 6.12 on chipStrong | screen 8.44, card 8.05, groupedCard 7.36, chip 7.03, chipStrong 6.12, popover 7.71 |
| FAIL | `MStyle.chevron light(@0.42)` | `#6E6E6E@0.42` | min 1.67 on chipStrong | screen 1.78, card 1.76, groupedCard 1.72, chip 1.71, chipStrong 1.67, popover 1.78 |
| FAIL | `MStyle.chevron dark(@0.42)` | `#818181@0.42` | min 1.75 on chipStrong | screen 1.79, card 1.82, groupedCard 1.82, chip 1.80, chipStrong 1.75, popover 1.83 |
| FAIL | `MStyle[claudeDark].tertiary(textDim)` | `#7A776F` | min 2.96 on groupedCard | screen 3.39, card 3.21, groupedCard 2.96, chip 3.69, chipStrong 3.21, popover 4.05 |
| pass | `MStyle[claudeDark].muted(fgMuted)` | `#A6A39A` | min 5.24 on groupedCard | screen 6.01, card 5.69, groupedCard 5.24, chip 6.54, chipStrong 5.69, popover 7.18 |
| FAIL | `MStyle[claudeLight].tertiary(textDim)` | `#9C9890` | min 2.26 on chipStrong | screen 2.73, card 2.87, groupedCard 2.87, chip 2.48, chipStrong 2.26, popover 2.87 |
| pass | `MStyle[claudeLight].muted(fgMuted)` | `#625F57` | min 5.02 on chipStrong | screen 6.05, card 6.38, groupedCard 6.38, chip 5.50, chipStrong 5.02, popover 6.38 |
| FAIL | `MStyle[codexDark].tertiary(textDim)` | `#6B6B6B` | min 2.69 on chipStrong | screen 3.65, card 3.46, groupedCard 3.27, chip 3.09, chipStrong 2.69, popover 3.40 |
| pass | `MStyle[codexDark].muted(fgMuted)` | `#9B9B9B` | min 5.16 on chipStrong | screen 6.99, card 6.63, groupedCard 6.26, chip 5.93, chipStrong 5.16, popover 6.51 |
| FAIL | `MStyle[codexLight].tertiary(textDim)` | `#9B9B9B` | min 2.19 on chipStrong | screen 2.78, card 2.78, groupedCard 2.53, chip 2.40, chipStrong 2.19, popover 2.78 |
| FAIL | `MStyle[codexLight].muted(fgMuted)` | `#6B6B6B` | min 4.20 on chipStrong | screen 5.33, card 5.33, groupedCard 4.85, chip 4.60, chipStrong 4.20, popover 5.33 |
| pass | `SettingsColors.strong dark` | `#ECECEC` | min 12.81 on field | window 14.27, sidebar 15.03, card 13.30, field 12.81, themeCard 13.14 |
| pass | `SettingsColors.strong light` | `#1A1A1A` | min 15.55 on field | window 17.40, sidebar 16.25, card 16.67, field 15.55, themeCard 16.25 |
| pass | `SettingsColors.muted dark` | `#9E9E9E` | min 5.65 on field | window 6.29, sidebar 6.63, card 5.87, field 5.65, themeCard 5.79 |
| pass | `SettingsColors.muted light` | `#6B6B6B` | min 4.76 on field | window 5.33, sidebar 4.97, card 5.11, field 4.76, themeCard 4.97 |
| pass | `SettingsColors.navMuted dark(@0.85)` | `#9E9E9E@0.85` | min 4.50 on field | window 4.95, sidebar 5.14, card 4.67, field 4.50, themeCard 4.62 |
| FAIL | `SettingsColors.navMuted light(@0.85)` | `#6B6B6B@0.85` | min 3.58 on field | window 3.90, sidebar 3.69, card 3.78, field 3.58, themeCard 3.69 |
| pass | `OnbColor.muted dark` | `#A1A1A1` | min 8.13 on canvas | canvas 8.13 |
| FAIL | `OnbColor.footer dark(@0.7)` | `#A1A1A1@0.7` | min 4.30 on canvas | canvas 4.30 |
| FAIL | `OnbColor.footer light(textDim)` | `#9A9A9A` | min 2.81 on canvas | canvas 2.81 |
| FAIL | `fondation_working on light` | `#7186D0` | min 3.25 on sidebar | canvas 3.49, sidebar 3.25 |
| pass | `fondation_working on dark` | `#7186D0` | min 5.61 on card | canvas 6.02, card 5.61, iosScreen 5.68 |
| FAIL | `fondation_done on light` | `#7DCA96` | min 1.82 on sidebar | canvas 1.95, sidebar 1.82 |
| pass | `fondation_done on dark` | `#7DCA96` | min 10.02 on card | canvas 10.76, card 10.02, iosScreen 10.14 |
| FAIL | `fondation_removed on light` | `#E5646B` | min 3.08 on sidebar | canvas 3.30, sidebar 3.08 |
| pass | `fondation_removed on dark` | `#E5646B` | min 5.93 on card | canvas 6.37, card 5.93, iosScreen 6.00 |
| FAIL | `fondation_stop on light` | `#D9453F` | min 4.02 on sidebar | canvas 4.31, sidebar 4.02 |
| pass | `fondation_stop on dark` | `#D9453F` | min 4.54 on card | canvas 4.87, card 4.54, iosScreen 4.59 |
| FAIL | `fondation_claude on light` | `#D97757` | min 2.91 on sidebar | canvas 3.12, sidebar 2.91 |
| pass | `fondation_claude on dark` | `#D97757` | min 6.27 on card | canvas 6.73, card 6.27, iosScreen 6.34 |
| FAIL | `diffBlue on light` | `#3B82F6` | min 3.43 on sidebar | canvas 3.68, sidebar 3.43 |
| pass | `diffBlue on dark` | `#3B82F6` | min 5.32 on card | canvas 5.71, card 5.32, iosScreen 5.38 |
| FAIL | `diffOrange on light` | `#F97316` | min 2.62 on sidebar | canvas 2.80, sidebar 2.62 |
| pass | `diffOrange on dark` | `#F97316` | min 6.98 on card | canvas 7.49, card 6.98, iosScreen 7.06 |
| FAIL | `FP_workingBlue on light` | `#5EA0F7` | min 2.50 on sidebar | canvas 2.68, sidebar 2.50 |
| pass | `FP_workingBlue on dark` | `#5EA0F7` | min 7.31 on card | canvas 7.85, card 7.31, iosScreen 7.40 |
| FAIL | `FP_doneGreen on light` | `#45C983` | min 1.97 on sidebar | canvas 2.11, sidebar 1.97 |
| pass | `FP_doneGreen on dark` | `#45C983` | min 9.25 on card | canvas 9.94, card 9.25, iosScreen 9.37 |
| FAIL | `FP_amber on light` | `#E8AD4A` | min 1.87 on sidebar | canvas 2.00, sidebar 1.87 |
| pass | `FP_amber on dark` | `#E8AD4A` | min 9.79 on card | canvas 10.51, card 9.79, iosScreen 9.91 |
| FAIL | `onb_ready on light` | `#00D492` | min 1.81 on sidebar | canvas 1.94, sidebar 1.81 |
| pass | `onb_ready on dark` | `#00D492` | min 10.09 on card | canvas 10.83, card 10.09, iosScreen 10.21 |
| pass | `FStatus.needsYou light` | `#9C5B00` | min 4.62 on claudeSidebar | white 5.37, groupedCard 4.80, claudeCanvas 5.10, claudeSidebar 4.62 |
| pass | `FStatus.needsYou dark` | `#E0A030` | min 5.09 on claudeSel | black 9.24, ios 8.71, claudeCanvas 6.67, claudeSel 5.09 |
| pass | `accent.indigo light` | `#4353D6` | min 4.80 on chipStrong | white 6.09, sidebar 5.69, chipStrong 4.80 |
| pass | `accent.indigo dark` | `#8EA5FD` | min 6.12 on chipStrong | 0A 8.44, chipStrong 6.12 |
| pass | `accent.rose light` | `#BE2357` | min 4.64 on chipStrong | white 5.89, sidebar 5.49, chipStrong 4.64 |
| pass | `accent.rose dark` | `#F290A2` | min 6.35 on chipStrong | 0A 8.76, chipStrong 6.35 |
| FAIL | `accent.sage light` | `#267543` | min 4.46 on chipStrong | white 5.66, sidebar 5.29, chipStrong 4.46 |
| pass | `accent.sage dark` | `#7CD194` | min 7.80 on chipStrong | 0A 10.75, chipStrong 7.80 |
| pass | `accent.tide light` | `#006D9B` | min 4.52 on chipStrong | white 5.74, sidebar 5.35, chipStrong 4.52 |
| pass | `accent.tide dark` | `#67C4F2` | min 7.35 on chipStrong | 0A 10.14, chipStrong 7.35 |
| FAIL | `accent.clay light` | `#B04613` | min 4.43 on chipStrong | white 5.63, sidebar 5.25, chipStrong 4.43 |
| pass | `accent.clay dark` | `#F59A76` | min 6.68 on chipStrong | 0A 9.21, chipStrong 6.68 |
| pass | `accent.amethyst light` | `#7D40C8` | min 4.81 on chipStrong | white 6.11, sidebar 5.70, chipStrong 4.81 |
| pass | `accent.amethyst dark` | `#BE9DF7` | min 6.39 on chipStrong | 0A 8.82, chipStrong 6.39 |
| FAIL | `accent.saffron light` | `#905D00` | min 4.41 on chipStrong | white 5.60, sidebar 5.23, chipStrong 4.41 |
| pass | `accent.saffron dark` | `#FCBE62` | min 8.67 on chipStrong | 0A 11.96, chipStrong 8.67 |
| pass | `accent.graphite light` | `#393D45` | min 8.58 on chipStrong | white 10.90, sidebar 10.17, chipStrong 8.58 |
| pass | `accent.graphite dark` | `#DADEE5` | min 10.64 on chipStrong | 0A 14.67, chipStrong 10.64 |
| FAIL | `accent.claude light` | `#C6613F` | min 3.49 on sidebar | canvas 3.85, sidebar 3.49 |
| FAIL | `accent.claude dark` | `#D97757` | min 3.70 on selectedRow | canvas 4.86, selectedRow 3.70 |
| FAIL | `accent.codexGreen light` | `#10A37F` | min 3.20 on canvas | canvas 3.20 |
| pass | `accent.codexGreen dark` | `#10A37F` | min 6.08 on canvas | canvas 6.08 |
| pass | `MThread.secondaryFg dark` | `#838383` | min 4.55 on grouped | cardAlt 4.98, grouped 4.55, screen 5.22 |
| pass | `MThread.secondaryFg light` | `#6F6F79` | min 4.52 on grouped | cardAlt 4.84, grouped 4.52, white 4.97 |
| FAIL | `MThread.tertiaryFg dark` | `#818181` | min 4.43 on grouped | cardAlt 4.85, grouped 4.43, screen 5.08 |
| pass | `MThread.primaryText dark` | `#4B7CF3` | min 4.50 on grouped | cardAlt 4.92, grouped 4.50 |
| pass | `MThread.primaryText light` | `#1B4ED8` | min 6.11 on grouped | grouped 6.11 |
| FAIL | `PaletteColor.subtitle dark(@0.7)` | `#A1A1A1@0.7` | min 4.28 on panel | panel 4.28 |
| FAIL | `PaletteColor.subtitle light(textDim)` | `#9A9A9A` | min 2.81 on panel | panel 2.81 |
| pass | `ComposerDrawerStyle.secondary dark` | `#A1A1A1` | min 7.36 on surface | surface 7.36 |
| pass | `AU.muted dark` | `#A1A1A1` | min 7.31 on card | card 7.31, canvas 8.13 |
| pass | `AU.muted light` | `#636363` | min 6.01 on card | card 6.01 |

Replacement values in the table above were computed with the same script (lightest or darkest grey of the same hue reaching 4.5:1 on canvas, sidebar and cards).

## 6. Target architecture

### Principles

1. **One source of truth in FondationKit**: `Sources/FondationKit/DesignSystem/`. Values live in data (`ThemePalette` per theme x scheme x platform); views read semantic names only.
2. **The default theme is a palette like the others.** No more `themed(...) ?? literal` fast path. Pixel parity is proven by a test, not by a code path.
3. **One API shape on both platforms**: dynamic colors (`UIColor` provider on iOS, `NSColor(name:dynamicProvider:)` on macOS), so `FD.Text.primary` needs no `ColorScheme` argument. The `(ColorScheme)` functions stay as deprecated shims during migration.
4. **Platform differences are values, not names**: `FD.Radius.card` is 10 on the Mac and 19 on iOS; `FD.Type.body` is 13 pt `SFont` on the Mac and 16 pt `Font.scaled` on iOS.
5. **Contrast is a test**: every text role is checked against every surface role, for every theme, scheme and accent palette.
6. **WidgetCore keeps the bottom layer**: `FDDynamicColor` and the status hex pairs move to `FondationWidgetCore` so widgets and Live Activities read the same values; FondationKit re-exports.

### Files

| File | Content |
|---|---|
| `DesignSystem/FDPalette.swift` | `ThemePalette` extended with the missing roles (chip, chipStrong, control, popover, overlay, dangerSoft, status text pairs, accentText), Fondation Mac and mobile palettes as data |
| `DesignSystem/FDColor.swift` | `FD.Text`, `FD.Surface`, `FD.Border`, `FD.Accent`, `FD.Status`, `FD.Diff` dynamic colors |
| `DesignSystem/FDType.swift` | `FD.Type` roles, Mac via `SFont`, iOS via `Font.scaled`, theme hooks (serif heading, mono status) |
| `DesignSystem/FDLayout.swift` | `FD.Space`, `FD.Radius`, `FD.Metrics` (absorbs `FMetrics`, `MSMetrics` static values, `MSRadius`) |
| `DesignSystem/FDEffects.swift` | `FD.Opacity`, `FD.Shadow` (view modifier), `FD.Material` (wraps `fondationGlass` and `GlassOpacity`) |
| `Motion.swift`, `Haptics.swift` | unchanged location; `FMotion` gains `hover`, `reveal`, `pulse` |
| `WidgetCore/FDDynamicColor.swift` | dynamic color cache (moved from `MobileDynamicColor`), hex helper |

### Semantic scale

| Group | Tokens |
|---|---|
| `text.*` | `primary`, `secondary`, `tertiary` (AA), `disabled` (exempt, decorative only), `onAccent`, `inverse`, `link` |
| `surface.*` | `canvas`, `sidebar`, `card`, `grouped`, `raised` (popover, menu), `field`, `code`, `bubble`, `chip`, `chipStrong`, `selected`, `hover`, `pressed` |
| `border.*` | `subtle` (row divider), `default` (control, card), `strong` (composer, focus-less field), `hairline` (panel edge), `focus` |
| `accent.*` | `base`, `soft`, `text` (AA text variant), `on`, `focusRing` |
| `status.*` | `needsYou`, `working`, `success`, `danger`, `warning`, `proactive`; each `.fg` (AA text) and `.fill` (soft background) |
| `diff.*` | `added`, `removed` (keeps `DiffColorChoice`) |
| `space.1..8` | 2, 4, 6, 8, 12, 16, 24, 32 (covers about 4 700 of the literal uses). Off-scale values in use (3, 5, 7, 10, 14, 20) stay named layout metrics until a design decision |
| `radius.*` | `xs` 4, `sm` 6, `md` 8, `lg` 12, `xl` 16, `card` (10 Mac / 19 iOS), `inner` 8, `pill` (Capsule) |
| `type.*` | `caption` (11 Mac / 12 iOS), `footnote` (12 / 13), `label` (12.5 / 14), `body` (13 / 16), `bodyEmphasis`, `callout` (14 / 15), `headline` (15 / 18), `title` (17 / 22), `largeTitle` (22 / 28), `mono`, `monoSmall`; theme hooks `heading(_:)` and `status(_:)` |
| `opacity.*` | `faint` 0.04, `veil` 0.06, `subtle` 0.08, `soft` 0.12, `medium` 0.16, `strong` 0.25, `half` 0.5, `high` 0.7, `opaque` 0.85; never applied to text |
| `shadow.*` | `popover` (r18 y8, black 0.38 dark / 0.10 light), `panel` (r12 y6, 0.45 / 0.12), `modal` (r24 y8, 0.3), `lift` (accent glow, hover) |
| `material.*` | `floating` (fondationGlass), `bar`, `sheet`; raw `.ultraThinMaterial` banned in views |
| `motion.*` | `FMotion.snappy`, `spring`, `bounce`, `panel`, `fade`, new `hover` (easeOut 0.15), `reveal` (easeOut 0.25), `pulse` (looping) |
| `haptics.*` | unchanged (`Haptics.Level`, `Haptics.Moment`) |

## 7. Mapping: current token to target

### Colors

| Current | Target | Value change? |
|---|---|---|
| `FStyle.canvas`, `MStyle.screen`, `SettingsColors.window`, `FondationPalette.contentBg`, `OnbColor.canvas`, `PaletteColor.panel` | `FD.Surface.canvas` | none for Fondation/MStyle (platform value); SettingsColors.window `1D1D1D` and FondationPalette `0D0D0C` keep their value as `FD.Surface.settingsWindow` until a design decision |
| `FStyle.sidebarOpaque`, `SettingsColors.sidebar/navBg`, `FondationPalette.rightPanelBg` | `FD.Surface.sidebar` | settings dark `181818` kept as a variant |
| `FStyle.cardBg`, `FStyle.surfaceDark`, `MStyle.card`, `MThread.cardAlt`, `AU.card`, `FondationPalette.surfaceCard`, `SettingsColors.card/themeCard` | `FD.Surface.card` | MThread/AU become themed |
| `MStyle.groupedCard`, `MThread.grouped`, palette `groupedCard` | `FD.Surface.grouped` | MThread light `F4F4F5` vs `F2F2F3`: one step |
| `FStyle.composerBg`, `FStyle.newComposerBg`, `FStyle.fieldBg`, `SettingsColors.field`, `ComposerDrawerStyle.surface` | `FD.Surface.field` | |
| `FStyle.codeBg`, `FondationPalette.codeBlock` | `FD.Surface.code` | |
| `FStyle.bubble`, `FondationPalette.userBubble` | `FD.Surface.bubble` | |
| `FStyle.pill`, `MStyle.chip` | `FD.Surface.chip` | iOS themed (fix) |
| `MStyle.chipStrong`, `SettingsColors.fillStrong` | `FD.Surface.chipStrong` | iOS themed (fix) |
| `MStyle.popover` | `FD.Surface.raised` | themed (fix) |
| `FStyle.selectedRow`, `SettingsColors.navPill/navSelected` | `FD.Surface.selected` | |
| `SettingsColors.fillHover/navHover`, `PaletteColor.rowHover`, `ComposerDrawerStyle.highlight` | `FD.Surface.hover` | |
| `MStyle.overlay` + `.opacity(x)`, `SettingsColors.fill/kbd`, `AU.controlBg`, `OnbColor.buttonBg` | `FD.Surface.veil(FD.Opacity.x)` | |
| `MStyle.dangerSoft` | `FD.Status.danger.fill` | |
| `FStyle.fg`, `MStyle.fg`, `SettingsColors.strong`, `OnbColor.strong`, `AU.fg`, `MThread.fg`, `ComposerDrawerStyle.text` | `FD.Text.primary` | `SettingsColors.strong ECECEC`, `MThread.fg light 27272A`: small step, review screenshot |
| `FStyle.text` | `FD.Text.body` (alias of primary at 0.92 luminance) or `primary` | design decision |
| `FStyle.textStrong` | `FD.Text.primary` (strong weight via type) | `F9F9FB` vs `F5F5F5` |
| `FStyle.fgMuted`, `MStyle.muted`, `SettingsColors.muted`, `OnbColor.muted`, `AU.muted`, `ComposerDrawerStyle.secondary`, `MThread.secondaryFg` | `FD.Text.secondary` | unify on the AA values |
| `FStyle.textMuted` | `FD.Text.secondary` | lighter in dark (fix) |
| `FStyle.textDim`, `MStyle.tertiary`, `MThread.tertiaryFg`, `OnbColor.footer`, `PaletteColor.subtitle` | `FD.Text.tertiary` (AA) or `FD.Text.disabled` (decorative) | fix, per call site |
| `MStyle.mutedDecor`, `MStyle.chevron`, `SettingsColors.navIcon` | `FD.Text.disabled` / `FD.Border.strong` (glyphs, strokes) | |
| `FStyle.controlFg` | `FD.Text.primary` at `FD.Opacity.opaque` (control label) or `FD.Text.secondary` | |
| `MStyle.inverseFg` | `FD.Text.inverse` | |
| `FStyle.border`, `FStyle.fieldBorder`, `MStyle.border`, `SettingsColors.fieldBorder/fieldBorderTop/panelBorder`, `AU.controlBorder`, `OnbColor.buttonBorder` | `FD.Border.default` | |
| `FStyle.divider`, `FStyle.cardDivider`, `MStyle.borderSubtle`, `SettingsColors.rowDivider/divider`, `MThread.border/borderSubtle`, `PaletteColor.footerBorder`, `OnbColor.separator` | `FD.Border.subtle` | |
| `FStyle.hairline`, `FStyle.panelDivider`, `SettingsColors.hairline/headerDivider/navBorder`, `FondationPalette.hairline`, `AU.hairline`, `ComposerDrawerStyle.outline`, `PaletteColor.panelBorder` | `FD.Border.hairline` | |
| `FStyle.cardBorder`, `FStyle.composerBorder`, `FStyle.newComposerBorder`, `FondationPalette.strongBorder`, `SettingsColors.cardBorder/themeCardBorder` | `FD.Border.strong` | |
| `MStyle.control` | `FD.Border.strong` | themed (fix) |
| `FStyle.focusRing` | `FD.Border.focus` | |
| `FStyle.accent`, `MStyle.primary`, `SettingsColors.switchOn`, `OnbColor.accent`, `MThread.primary`, `AU.blue`, `FTone.accent` | `FD.Accent.base` | switches, onboarding, Activity, thread cards follow the user accent (fix) |
| `MThread.primaryText` | `FD.Accent.text` | |
| `FStyle.accentSoft`, `MStyle.primarySoft` | `FD.Accent.soft` | none |
| `FStyle.onAccent`, `MStyle.onPrimary`, `OnbColor.onAccent`, `SettingsColors.switchThumbOn` | `FD.Accent.on` | |
| `FStyle.sendFill/sendGlyph` | `FD.Accent.send` / `FD.Accent.sendOn` (theme rule kept) | none |
| `FStatus.needsYouColor`, `MStyle.warning`, `FondationPalette.amber`, `BotProactiveStyle.amber`, `FTone.needsYou` | `FD.Status.needsYou` | `MStyle.warning` dark `FFB900` becomes `E0A030`, or keep `warning` distinct by decision |
| `FTone.warning` (`.orange`) | `FD.Status.warning` | |
| `FStyle.working`, `MStyle.sky`, `FondationPalette.workingBlue`, `BotProactiveStyle.blue` | `FD.Status.working` | adaptive (fix) |
| `FStyle.done`, `MStyle.emerald`, `FondationPalette.doneGreen`, `OnbColor.ready`, `BotProactiveStyle.green`, `FTone.success` | `FD.Status.success` | adaptive (fix) |
| `FStyle.removed` (as error), `FStyle.stop`, `MStyle.danger`, `FondationPalette.diffRed`, `FTone.danger` | `FD.Status.danger` | adaptive (fix) |
| `FStyle.added`, `FStyle.diffAdded`, `FStyle.removed` (diff), `FStyle.diffRemoved` | `FD.Diff.added/removed` | none |
| `MStyle.indigo` | `FD.Status.info` | |
| `BotProactiveStyle.pink/pinkText`, `FTone.proactive` | `FD.Status.proactive` | |
| `FStyle.claude`, `FondationPalette.terracotta` | `FD.Brand.claude` | none |
| `FStyle.badgeTint`, `AutomationColors`, `HealthPalette`, `ProjectIconPalette`, `AccountProviderStyle`, `DeviceConnectorIcon`, `MobileBotPhone` app tints, `CWColor` | stay as **data palettes** (categorical, brand), moved under `FD.Categorical` where shared | none |
| `SettingsColors.highlight` | `FD.Surface.searchHighlight` | none |
| `SettingsColors.segmentSelected`, `switchOff`, `switchThumbOff` | `FD.Control.*` (component tokens over semantic ones) | none |

### Typography, spacing, radius, effects, motion

| Current | Target |
|---|---|
| `FStyle.small` (12.5), `SFont.ui(12.5)` | `FD.Type.label` (Mac) |
| `FStyle.body` (14), `SFont.ui(14)` | `FD.Type.callout` (Mac) |
| `FStyle.mono` | `FD.Type.monoSmall` |
| `FPill.font` | `FD.Type.caption.weight(.medium)` |
| `FSectionHeader.titleFont/footerFont`, `MobileSectionTitleStyle` | `FD.Type.sectionTitle` / `FD.Type.footnote` |
| `MSType.body/footnote/footnoteMedium/label/caption/headline` | `FD.Type.body/footnote/footnote.medium/label/caption/headline` (iOS values) |
| `FStyle.heading(size)`, `FStyle.status(size)` | `FD.Type.heading(role)`, `FD.Type.status(role)` |
| `SFont.ui(n)`, `.system(size: n)` (Mac) | nearest role when exact; else stays with a lint allowlist |
| `.system(size: n)` (iOS, 212) | `Font.scaled(n)` first (Dynamic Type), then roles |
| `FMetrics.hPadding/rowVPadding/rowMinHeight/gap/headerSize/pillHeight/headerSpacing`, `MSMetrics.*` statics | `FD.Metrics.*` (same values) |
| `FMetrics.cornerRadius`, `MSRadius.card`, `MSMetrics.hig.radius` | `FD.Radius.card` |
| `MSRadius.inner`, `MSMetrics.appIconRadius/innerRadius` | `FD.Radius.inner` |
| `padding`/`spacing` 2/4/6/8/12/16/24/32 | `FD.Space.s1...s8` |
| `cornerRadius` 4/6/8/12/16 | `FD.Radius.xs/sm/md/lg/xl` |
| `.opacity(0.04...0.85)` on fills and strokes | `FD.Opacity.*` |
| hand-made `.shadow(...)` | `.fdShadow(.popover/.panel/.modal/.lift)` |
| `.ultraThinMaterial`, `.regularMaterial`, `DeviceGlass` | `.fondationGlass` / `FD.Material.*` |
| `MobileMotion.*` | `FMotion.*` (drop the alias) |
| `easeOut(0.12...0.2)`, `easeInOut(0.15...0.18)` | `FMotion.hover` or `FMotion.fade` |
| `snappy(0.2...0.28)` | `FMotion.snappy` |
| `spring(response: 0.3...0.42, dampingFraction: 0.78...0.9)`, `spring(duration: 0.25)` | `FMotion.spring` / `FMotion.bounce` |
| `easeInOut(0.9).repeatForever`, `linear(1.4...2.2)` loops | `FMotion.looping(FMotion.pulse)` |
| `linear(0.08)` (dictation levels) | stays local (signal, not UI motion) |

## 8. Migration order (small, safe steps)

Each step is one commit, builds on both platforms, and either changes no pixel (proved by screenshot diff) or changes pixels on purpose (reviewed screenshots). Shared verification commands:

- **Build**: `swift build` and `swift test` in `apple/Packages/FondationKit`; `xcodegen generate && xcodebuild ... -scheme FondationMac build` and the FondationMobile scheme on the `iPhone` simulator (see `scripts/build-all.sh`), plus the Widgets target.
- **Unit tests**: SettingsKeyReader-style source tests in `FondationKitTests` (the new `DesignTokenLintTests` and `ContrastTests` below), `FondationThemeTests`, `AccentPaletteTests`, `HapticsTests`.
- **E2E**: `node scripts/e2e-user/run.mjs --only G2,G3` (light/dark contrast and XCUITest accessibility audits), `--references` for reference screenshots.
- **Screenshots**: baseline set captured in step 0: Mac and iOS, themes Fondation/Claude/Codex x light/dark, screens home, chat list, thread with approval, settings (General, Appearance), Activity, onboarding, command palette. Pixel diff with threshold 0 for "no visual change" steps.

| Step | What | Files touched | Pixel change | Verification |
|---|---|---|---|---|
| 0 | **Guardrails.** Add `DesignTokenLintTests` (source scan like `SettingsKeyReaderTests`: counts hex, opacity, font size, padding, radius, curve, shadow, material literals per file against a committed baseline JSON; fails if a file goes up). Add `ContrastTests` over every palette text role x surface role x scheme (failing cases listed as known debt, like `settingsOnly`). Capture baseline screenshots. | `Kit/Tests/FondationKitTests/DesignTokenLintTests.swift`, `ContrastTests.swift`, `design-token-baseline.json` | none | tests green; baseline committed under `design/` |
| 1 | **Create `FD` as aliases.** `FD.Text.primary` etc. forward to current `FStyle`/`MStyle` values; `FD.Space`, `FD.Radius`, `FD.Opacity`, `FD.Shadow`, `FD.Type` constants with today's values. No call site changes. | new `Kit/DesignSystem/*.swift` | none | build both apps, `swift test` |
| 2 | **One dynamic color + hex helper.** Move `MobileDynamicColor` to WidgetCore as `FDDynamicColor` (UIKit + AppKit); `FStatus.adaptive`, `SettingsColors.switchOn/switchThumbOn`, `MStyle` use it. | `Mobile/MobileColors.swift`, `WidgetCore/FStatus.swift`, new `WidgetCore/FDDynamicColor.swift`, `Mac/SettingsComponents.swift` | none | build incl. Widgets, G2, screenshot diff 0 (default theme only) |
| 3a | **Fondation as data.** Fill `ThemePalette.fondationMacLight/Dark`, `fondationMobileLight/Dark` with the live fallback values; `FStyle.*`/`MStyle.*` read the palette for every theme; delete the fast path. Test: for each token, new value equals old literal. | `Kit/FStyle.swift`, `Kit/FondationTheme.swift`, `Mobile/MobileColors.swift`, `FondationThemeTests` | none | parity test, screenshot diff 0 (default theme only) |
| 3b | **Theme the missing iOS roles** (`chip`, `chipStrong`, `control`, `popover`, `overlay`, `dangerSoft`) with Claude and Codex values. | `Kit/FondationTheme.swift`, `Mobile/MobileColors.swift` | yes, Claude/Codex iOS only | screenshot review Claude/Codex, G2 |
| 4 | **Fold local palettes**, one per commit, each function becoming an `FD` call; where the old value differs, keep a named variant (no pixel change) and list it in the mapping. Order by risk: `ComposerDrawerStyle`, `PaletteColor`, `OnbColor`, `SettingsColors`, `MThread`, `AU`, `FondationPalette`. | `Mac/ComposerTriggers.swift`, `Mac/AddProjectSheet.swift`, `Mac/WelcomeView.swift`, `Mac/SettingsComponents.swift`, `Kit/MobileThreadCards.swift`, `Mac/ActivityPages.swift`, `Kit/Theme.swift` | none on the default theme; Claude/Codex become themed on `MThread`, `AU`, `PaletteColor`, `ComposerDrawerStyle` (intended) | Mac build, screenshot diff 0 on the default theme, review on Claude/Codex |
| 5 | **Contrast fixes** (intended change): `textDim` in all palettes, Mac `textMuted`, adaptive status pairs (`working`, `done`, `removed`, `stop`), `MStyle.danger` light, accent text variants (Claude, Codex green), `navMuted`, chevron. Split `textDim` call sites into `tertiary` vs `disabled`. | `Kit/FondationTheme.swift`, `Kit/FStyle.swift`, `Mobile/MobileColors.swift`, `Mac/SettingsComponents.swift`, call sites of `textDim` (109) | yes | `ContrastTests` debt list goes to zero, G2 and G3 clean, screenshot review |
| 6 | **Rename to `FD`** with `@available(*, deprecated, renamed:)` on `FStyle.*`, `MStyle.*`, `SettingsColors.*`, `MobileMotion`. Codemod per folder (Kit, Mac, iOS), one commit each. | all view files, mechanical | none | build, deprecation warning count goes down per commit, screenshot diff 0 (default theme only) |
| 7 | **Typography.** iOS: 212 `.system(size:)` to `Font.scaled` (same size at default Dynamic Type). Then exact-size matches to `FD.Type` roles on both platforms. Mac: `SFont.ui(n)` exact matches to roles. | iOS views first (top: `MobileMiscFiles`, `MobilePRDetail`, `MobileMiscWorkflows`), then Mac (`SurfaceViews`, `WelcomeView`, `ActivityPages`) | none at default text size | screenshot diff 0 at default size, G3 (try removing `debt: [dynamicType]` on audited screens) |
| 8 | **Spacing and radius.** Codemod exact matches only (`8` to `FD.Space.s4`, `cornerRadius: 12` to `FD.Radius.lg`); off-scale values stay and get listed. | top files of section 3 first | none | screenshot diff 0, lint baseline lowered |
| 9 | **Opacity, shadow, material.** Replace veils with `FD.Surface.veil`/`FD.Opacity`, shadows with `.fdShadow`, raw materials with `fondationGlass`. Snap near values (0.07 to 0.08) only in a separate reviewed commit. | `SurfaceViews`, `ActivityPages`, `FondationMacApp`, `MacChrome`, `SidebarAccountBar`, `ComposerTimelineExtras`, `MobileAttachmentTray` | none, then small reviewed | screenshot diff, review |
| 10 | **Motion.** Add `FMotion.hover/reveal/pulse`; move Mac (102) and Kit (61) raw curves, then iOS (47); drop `MobileMotion`. | `Kit/Motion.swift`, `Kit/FondationUI.swift`, `Mac/NewBotSheetView.swift`, `Mac/SidebarAccountBar.swift`, `Mac/MacAttachmentTray.swift`, `iOS/MobileShell.swift`, `iOS/MobileThreadB1Outbox.swift` and others | timing only | build, manual check with Reduce Motion on (Mac and iOS), `HapticsTests` unchanged |
| 11 | **Close.** Lint baseline to zero for colors, motion, shadows, materials; allowlist documented for categorical palettes and off-scale layout metrics. Update the header of `FondationUI.swift` to point at `DesignSystem/`. | tests, `FondationUI.swift` header | none | full test suite, nightly e2e lane |

### Open decisions for the maintainer

| # | Question |
|---|---|
| 1 | Keep `FStyle.text` (E2E2E2) as a distinct "body" grey on the Mac, or merge into `text.primary`? |
| 2 | Is `MStyle.warning` a second amber, or does it become `status.needsYou` (design review: amber is for Needs you only)? |
| 3 | Settings window dark `1D1D1D` and sidebar `181818` (Mac) vs app canvas `000000`: keep a dedicated settings surface or align? |
| 4 | Off-scale spacing 10, 14, 20 (1 040 uses): add to the scale or snap to 8/12, 12/16, 16/24? |
| 5 | Should `switchOn` on the Mac follow the user accent (today a fixed system blue on the default theme)? |
