# Design system audit: the components layer (2026-12-19)

Scope: `apple/Apps/FondationMac`, `apple/Apps/FondationMobile`, `apple/Packages/FondationKit`
(branch `feat/bots`, after commits `3d41fe7a..e3805f0e`). Read-only audit, no code changed.
Companion of `docs/audits/2026-12-18-design-review.md` (section 11 "Système de design").

Method: every `View`, `ButtonStyle`, `ViewModifier`, `ToggleStyle` and `LabelStyle` type in the
three trees was listed (1,625 types), grouped by role, then the shared pieces were read in full
and their call sites counted. Paths below are shortened: `K/` = `apple/Packages/FondationKit/Sources/FondationKit/`,
`W/` = `.../Sources/FondationWidgetCore/`, `M/` = `apple/Apps/FondationMac/Sources/`,
`I/` = `apple/Apps/FondationMobile/Sources/`.

---

## 1. Top 10 findings

| # | Finding | Evidence | Impact |
|---|---|---|---|
| 1 | The new shared pieces exist but are barely adopted. `FStatusLabel` has 0 call sites, `FPill` 2 (Mac only), `FInlineError` 5, `FEmptyState` 6, `HumanErrors.describe` is used only inside Kit (2). | `K/FStatusViews.swift:37`, `K/FondationUI.swift:107,164,194` | The vocabulary is defined once but every screen still draws its own. |
| 2 | Six color token namespaces live side by side: `FStyle` (2,703 uses), `MStyle` (iOS, 2,605), `SettingsColors` (Mac settings, 677), `AU` (Mac usage pages, 351), `MThread` (Kit, iOS cards, 89), `FondationPalette`; `FTone` is used 10 times. 334 `FStyle.hex(...)` literals sit in views. | `I/MobileColors.swift`, `M/SettingsComponents.swift:7`, `M/ActivityPages.swift` (AU), `K/MobileThreadCards.swift:11` | Themes, contrast fixes and the "one amber" rule cannot reach these views. |
| 3 | Four ambers remain: `FStatus.needsYouColor` (the rule), `FondationPalette.amber` #E8AD4A (57 uses, incl. approval dots), `StatusCapsule` progress #FFB020/#D97706, `MStyle.warning` (68 uses). | `K/Theme.swift:9`, `K/StatusCapsule.swift:37`, `I/MobileColors.swift:72`, `I/MobileThreadSideChatsRow.swift:60` | CORE-2 "one Needs-you colour" is not true on screen. |
| 4 | Status is drawn ad hoc: 67 hand-made 5 to 9 pt `Circle().fill(...)` dots; the iOS chat list switches on label strings and uses a sky `ProgressView` for Working, the Mac sidebar uses `SpinningDots` in `FStyle.working`; neither uses `FStatusLabel` nor the `FStatus.symbol`. | `I/MobileChatsOrganized.swift:235`, `I/MobileChatsList.swift:89-118`, `M/SidebarThreadStatus.swift:36` | Same thread reads differently on Mac and iPhone; colour-only marks. |
| 5 | Approval UI still has bypasses: iOS Today rows use their own `MobileTodayButton` + menu (Mac Today uses `ApprovalActions`), with "Not now" marked `.destructive` and no `fd.approval.*` ids; device, remote desktop, MCP and worktree approvals use raw `Allow once` / `Deny` / `Approve` buttons. | `I/MobileBotTodayTab.swift:208-226`, `M/BotTodayTab.swift:262`, `K/DeviceConnectors.swift:938-942`, `M/SettingsRemoteDesktop.swift:50-51`, `K/TimelineMcpCards.swift:486`, `M/WorktreeLayoutApproval.swift:103` | CORE-1 verbs diverge again in secondary flows; E2E cannot see iOS Today approvals. |
| 6 | Errors: 39 raw `Text(error)` in a red or danger color (28 on iOS), plus 4 error banner implementations (`ShellBanner`, `MobileErrorBanner`, `NoticeBanner`, `AppNoticeCard`) and 2 notice hosts mounted at once (`NoticeBannerHost`, `NoticeSurfaceHost`). | section 4 table | THR-2 "title, cause, Retry, Details" only reaches the timeline. |
| 7 | Shared Kit components do not follow Dynamic Type: Kit uses `.system(size:)` 1,019 times, including `FPill`, `FSectionHeader.titleFont` (which `MSHeader` and `MSSection` reuse, so every iOS settings header is fixed at 15 pt), `FStatusLabel`, `ApprovalCard`, `StatusCapsule`, `ThreadStatusStrip`. The iOS `Font.scaled` clamps growth at 1.4x. | `K/FondationUI.swift:286`, `I/MobileSettingsKit.swift:102,149`, `I/MobileType.swift:13` | G1 (L to AX5) cannot pass on shared surfaces. |
| 8 | Controls are re-implemented per screen: 7 segmented controls, 3 switches (one, `AUSwitch`, with no accessibility label or toggle trait), 8 icon buttons with different sizes, hovers and optional labels (`PanelIconButton` has no label parameter: about 22 of its 44 call sites have none), 24 press styles with 9 different pressed effects, 7 disabled opacities (0.3 to 0.64). | section 5 | Inconsistent feel, VoiceOver holes, no single place to fix a state. |
| 9 | Mac and iOS twins of the same component: 60 `MobileX` / `X` / `MacX` pairs, of which about 20 are pure visual components that differ only by font scaling and token namespace (`BotTag`, `MacBotStatusText`, `TodayButton`, `BotNumberField`, `BotWorkspaceSegments`, limits skeletons, project badges, toasts). Kit itself carries two timeline card families (`Mobile*Card` with `MThread` tokens vs the Mac cards). | section 3 | Every design change is done twice; they drift (sizes 11 vs 12, fill 0.14 vs 0.15). |
| 10 | Conventions: `fd.*` ids cover the contract, but 15 newer `fd.*` ids are missing from `scripts/e2e-user/CONTRACT.md`, 67 ids use other schemes (`thinking-row`, `account.signOut`, `secretField_...`); Mac uses `.buttonStyle(.plain)` 414 times and `focusEffectDisabled` 6 times, so keyboard focus is often invisible; thread approval cards have no keyboard path on Mac (only the bot page has `MacBotApprovalKeys`). | section 5 | G4 (keyboard only) and G3 (audit) regressions are likely. |

---

## 2. Inventory of reusable components

"Kit" = FondationKit (shared). Counts are definitions, not uses.

| Role | Kit (shared) | Mac only | iOS only | Verdict |
|---|---|---|---|---|
| Buttons | `FErrorRetryButton` (`K/FErrorParts.swift:13`), `TimelineCardButton` (`K/TimelineRequestCards.swift:23`), `MThreadButton` (`K/MobileThreadCards.swift:31`), `DevOutlineButton`, `QuestionGlassButton` | `SButton`, `SSmallButton`, `SGhostButton`, `SConfirmButton` (`M/SettingsComponents.swift:1003-1521`), `OnbButton` (`M/WelcomeView.swift:1007`), `TodayButton` (`M/BotTodayTab.swift:471`), `ForgeHeaderButton`, AU inline buttons | `MSTextButton` (`I/MobileSettingsKit.swift:432`), `MobileBotPillButton`, `MobileBotWideButton`, `MobileTodayButton` (`I/MobileBotTodayTab.swift:570`) | No shared button. Mac settings has the best one (`SButton`, native styles). |
| Icon buttons | `PanelIconButton` (`K/SurfaceViews.swift:14`, 28 pt, no label), `MThreadCopyButton`, `TimelineCopyButton` | `FIconButton` (`M/MacChrome.swift:764`, 28 pt, label = help), `SIconButton` (`M/SettingsComponents.swift:542`, 24 pt, label default ""), `ActivityIconButton`, `AUGhostIconButton` | `MobileIconButton` (`I/MobileShell.swift:2428`, 32 pt), `FilesGlassIconButton`, `MSInfoButton` (28 pt) | 8 variants. |
| Press styles | `StatusCapsulePressStyle`, `BotCapsulePressStyle`, `MThreadPressStyle`, `HealthPressStyle`, `HealthRowStyle`, `DevMenuRowStyle` | `FRowButtonStyle`, `SidebarAccountBarButtonStyle`, `TodayButtonStyle`, `TodayPressStyle`, `PaletteRowStyle` (unused), `BotCapsuleButtonStyle`, `QueueGhostButtonStyle` | `MSPressStyle`, `MobileRowPressStyle`, `MobileOpacityPress`, `MobileTabPressStyle`, `MobileTodayPressStyle`, `MobileFileRowStyle`, `MobileChipPressStyle` | 24 styles, should be 2 or 3. |
| Pills, chips, tags | `FPill`, `fPillChrome` (`K/FondationUI.swift:107,139`), `NoticeMoreChip`, `SkillMentionChip`, `ComposerContextChip`, `AutomationStatusTag` | `SBadge` (wraps FPill), `SChip`, `SScopeChip`, `FlowChips`, `BotTag` (`M/BotPage.swift:442`), `ForgeLabelChip` (`M/PullRequestDetailPage.swift:62`), `ActivityLabelChip`, `ActivityStateChip`, `ComposerPermissionChip`, `MacAttachmentChip` | `MobileBotTag` (`I/MobileBotsList.swift:505`), `MobileIssueLabelPill`, `MobilePRLabelPill`, `MobilePermissionChip`, `MobileAttachmentChip`, 12 `Mobile*Pill` (queue, stop, goal, connection, voice error...) | FPill is the target, adoption 2 sites. |
| Status marks | `FStatusLabel` (unused), `StatusMark`, `StatusCapsule`, `ThreadStatusStrip`, `ConnectionStatusPill` (unused), `FSpinnerRing`, `FSpinnerArc`, `AgentThinkingIndicator` | `ThreadStatusLabel` (`M/SidebarThreadStatus.swift:36`), `MacBotStatusText` (`M/BotPage.swift:40`), `SStatusDot` (`M/SettingsComponents.swift:1563`), `SpinningDots` (`M/MacChrome.swift:104`), `ActivityStatusIcon` | `MobileChatStatusGlyph`, `MobileBotStatusText` (`I/MobileBotPhone.swift:189`), `MobileBotStatusDot` (unused), `MobileThreadAPiStatusPill`, Live Activity `TurnStatusIcon`, `BotStatusIcon` | One model (`FStatus`), five renderers. |
| Cards | `ApprovalCard`, `AppNoticeCard`, `FChecklistCard`, timeline cards (Mac family and `Mobile*Card` family), `GitHubAppSignInCard` | `AUCardChrome`, `LimitCardChrome`, `AutomationCard`, `BotIssueCard`, `MacMissingWorkspaceCard` | `MSHomeCard`, `MobileBotIssueCard`, `MobileMissingWorkspaceCard`, `MobileHomeContinueCard` | No shared card surface; `fGroupBackground` is the only shared chrome. |
| Rows | `TurnItemRow`, `TimelineFailureRow`, `NoticeHistoryRow`, `ThreadRowLayout` (model) | `SRow`, `SStackRow`, `SDetailsRow`, `SDisclosureRow` (`M/SettingsComponents.swift:595-1340`), `EnvCardRow`, `BotSheetRow`, `BotJournalRow` | `MSRowLayout`, `MSLinkRow`, `MSActionRow`, `MSChoice`, `MSIndexRow` (`I/MobileSettingsKit.swift:218-707`), `MobileBotSheetRow`, `MobileBotJournalRow` | Settings rows share `FMetrics` only. |
| Sections, headers | `FSectionHeader`, `fGroupBackground` | `SSection` (`M/SettingsComponents.swift:467`), `AutomationSectionHeader`, `EnvSectionHeader`, `TodayHeader`, `UsageModelHeader` | `MSSection` (`I/MobileSettingsKit.swift:123`), `MSHeader`, `MobileChatsSectionHeader` (`I/MobileChatsOrganized.swift:259`), `MobileThreadGroupHeader`, `MobileTodayHeader` | `FSectionHeader` called directly 2 times; uppercase headers remain (section 4). |
| Empty states | `FEmptyState` | `AUEmptyState`, `ActivityEmptyState` (`M/ActivityPages.swift:552,701`), `TodayEmpty`, `TodayEmptyRow`, `SidebarEmptyProjects`, `AutomationEmptyRow` | `MSEmptyState`, `MobileEmptyThreadState`, `MobileBotEmptyThread`, `MobileScreensEmptyState`, `MobileThreadSearchEmptyState`, 2 iPad empties | 15 custom vs 6 FEmptyState uses. |
| Loading, skeletons | `FSpinnerRing` | `ActivitySkeletonList`, `MacLimitsSkeleton`, `SkeletonLine`, `SettingsAccountLoadingPage` | `MobileLimitsSkeleton`, `MobileListSkeletonRows`, `MobilePRSkeleton`, `MobileThreadSkeleton` | 8 skeletons, no shared one. |
| Errors | `FInlineError`, `FErrorBlock`, `FErrorDetailsBox`, `HumanError`, `TimelineFailureRow`, `ThreadLoadFailedView` | `ExpandableErrorText` (`M/ExpandableErrorText.swift:9`) | `MobileErrorBanner` (`I/MobileBanners.swift:6`), `MobileAddError`, `MobileVoiceErrorPill`, `MobileListErrorsSummary` | |
| Banners, notices, toasts | `NoticeBanner`, `NoticeBannerHost`, `NoticeSurfaceHost`, `AppNoticeCard`, `MergeConflictBanner`, `ProtocolCompatibilityBanner`, `GuestShareBanner` | `ShellBanner` (`M/ShellViews.swift:41`), `SidebarStatusBanner`, `ProviderStatusBanner`, `ActivityStaleBanner`, `ForgeBanner`, `ToastCenter` (`M/Toasts.swift:9`) | `MobileErrorBanner`, `MobileFreshSessionBanner`, `MobileQueuedEditBanner`, clone banners, `MobileToast` (`I/MobileActionFeedback.swift:13`), `MobileBotNotices` | Two notice systems and two toast systems. |
| Avatars | `BotAvatar` (`K/BotAvatar.swift:95`), `AccountAvatarView`, `AccountAvatarBadge` (`K/AccountAvatar.swift:186,225`), `ProviderAccountBadge`, `ProjectIconView` | `SidebarAccountAvatar` (`M/SidebarAccountBar.swift:362`), `ProjectBadge`, `FProjectBadge` (`M/MacChrome.swift:5,792`) | `MobileIssueAvatar` (`I/MobileMiscIssues.swift:79`), `MobilePRAvatar` (`I/MobilePRShared.swift:129`), `MobileProjectBadge` | |
| Sheets, popovers | `McpSignInSheet`, `MobileMcpSignInSheet` | 55 `.sheet`, 37 `.popover`, 17 `fPopover` (custom chrome) | 105 `.sheet`, 55 `presentationDetents` | 92 sheet types, no shared sheet header or footer. |
| Menus | `ApprovalActions` more menu | `ComposerMenuHeader`, `ComposerMenuRow` (both unused), `BotsMenus.swift`, 28 `.contextMenu` | `MSFilterMenu`, `MSMenuCheck`, 30 `.contextMenu` | Fine, native. |
| Text fields | `DimensionField` | `STextField`, `SCommitField`, `STimeField`, `SStepperField`, `SFieldChrome` (`M/SettingsComponents.swift:839-1624`), 4 search fields (`AUSearchField`, `SettingsNavSearchField`, `VoiceModelSearchField`, `ProviderModelFilterField`), `BotNumberField` | `MobileBotNumberField`, `MobilePathField`, `MobileScreensSecretField`, 10 `.searchable` | |
| Toggles | none | `SSwitch` (`M/SettingsComponents.swift:784`, 123 uses), `AUSwitch` (`M/ActivityPages.swift:2782`) | `MSSwitch` (`I/MobileSettingsKit.swift:333`, 66 uses), `MobileRowToggleStyle` | |
| Segmented | none | `SSegmented` (native, `M/SettingsComponents.swift:449`), `AUSegmented` (`M/ActivityPages.swift:1904`), `FSegmented` (`M/ComposerControls.swift:1044`), `BotWorkspaceSegments` (`M/BotWorkspaceSection.swift:283`) | `MobileGlassSegments` (`I/MobileNativeTabs.swift:596`), `MobileUsageSegments` (`I/MobileUsage.swift:665`), `MobileBotWorkspaceSegments` (`I/MobileBotWorkspace.swift:278`) | 7 variants. |

The recent shared models are in good shape and tested (`FStatusViewsTests`, `ApprovalVerbsTests`,
`HumanErrorTests`, `ConnectionPresenceTests`, `PermissionModeDisplayTests`, `ThreadStatusLineTests`,
`BotAvatarTests`, `BotSettingsLayoutTests`). `PermissionModeDisplay` is the model to copy: one
display struct in Kit, two thin platform chips (`M/ComposerPermissionChip.swift:8`,
`I/MobilePermissionChip.swift:8`).

Unused component types (only their definition references them): `ConnectionStatusPill`
(`K/ConnectionStatusViews.swift:41`), `ApprovalTextScrollBox` (`K/ThreadB2Cards.swift:44`),
`MobileBotStatusDot` (`I/MobileBotsList.swift:476`), `MobileDictationButton`, `MobileScreensUploadChips`,
`PaletteRowStyle` (`M/FondationMacSupportTypes.swift:32`), `ComposerMenuHeader`, `ComposerMenuRow`,
`PermissionsMenuButton` (`M/ComposerControls.swift:63,88,1278`), `MoreComposerControlsButton`.

---

## 3. Duplicates

### 3.1 Mac and iOS twins (visual components)

| Component | Mac | iOS | Difference |
|---|---|---|---|
| Bot status word | `MacBotStatusText` `M/BotPage.swift:40` | `MobileBotStatusText` `I/MobileBotPhone.swift:189` | Same logic; 11 pt fixed vs 12 scaled, `FStyle.textMuted` vs `MStyle.muted`, spacing 4 vs 5, local motion. Both should be `FStatusLabel(mark: .dot)`. |
| Small colored tag | `BotTag` `M/BotPage.swift:442` | `MobileBotTag` `I/MobileBotsList.swift:505` | 11/18 pt/0.14 fill vs 12 scaled/20 pt/0.15. Same as `FPill` with a custom tint. |
| Today action button and press | `TodayButton`, `TodayButtonStyle`, `TodayPressStyle` `M/BotTodayTab.swift:471,496,519` | `MobileTodayButton`, `MobileTodayPressStyle` `I/MobileBotTodayTab.swift:570,621` | Different press (scale 0.99/opacity 0.85 vs 0.6/scale). Mac approval rows use `ApprovalActions(size: .compact)`, iOS rows do not. |
| Workspace segments | `BotWorkspaceSegments` `M/BotWorkspaceSection.swift:283` | `MobileBotWorkspaceSegments` `I/MobileBotWorkspace.swift:278` | Same structure and a11y; 24 pt/12 pt vs 44 pt/14 scaled. |
| Number field | `BotNumberField` `M/BotSettingsTab.swift:588` | `MobileBotNumberField` `I/MobileBotSettingsTab.swift:607` | Same role, separate validation and chrome. |
| Pause button | `BotPauseButton` `M/BotSettingsSections.swift:122` | `MobileBotPauseButton` `I/MobileBotSettingsSections.swift:121` | Both read `BotPauseControl` (good); chrome differs. |
| Issue card | `BotIssueCard` `M/BotIssueCard.swift:9` | `MobileBotIssueCard` `I/MobileBotIssue.swift:19` | Same `BotIssue` model; two layouts. |
| Missing workspace card | `MacMissingWorkspaceCard` `M/ThreadGoalMergeWorkspace.swift:181` | `MobileMissingWorkspaceCard` `I/MobileThreadWorkspace.swift:84` | Same message and actions. |
| Limits skeleton, limit bar | `MacLimitsSkeleton`, `LimitBar` `M/UsageLimitsSetup.swift:482,386` | `MobileLimitsSkeleton`, `MobileLimitBar` `I/MobileScreensUsageLimits.swift:737,510` | Same shapes. |
| Progress ring (attachments) | `MacProgressRing` `M/MacAttachmentTray.swift:269` | `MobileProgressRing` `I/MobileAttachmentTray.swift:677` | Same ring. |
| Attachment chip | `MacAttachmentChip` `M/MacAttachmentTray.swift:146` | `MobileAttachmentChip` `I/MobileAttachmentTray.swift:514` | Mac: hover reveals remove (18 pt). iOS: 60 pt tile, status overlay. Justified split, but share the model and remove-button a11y. |
| Icon button | `FIconButton` `M/MacChrome.swift:764` | `MobileIconButton` `I/MobileShell.swift:2428` | 28 pt with hover vs 32 pt without; both `.plain`. |
| Project badge | `ProjectBadge`, `FProjectBadge` `M/MacChrome.swift:5,792` | `MobileProjectBadge` `I/MobileShell.swift:2451` (wraps `ProjectIconView`) | Mac has two, iOS uses the Kit view. |
| Scroll to end | `ScrollToEndButton` `M/ComposerTimelineExtras.swift:1029` | `MobileScrollToEndButton` `I/MobileThreadComposerControls.swift:236` | Same role. |
| Toasts | `ToastCenter` `M/Toasts.swift:9` (info, success, warning, error, loading) | `MobileToast` `I/MobileActionFeedback.swift:13` (info, success, failure) | Different kinds and action shape. |
| Settings kit | `SSection`, `SRow`, `SSwitch`, `SButton`... | `MSSection`, `MSRowLayout`, `MSSwitch`, `MSTextButton`... | Already share `FMetrics` and `FSectionHeader.titleFont`; tokens and fonts differ. |
| Dictation waveform | `DictationWaveform` `M/DictationViews.swift:180` | `MobileDictationWaveform` `I/MobileThreadComposerControls.swift:120` | Same drawing. |
| Theme and indicator pickers | `MacThemePicker`, `MacWorkingIndicatorPicker` | `MobileThemePicker`, `MobileWorkingIndicatorPicker` | Same options. |

### 3.2 Duplicates inside one tree

| Where | Duplicates | Note |
|---|---|---|
| Kit timeline | `ProposedPlanCard` `K/SharedViews.swift:1202` vs `MobileProposedPlanCard` `K/MobileThreadCards.swift:355`; `FeedbackRequestCard` `K/TimelineRequestCards.swift:46` vs `MobileFeedbackRequestCard` `K/MobileThreadARequestCards.swift:72`; `HandoffRequestCard` `K/TimelineMachineCards.swift:157` vs `MobileHandoffRequestCard` `:271`; `LinkRequestCard` `:233` vs `MobileLinkRequestCard` `K/MobileThreadLinkRequest.swift:30`; `McpSignInSheet` vs `MobileMcpSignInSheet`; `TimelineCardButton` vs `MThreadButton`; `TimelineCopyButton` vs `MThreadCopyButton` | Two families, two token sets (`FStyle` vs `MThread`). The approval pair already converged on `ApprovalCard` (good). |
| Mac usage pages | `AUEmptyState` and `ActivityEmptyState` (`M/ActivityPages.swift:552,701`), `AUSwitch`, `AUSegmented`, `AUSearchField`, `AUCardChrome`, `AU.*` colors | A parallel design system copied from a web app. |
| Mac segmented | `SSegmented` (native), `AUSegmented`, `FSegmented` | Three styles on one platform. |
| Mac search fields | `AUSearchField`, `SettingsNavSearchField` `M/SettingsNavCards.swift:122`, `VoiceModelSearchField` `M/SettingsVoiceExtras.swift:199`, `ProviderModelFilterField` `M/SettingsProviderEditors.swift:201` | Four chromes. |
| iOS segmented | `MobileGlassSegments`, `MobileUsageSegments` | Same glass capsule, two copies. |
| iOS avatars and label pills | `MobileIssueAvatar` vs `MobilePRAvatar`; `MobileIssueLabelPill` `I/MobileMiscIssues.swift:92` vs `MobilePRLabelPill` `I/MobilePRShared.swift:155` (and Mac `ForgeLabelChip`) | Same GitHub data, different fill (#3B3B3B white text vs subtle fill muted text). |
| Kit notices | `NoticeBannerHost` (`K/NoticeViews.swift:163`) and `NoticeSurfaceHost` (`K/AppNoticeViews.swift:365`) both mounted (`M/ShellViews.swift:180`, `M/FondationMacApp.swift:3696`, `I/MobileShell.swift:2088`, `I/FondationMobileApp.swift:88`) | Two banner languages on screen. |
| Kit capsules above the composer | `StatusCapsule` (connection) and `ThreadStatusStrip` (thread state) | Same 32 pt glass capsule, two implementations and two color sets (`StatusCapsule.color` hex vs `.red` / `FStatus`). |

---

## 4. Places that bypass the shared component

| Shared piece | Bypass | file:line |
|---|---|---|
| `ApprovalCard` / `ApprovalActions` / `ApprovalVerb` | iOS Today approval rows: own buttons and menu, "Not now" as `role: .destructive`, no `fd.approval.*` ids | `I/MobileBotTodayTab.swift:208-226` |
| | Device connector approvals: `Button("Allow once")`, `Button("Deny", role: .cancel)` | `K/DeviceConnectors.swift:938-942` |
| | Remote desktop requests: `SSmallButton("Deny")`, `SSmallButton("Allow once")` | `M/SettingsRemoteDesktop.swift:50-51` |
| | MCP tool consent: `Button("Allow")` | `K/TimelineMcpCards.swift:486` |
| | Link request: plain "Decline" text button | `K/MobileThreadLinkRequest.swift:89` |
| | Worktree commands: custom dialog, "Approve and continue" | `M/WorktreeLayoutApproval.swift:70-120` |
| | Account device approval: "Deny" / "Approve" | `M/AccountConnectSettingsPage.swift:448-452`, `I/MobileAccountScreens.swift:446` |
| | "Waiting for approval" strings outside `ApprovalWords` | `M/SidebarAccountBar.swift:99,794`, `K/NoticeModel.swift:65` ("Approval needed") |
| `FStatus` / `FStatusLabel` | Thread status at row end, hand-drawn per case | `M/SidebarThreadStatus.swift:36-80`, `I/MobileChatsOrganized.swift:235-255`, `I/MobileChatsList.swift:89-118` |
| | Bot status word | `M/BotPage.swift:40`, `I/MobileBotPhone.swift:189` |
| | Thread status line colors `.red` instead of `FStatus.failed` | `K/ThreadStatusStrip.swift:92,100` |
| | Approval dot with `FondationPalette.amber` | `I/MobileThreadSideChatsRow.swift:60`, `M/ShellViews.swift:773`, `M/SettingsPagesSystem.swift:512` |
| | Custom status dots with hex greens and reds | `M/SettingsProviders.swift:299,381`, `M/SettingsProviderAccountRow.swift:48`, `M/BotEngineSection.swift:293`, `I/MobileBotEngineSection.swift:242`, `M/BotScreenTab.swift:82`, `I/MobileBotScreenTab.swift:138`, `I/MobileThreadBWorkflow.swift:161`, `I/MobileEnvironments.swift:268`, `M/SettingsComponents.swift:1565` (`SStatusDot`) |
| `StatusCapsule` | Home connected line re-draws the dot | `I/MobileConnectionPresence.swift:255` |
| | Pill variant re-implemented | `I/MobileScreensConnectionNotice.swift:99` (`MobileConnectionPill`) |
| `FInlineError` / `HumanError` | Raw `Text(error)` in danger color, Mac | `M/SettingsScheduledEditor.swift:820`, `M/DiagnosticsSharingControls.swift:51`, `M/AccountConnectSettingsPage.swift:549,637`, `M/ActivityPages.swift:3465` |
| | Raw `Text(error)` in danger color, iOS (28 sites, sample) | `I/MobileAccountScreens.swift:116,149,254,887`, `I/MobilePRSheets.swift:49,263,366,478,552`, `I/MobileChatsList.swift:1656,1782`, `I/MobileThreadGit.swift:852`, `I/MobileEnvironments.swift:111,399`, `I/MobileThreadWorkspace.swift:168`, `I/MobileThreadHandoff.swift:66`, `I/MobileMiscIssues.swift:1111` |
| | Raw `Text(error)` in Kit | `K/AppNoticeViews.swift:136`, `K/MobileThreadARequestCards.swift:140,325`, `K/MobileThreadLinkRequest.swift:213`, `K/GitHubAppSignIn.swift:345` |
| | Own error banners | `I/MobileBanners.swift:6`, `M/ShellViews.swift:41` (error tone) |
| | "Try again" buttons next to raw text | `I/MobileThreadGit.swift:853`, `I/MobilePRDetail.swift:227` |
| `FEmptyState` | 15 custom empty views | section 2 table, row "Empty states" |
| `FSectionHeader` | Uppercase section titles | `I/MobileMiscArchive.swift:109`, `I/MobileScreensEnvironmentPicker.swift:70`, `I/MobileThreadBRouteState.swift:192`, `K/AppNoticeViews.swift:314`, `K/QuestionFormCard.swift:314`, `M/BrowserCookieImport.swift:59` |
| | Own header fonts (13 semibold, 12 medium, 11.5) | `I/MobileChatsOrganized.swift:259`, `I/MobileThreadGroups.swift:100`, `M/AutomationPage.swift:164`, `M/PanelExtras.swift:252` |
| `FPill` | Hand-made capsules | `M/BotPage.swift:442`, `I/MobileBotsList.swift:505`, `M/PullRequestDetailPage.swift:62`, `I/MobileMiscIssues.swift:92`, `I/MobilePRShared.swift:155`, `K/RemoteDesktopView.swift:798` |
| `FTone` | `.white` text on an accent fill | `M/ActivityPages.swift:2390`, `I/MobileUsage.swift:228`, `K/TimelineRequestCards.swift:33` |
| Native `Toggle` | `AUSwitch` (button drawn as a switch) | `M/ActivityPages.swift:2782`, used at `:2350,:2366` |

---

## 5. State consistency and conventions

### 5.1 States

| State | What exists | Problem |
|---|---|---|
| Pressed | 24 `ButtonStyle`s: opacity 0.6, 0.7, 0.85, 0.9, 0.92; scale 0.94 to 0.99; fills 0.06, 0.07, 0.08, `MStyle.card`, `FStyle.pill` | No shared press feedback; `MSPressStyle` (fill) and `MobileTodayPressStyle` (fade+scale) sit on the same screen family. |
| Disabled | `.opacity(disabled ? x : 1)` with x = 0.3, 0.4, 0.45, 0.5 (14 sites), 0.55, 0.6, 0.64 | Seven values; native controls already dim themselves, custom ones double-dim when wrapped in `.disabled`. |
| Loading | about 100 local `@State var busy/saving/sending`; 23 inline `ProgressView` swaps | No loading button; `ApprovalActions` has `disabled` only, no "sending" state after a tap (the outbox shows state elsewhere). |
| Focus (Mac) | 414 `.buttonStyle(.plain)`, 6 `focusEffectDisabled()` (`M/PanelSurfaceLauncher.swift:37`, `M/SidebarAccountBar.swift:538`, `M/ActivityPages.swift:1227,1805`, `M/EnvironmentLinkMap.swift:244`, `K/SurfaceViews.swift:2125`), 8 `.focusable` | Full keyboard access focus rings are hidden or absent on most custom controls. |
| Selected | `.isSelected` set in `MobileGlassSegments`, `MobileUsageSegments`, `BotWorkspaceSegments`, `AUSegmented`, `MobileIconButton` | Missing in `FSegment` (`M/ComposerControls.swift:1057`, used by the model picker effort and fast mode), `PanelIconButton(active:)`, `FIconButton(active:)`. |
| Destructive | `SButton(destructive:)` uses `role: .destructive` + red; `ApprovalActions` menu marks decline verbs destructive | iOS Today marks "Not now" destructive, the shared card does not. |
| Hover (Mac) | 88 `.onHover` with local fills (0.05, 0.06, 0.07 of fg) | `SIconButton` has no hover, `FIconButton` and `PanelIconButton` use different fills and radii (8 vs 6). |

### 5.2 Accessibility labels and identifiers

| Topic | Finding |
|---|---|
| Labels on icon buttons | `PanelIconButton` has no label parameter (about 22 of 44 sites add none, e.g. `K/PDFPreview.swift:99-117`); `SIconButton.label` and `FIconButton.help` default to `""`. The label must be a required init parameter. |
| Switches | `SSwitch` and `MSSwitch` take labels (about 11 `SSwitch` calls pass none, some inside a labelled `SRow`); `AUSwitch` has no label, value or toggle trait. |
| Status | `FStatusLabel` combines and labels correctly but is unused; `ThreadStatusLabel` (Mac) has no `accessibilityLabel`, it relies on text and `.help`. |
| Identifiers | Contract ids are set consistently, with the same id on both apps (good). But 15 `fd.*` ids are not in `CONTRACT.md`: `fd.bot.*` (header, inspector, segments, settings), `fd.bots.sidebar.*`, `fd.bots.strip.*`, `fd.thread.statusLine`, `fd.thread.statusLine.retry`, `fd.thread.loadFailed`, `fd.thread.loadRetry`, `fd.thread.newMessages`, `fd.message.outbox`, `fd.connection.connected`, `fd.home.continue`, `fd.chats.more`, `fd.pairIntro.scan`, `fd.terminal.*`, `fd.settings.pairedClient.*`. |
| Id gaps | `fd.bot.segments` is iOS only (Mac `BotWorkspaceSegments` and the bot page tabs have none); iOS Today approvals have no `fd.approval.*`; `fd.error.card` is only on `TimelineFailureRow`, not on `ShellBanner` errors or `FInlineError`. |
| Other schemes | 67 identifiers outside `fd.*`: kebab (`thinking-row`, `timeline-failure-row`, `memory-settings`), dotted (`account.signOut`, `widgets.template.add`), camel (`previewStreamTake`, `secretRequestSave`), interpolated (`secretField_...`). |

---

## 6. Platform conventions

### 6.1 Mac HIG

| Issue | Where | Expected |
|---|---|---|
| iOS-sized controls on Mac: approval capsules are 40 pt tall and full width | `K/ApprovalCard.swift:219,253` | Mac: regular control 28 pt (`.controlSize(.large)` at most), trailing-aligned, default button with Return. |
| No keyboard path for thread approvals; bot page uses a global event monitor | `K/ApprovalCard.swift:196`, `M/BotPage.swift:332` | `.keyboardShortcut` on Allow (Cmd+Return) and Not now (Esc) when the card is the focused or latest one. |
| Custom switch and segmented controls instead of native | `M/ActivityPages.swift:1904,2782`, `M/ComposerControls.swift:1044` | `Toggle(.switch)`, `Picker(.segmented)`; glass only where the system offers it. |
| 179 half-point font sizes (`size: 12.5`, `SFont.ui(11.5)`) | across `M/` | The 7-role scale of the design review (11, 12, 13, 14, 15, 20, 28). |
| Hidden focus rings | 5.1 Focus | Keep the system focus effect; draw a ring for custom controls. |
| Custom popover chrome (`fPopover`, 17 sites) next to native `.popover` (37) | `M/` | One: native `.popover` with Liquid Glass on macOS 26. |
| Four search field chromes | section 3.2 | One `FSearchField` (rounded, magnifier, clear button, Esc clears). |

### 6.2 iOS HIG

| Issue | Where | Expected |
|---|---|---|
| Targets under 44 pt | `MobileIconButton` 32 pt `I/MobileShell.swift:2433`; `MSInfoButton` 28 pt `I/MobileSettingsKit.swift:184`; `MobileErrorBanner` copy and dismiss 28 pt `I/MobileBanners.swift:25,38`; `MThreadCopyButton` 30 pt; `MobilePermissionChip` 36 pt wide `I/MobilePermissionChip.swift:56`; `ApprovalActions(.compact)` 26 pt | 44x44 hit area (visual can stay small, `contentShape` + frame). |
| Dynamic Type on shared components | `K/FondationUI.swift` (`FPill.font`, `FSectionHeader.titleFont`), `K/FStatusViews.swift`, `K/ApprovalCard.swift`, `K/StatusCapsule.swift`, `K/ThreadStatusStrip.swift`; reused by `I/MobileSettingsKit.swift:102,149` | Text styles (`relativeTo:`) on iOS. |
| Growth capped at 1.4x | `I/MobileType.swift:13` | Let AX sizes grow; switch layouts with `dynamicTypeSize.isAccessibilitySize`. |
| Swipe actions missing on lists that have row actions | `I/MobileBotsList.swift` (none), `I/MobilePRList.swift` (context menu only), `I/MobileMiscIssues.swift` (neither) | Trailing swipe for the main row action, context menu mirroring it. |
| "Not now" shown as destructive | `I/MobileBotTodayTab.swift:218` | Destructive role only for data loss. |
| 160 fixed `.system(size:)` in the iOS app | top: `I/MobileScreensReview.swift` (40), `I/MobileThreadGit.swift` (29), `I/MobileScreensConnection.swift` (23) | `Font.scaled` or text styles. |

---

## 7. Target component library

### 7.1 Principles

1. One API in FondationKit, platform rendering inside (`#if os(macOS)`), no `Mobile`/`Mac` prefix on
   shared views. App code keeps only screens and composition.
2. Tokens only: `FTone` for meaning, `ThemePalette` roles for surfaces and text, `FType` for type,
   `FMetrics` for spacing, radii and targets. `MStyle`, `MThread`, `AU`, `SettingsColors` and view-level
   `FStyle.hex` disappear (they become `ThemePalette` roles where a value is genuinely new).
3. Every interactive component takes a required accessibility label (or a visible title), sets an
   optional `fd.*` id through one modifier, and owns its pressed, disabled, loading, focus, hover and
   selected states.
4. Models stay in `FondationWidgetCore` when widgets need them (`FStatus`, `ApprovalVerb`), views in
   `FondationKit`.

### 7.2 Tokens

| Token | API | Notes |
|---|---|---|
| `FTone` | keep: `neutral, accent, success, warning, danger, needsYou, proactive` | `warning` and `needsYou` must differ by hue rule: `needsYou` = `FStatus.needsYouColor` only; delete `FondationPalette.amber` and `StatusCapsule.color(.progress)` in favour of `FTone.warning`. |
| `FType` (new) | `enum FType { caption, note, listBody, body, cardTitle, pageTitle, brand }`, `Font.f(_ role:, weight:)` | Mac sizes 11/12/13/14/15/20/28; iOS text styles `.caption .footnote .subheadline .body .headline .title2 .largeTitle`. |
| `FMetrics` | add `minTarget` (Mac 24, iOS 44), `radius.small 6 / card 10 Mac, 14 iOS / floating 20`, `disabledOpacity 0.4`, `controlHeight(.small/.regular/.large)` | Existing `rowMinHeight`, `hPadding`, `gap` stay. |
| `FMotion` | as in the design review (`snappy`, `spring`, `bounce`, `fade`) | Replaces local `.snappy(duration: 0.2)`. |
| `View.fID(_ id: String, value: String? = nil)` | wraps `accessibilityIdentifier` + `e2eMarker` | Single entry for `fd.*`; lint rejects other id schemes. |

### 7.3 Components (final API)

```swift
// Buttons
public struct FButton: View {
    public enum Role { case primary, secondary, destructive, plain }
    public enum Size { case small, regular, large }
    public init(_ title: String, systemImage: String? = nil, role: Role = .secondary,
                size: Size = .regular, isLoading: Bool = false, action: @escaping () -> Void)
}   // Mac: native .borderedProminent / .bordered / .borderless + controlSize. iOS: same, min 44 pt.
    // isLoading: spinner in place of the icon, width kept, action ignored.
public struct FIconButton: View {
    public init(_ label: String, systemImage: String, isActive: Bool = false,
                size: Size = .regular, action: @escaping () -> Void)
}   // label is required (VoiceOver + .help on Mac). Mac 28 pt with hover; iOS 44 pt hit area.
public struct FPressStyle: ButtonStyle { public enum Kind { case row, capsule, tile }; public init(_ kind: Kind) }

// Labels
public struct FPill: View { public init(_ text: String, systemImage: String? = nil, tone: FTone = .neutral, tint: Color? = nil) }
public struct FChip: View { public init(_ text: String, systemImage: String? = nil, onRemove: (() -> Void)? = nil) }
public struct FLabelPill: View { public init(_ name: String, color: Color?) } // forge labels, Mac and iOS

// Status
public struct FStatusLabel: View { public init(_ s: FStatus, mark: Mark = .symbol, text: String? = nil, role: FType = .note) }
public struct FStatusMark: View { public init(_ s: FStatus, size: Size = .regular) } // dot, symbol, or animated working mark
public struct FStatusCapsule: View {
    public init(tone: FTone, title: String, detail: String? = nil, mark: FStatusMark? = nil,
                action: (title: String, run: () -> Void)? = nil)
}   // one renderer for StatusCapsule (connection) and ThreadStatusStrip (thread state).

// Approvals (exist; extend)
ApprovalCard(subject:source:bot:message:command:...:disabled:isSending:onAnswer:)  // + isSending
ApprovalActions(subject:appName:allowsNote:disabled:size: .regular | .row, onAnswer:)  // .row replaces .compact, 44 pt on iOS
// Mac: Allow = Cmd+Return, Not now = Esc when focused or latest; controls 28 pt, trailing.
ApprovalTraceLine(decision:action:detail:)

// Errors, empty, loading, banners
FInlineError(_ error: HumanError, retry:)        // default path; String init kept for forms
FFieldError(_ text: String)                       // one line under a field, danger tone, announced
FEmptyState(_ title:, systemImage:, message:, action:)
FLoadingRows(count: Int = 3, rowHeight: CGFloat)  // skeleton, appears after 150 ms
public struct FBanner: View {
    public init(tone: FTone, systemImage: String, title: String, detail: String? = nil,
                actions: [FBannerAction] = [], onDismiss: (() -> Void)? = nil)
}   // replaces ShellBanner, MobileErrorBanner, NoticeBanner body; fd.error.card when tone == .danger.
FToastCenter.shared.show(_ text:, kind: .info | .success | .failure | .loading, action:)

// Structure
FSectionHeader(_ title:, footer:)                 // iOS: text style, scales
FGroup { rows }                                   // fGroupBackground + separators (SSection / MSSection core)
FSettingsRow(_ title:, subtitle:, systemImage:) { trailing }   // SRow / MSRowLayout core
FSwitchRow(_ title:, subtitle:, isOn:)            // native Toggle; label always set
FSegmented(selection:, options: [(id, title, systemImage?)], style: .native | .glass)
FSearchField(text:, prompt:)                      // Mac custom chrome once; iOS prefers .searchable
public struct FAvatar: View {
    public enum Kind { case bot(Bot), account(AccountAvatarCache.Entry), initials(String), project(String) }
    public init(_ kind: Kind, size: CGFloat, presence: FStatus? = nil)
}
```

What stays app-specific: timeline hosting (`MacTimelineHosted`, `MobileTimelineHosted`), composer
layout, navigation shells, the Mac menu bar and the iOS tab and sheet structure, attachment tiles
(different interaction), screens.

---

## 8. Migration order

Each step is one commit, builds on its own and can be reverted alone. Common checks:
- Kit: `swift test --package-path apple/Packages/FondationKit` (or `--filter` as noted).
- Mac build: `cd apple/Apps/FondationMac && xcodegen generate && xcodebuild -project FondationMac.xcodeproj -scheme FondationMac -destination 'platform=macOS,arch=arm64' build`.
- iOS build: same in `apple/Apps/FondationMobile` with `-destination 'generic/platform=iOS Simulator'`.
- E2E: `node scripts/e2e-user/run.mjs --only <ids>` (quick lane scenarios: A1 A5 B1 B2 B3 B4 B5 B8 C1 C2 C3 D1 F1 G3 H2).
- `scripts/check-file-size.sh` after each step.

| Step | Change | Files | Verify |
|---|---|---|---|
| 1 | Delete unused components | `K/ConnectionStatusViews.swift` (pill only), `K/ThreadB2Cards.swift` (`ApprovalTextScrollBox`), `I/MobileBotsList.swift` (`MobileBotStatusDot`), `M/FondationMacSupportTypes.swift` (`PaletteRowStyle`), `M/ComposerControls.swift` (`ComposerMenuHeader`, `ComposerMenuRow`, `PermissionsMenuButton`), `M/ComposerTimelineExtras.swift` (`MoreComposerControlsButton`), `I/MobileThreadComposerControls.swift` (`MobileDictationButton`), `I/MobileScreensUploads.swift` (`MobileScreensUploadChips`) | Mac and iOS builds; Kit tests. |
| 2 | Add `FType`, `FMetrics.minTarget/disabledOpacity/radius`, `View.fID`; make `FPill`, `FSectionHeader`, `FStatusLabel`, `ApprovalCard`, `StatusCapsule`, `ThreadStatusStrip` use `FType` (iOS text styles) | `K/FondationUI.swift`, `K/FStatusViews.swift`, `K/ApprovalCard.swift`, `K/StatusCapsule.swift`, `K/ThreadStatusStrip.swift`, new `K/FType.swift` | `swift test --filter FondationUITests`, `FStatusViewsTests`; both builds; E2E G1 (Dynamic Type, nightly), C1 C2 C3. |
| 3 | One amber: `FondationPalette.amber` and `StatusCapsule` progress color map to `FTone.warning` or `FStatus.needsYouColor` by meaning; approval dots use `needsYou` | `K/Theme.swift`, `K/StatusCapsule.swift`, 57 `FondationPalette.amber` sites (`M/ShellViews.swift:773`, `I/MobileThreadSideChatsRow.swift:60`, `M/SettingsPagesSystem.swift:512`...) | Kit tests; both builds; E2E G2 (light and dark), E3 (connection capsule). |
| 4 | Status renderers: add `FStatusMark` (with working animation), adopt `FStatusLabel` in `ThreadStatusLabel`, `MobileChatStatusGlyph`, `MacBotStatusText`, `MobileBotStatusText`; `MobileListStatus` keyed by `FStatus`, not strings | `K/FStatusViews.swift`, `M/SidebarThreadStatus.swift`, `I/MobileChatsOrganized.swift`, `I/MobileChatsList.swift`, `M/BotPage.swift`, `I/MobileBotPhone.swift` | `FStatusViewsTests` (+ cases for the mark); E2E A5, B2, B4, H2 (`fd.thread.status`, `fd.sidebar.thread.` values unchanged). |
| 5 | Replace ad hoc status dots with `FStatusMark` or `FPill` | sites listed in section 4 row `FStatus` (settings providers, engine sections, screen tabs, workflows, environments, `SStatusDot`) | Both builds; screenshots G2. |
| 6 | Approvals everywhere: `ApprovalActions(size: .row)` with 44 pt on iOS, adopt in iOS Today; add `isSending`; Mac shortcuts | `K/ApprovalCard.swift`, `I/MobileBotTodayTab.swift`, `M/BotTodayTab.swift`, `M/BotPage.swift` (retire `MacBotApprovalKeys` if the shortcut covers it) | `ApprovalVerbsTests`, `BotApprovalTextTests`; E2E C1 C2 C3 C4 C5 C6, G4 (keyboard). |
| 7 | Secondary approvals on the same verbs and `ApprovalActions` (device connector, remote desktop, MCP consent, link request, account device approval) | `K/DeviceConnectors.swift`, `M/SettingsRemoteDesktop.swift`, `K/TimelineMcpCards.swift`, `K/MobileThreadLinkRequest.swift`, `M/AccountConnectSettingsPage.swift`, `I/MobileAccountScreens.swift` | Kit tests; both builds; A2 (pairing approval code, nightly). |
| 8 | `FFieldError` + `FInlineError(HumanError)` for the 39 raw error texts, by area (one commit per area: settings Mac, account, PR sheets, chats list, thread panels, Kit cards) | section 4 row `FInlineError` | Builds; E2E A3 (`fd.pair.error` stays on the field), B7 (readable handoff error), A1 (`fd.error.card`). |
| 9 | `FBanner` in Kit; `ShellBanner` and `MobileErrorBanner` become thin wrappers, then call sites move; `fd.error.card` on danger banners | new `K/FBanner.swift`, `M/ShellViews.swift`, `I/MobileBanners.swift` | Builds; E2E B4, E2b, E3 (`fd.connection.banner`). |
| 10 | One notice surface: fold `NoticeBannerHost` placements into `NoticeSurfaceHost` (or the reverse, product call) | `K/NoticeViews.swift`, `K/AppNoticeViews.swift`, `M/ShellViews.swift:180`, `M/Toasts.swift:104`, `I/MobileShell.swift:2088` | Builds; E2E C5 (background approval), E3. |
| 11 | `FButton`, `FIconButton` (required label), `FPressStyle`; migrate `SButton`, `SIconButton`, `FIconButton`, `PanelIconButton`, `MobileIconButton` to wrappers first, then remove the 24 press styles | new `K/FButton.swift`, `M/SettingsComponents.swift`, `M/MacChrome.swift`, `K/SurfaceViews.swift`, `I/MobileShell.swift`, style owners in section 2 | `FondationUITests` (label required at compile time); builds; E2E G3 (audit, iOS), G4 (Mac keyboard). |
| 12 | Controls: `FSwitchRow`, `FSegmented`, `FSearchField`; delete `AUSwitch`, `AUSegmented`, `FSegmented` (or keep as `.glass` style), `MobileGlassSegments`, `MobileUsageSegments`, the bot workspace pair, the four Mac search fields | `M/ActivityPages.swift`, `M/ComposerControls.swift`, `M/ModelPickerMinimal.swift`, `I/MobileNativeTabs.swift`, `I/MobileUsage.swift`, `M/BotWorkspaceSection.swift`, `I/MobileBotWorkspace.swift`, `M/SettingsNavCards.swift`, `M/SettingsVoiceExtras.swift`, `M/SettingsProviderEditors.swift` | Builds; E2E B7 (`fd.composer.model`), G3, G4; check `.isSelected` in the AX tree (`mac-ax dump`, iOS `tree`). |
| 13 | `FPill(tint:)`, `FChip`, `FLabelPill`, `FAvatar`; replace `BotTag` pair, label pills, issue and PR avatars, `SidebarAccountAvatar`, project badges | `M/BotPage.swift`, `I/MobileBotsList.swift`, `M/PullRequestDetailPage.swift`, `I/MobileMiscIssues.swift`, `I/MobilePRShared.swift`, `M/SidebarAccountBar.swift`, `M/MacChrome.swift`, `I/MobileShell.swift` | `BotAvatarTests`; builds; G2 screenshots. |
| 14 | `FEmptyState` and `FLoadingRows` everywhere (15 empties, 8 skeletons) | section 2 rows "Empty states" and "Loading" | Builds; E2E A1 (`fd.empty.addProject`), H1 (thread skeleton). |
| 15 | Settings core: `FGroup`, `FSettingsRow`, `FSwitchRow` shared; `SSection`/`MSSection` and `SRow`/`MSRowLayout` become wrappers | `M/SettingsComponents.swift`, `I/MobileSettingsKit.swift`, new `K/FSettings.swift` | `FondationUITests`; builds; G1, G3. |
| 16 | Kit timeline cards: merge `Mobile*Card` and Mac cards (plan, feedback, handoff, link, MCP sign-in) into one card per request with platform layout; retire `MThread` tokens | `K/MobileThreadCards.swift`, `K/MobileThreadARequestCards.swift`, `K/MobileThreadLinkRequest.swift`, `K/TimelineRequestCards.swift`, `K/TimelineMachineCards.swift`, `K/SharedViews.swift`, `K/TimelineMcpCards.swift`, `K/MobileMcpSignIn.swift` | Kit tests; E2E B1 (`fd.plan.card`), C6, H1, H3 (no new jank). |
| 17 | Tokens cleanup: map `MStyle`, `AU`, `SettingsColors` to `ThemePalette` roles, ban `FStyle.hex` in views (lint in `scripts/`) | `I/MobileColors.swift`, `M/SettingsComponents.swift:7`, `M/ActivityPages.swift`, `K/FondationTheme.swift` | Builds; G2; theme switch by hand. |
| 18 | Ids: move every id to `fID`, rename non-`fd.*` ids, add the 15 missing ids and the new component ids to `CONTRACT.md`; add `fd.bot.segments` on Mac and `fd.approval.*` on Today rows (done in step 6) | `scripts/e2e-user/CONTRACT.md`, id sites | Full quick lane `node scripts/e2e-user/run.mjs --lane quick`. |
| 19 | Toasts: `FToastCenter` in Kit, Mac `ToastCenter` and iOS `MobileToast` adapt | `M/Toasts.swift`, `M/CloneToasts.swift`, `I/MobileActionFeedback.swift` | Builds; F1 (archive and undo toast). |

Order rationale: steps 1 to 5 change no layout and fix the vocabulary first (status, colour, type),
6 to 10 finish the review's CORE-1, THR-2 and notice work, 11 to 15 swap controls behind wrappers so
call sites move one area at a time, 16 to 19 are the large structural merges, last because they
touch the most files.

Reference captures: as the design review asks, each shared component gets a light and dark, small
and AX text capture in the E2E bench (`--references`), added in the step that introduces it.
