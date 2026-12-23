# Parity list, Mac to Windows

Source: `apple/Apps/FondationMac` at commit 8e13dc08 (origin/main), plus the files of `apple/Packages/FondationKit` that the Mac app draws.
Target: the Windows app, WinUI 3 and C#. Spec: `~/sdd/parity-spec.md`.

3003 lines in 26 areas: 2828 todo, 175 n/a with the reason in the line. One file per area.

## How to read it

- One line is one behavior or element group with a stable ID. A new line takes the next free number, a number is never reused. ISSUES and AUTOMATIONS have holes in their numbers: that is normal.
- `Exact English texts` are word for word. `{name}` is a value. `[U+2014]` stands for that character in the Swift text.
- `n/a: duplicate of X` means the line X is the one to build. `n/a: no Mac code uses this view` means the Swift type exists and the Mac app never shows it.
- A Swift text that says "Mac" is kept, with "Windows wording" in the Note. Those wordings are proposals.
- Routes and keys were read in the Swift code, not tested against a daemon.

## Areas, order and size

Size is the work on Windows, seen from the number of lines and the difficulty of the controls: S, M or L.

| Wave | Area | Content | Lines | todo | n/a | Size | Needs first | Windows folder (proposal) |
|---|---|---|---|---|---|---|---|---|
| 0 | [design](design.md) | Tokens, type scale, shared controls, icons, working mark, data charts | 245 | 235 | 10 | L | nothing | Theme/, Controls/, Icons/ |
| 0 | [shared-texts](shared-texts.md) | Error and status sentences of the request layer | 24 | 19 | 5 | S | core | crates/fondation-client-core |
| 1 | [shell](shell.md) | Windows, layout, navigation, menus, palette, shortcuts, banners, connection states | 213 | 202 | 11 | L | design | Shell/, Commands/ |
| 1 (daemon start), 4 (account) | [connect](connect.md) | Local daemon start and token, account, pairing, guest links, other apps | 85 | 83 | 2 | L | shell | Connect/, Daemon/ |
| 2 | [chats](chats.md) | Sidebar, chat rows, menus, snooze, folders, add project | 134 | 131 | 3 | L | shell | Chats/ |
| 2 | [markdown](markdown.md) | Markdown, code, tables, images, documents, MCP and machine cards | 125 | 119 | 6 | L | design | Markdown/, Media/, Cards/ |
| 2 | [composer](composer.md) | Message field, model picker, modes, triggers, queue, stash, home | 164 | 153 | 11 | L | shell | Composer/ |
| 2 | [thread](thread.md) | Header, timeline rows, scroll rules, minimap, find, subagents | 129 | 122 | 7 | L | shell, markdown (interface only) | Thread/ |
| 3 | [approvals](approvals.md) | Approval, question, plan, secret and worktree cards | 72 | 69 | 3 | M | thread, composer | Approvals/ |
| 3 | [notifications](notifications.md) | Toasts, notices, bell, system notifications, badge | 50 | 47 | 3 | M | shell | Notifications/ |
| 3 | [panel](panel.md) | Right panel, details card, files, terminal, side chat | 75 | 74 | 1 | L | shell | Panel/, Files/, Terminal/ |
| 3 | [git](git.md) | Git actions, diff, pull requests, conflicts | 198 | 194 | 4 | L | shell, panel frame | Git/ |
| 3 | [settings-general](settings-general.md) | Settings window, search, preferences, general pages, SnapShots | 160 | 147 | 13 | L | design, shell | Settings/ (frame), Settings/General/ |
| 4 | [browser](browser.md) | Browser panel, shared stream, cookies, emulators | 147 | 138 | 9 | L | panel frame | Browser/, Devices/ |
| 4 | [issues](issues.md) | Issues list and detail, map of linked machines | 87 | 87 | 0 | M | shell, git list controls | Issues/, LinkMap/ |
| 4 | [automations](automations.md) | Automations, schedules, workflows | 89 | 89 | 0 | M | shell | Automations/ |
| 4 | [settings-system](settings-system.md) | Source control, worktrees, environments, projects, diagnostics, archive | 182 | 161 | 21 | L | settings frame | Settings/System/ |
| 4 | [providers](providers.md) | Accounts, models, ACP, connectors, memory, backup | 174 | 161 | 13 | L | settings frame | Settings/Providers/, Settings/Memory/ |
| 4 | [extensions](extensions.md) | Extensions page, registry, extension notices | 26 | 24 | 2 | S | settings frame | Settings/Extensions/ |
| 4 | [usage](usage.md) | Usage page, account bar, limit rings | 50 | 47 | 3 | M | shell, design charts | Usage/ |
| 5 | [onboarding](onboarding.md) | Welcome guide, checklist, help, release notes, updates | 73 | 72 | 1 | M | connect, providers | Onboarding/, Help/ |
| 5 | [bots](bots.md) | Bot page, creation, day views, tray icon, stop hotkey | 152 | 144 | 8 | L | thread, approvals, notifications | Bots/ |
| 5 | [bots-settings](bots-settings.md) | Bot settings, channels, proactive rules | 100 | 85 | 15 | M | settings frame | Bots/Settings/ |
| 5 | [voice](voice.md) | Dictation, microphones, engines, read aloud | 103 | 95 | 8 | M | composer, settings frame | Voice/ |
| 5 | [health](health.md) | Health page and its charts | 82 | 76 | 6 | M | shell, design charts | Health/ |
| 5 | [remote-desktop](remote-desktop.md) | Host requests, settings, permissions, stream contract | 64 | 54 | 10 | M | settings frame, notifications | RemoteDesktop/ |

## Why this order

0. `design` first: every other list names its tokens and controls. `shared-texts` goes in the Rust core with the generic request of the spec (section 3), at the same time.
1. `shell`, and from `connect` only the local daemon start and its token (the DaemonLauncher, LocalDaemonAuth and KeepReachableAgent lines). Without a window and a daemon no screen can be tried.
2. The conversation: `chats`, `markdown`, `composer`, `thread`. With them the app can already be used every day, and they carry the largest risk (timeline with virtualization and streaming text).
3. What a running agent needs from the user, and the daily tools: `approvals`, `notifications`, `panel`, `git`, `settings-general` (it holds the settings frame that all settings pages need).
4. The other pages: `browser`, `issues`, `automations`, `settings-system`, `providers`, `extensions`, `usage`, the rest of `connect`.
5. What builds on several areas: `onboarding` (accounts, providers and daemon states), `bots`, `bots-settings`, `voice`, `health`, `remote-desktop`.

## What can be built at the same time

The Mac app puts several areas in the same big Swift files. The Windows app must not: one folder per area, as in the table. Then the areas of one wave share no file, if wave 1 delivers these seams first:

- a page registry, a panel surface registry and a settings page registry (as ContributionRegistry does, EXTENSIONS-016 to 018), so a page is added from its own folder;
- a command registry with the default keys (SHELL-045 to SHELL-120), so a command is added without editing the main window;
- a slot in the main window for the sidebar, the chat column, the composer, the right panel, the banners and the overlays;
- a timeline row registry (row type to template), so `approvals`, `markdown` and `bots` add rows without editing `thread`;
- one resource file of texts per area.

| Wave | At the same time | Watch |
|---|---|---|
| 0 | design, shared-texts | shared-texts is Rust only |
| 1 | shell, daemon part of connect | the shell owns the main window and the registries |
| 2 | chats, markdown, composer, thread | thread hosts the markdown control: agree on its interface on the first day. The new chat home is COMPOSER-093 and CHATS-099 |
| 3 | approvals, notifications, panel, git, settings-general | git shows its diff in the panel: the panel frame (PANEL-001 to 020) comes first |
| 4 | browser, issues, automations, settings-system, providers, extensions, usage, account part of connect | issues uses the list controls of git (filters, saved views, footer): keep them in Controls/ |
| 5 | onboarding, bots with bots-settings (one builder or two that agree), voice, health, remote-desktop | voice needs the microphone slot of the composer |

Swift files split between areas (read only the lines your list names):

- ActivityPages.swift: design 1-742, git 743-1469, issues 1470-1887, design 1888-1984, usage 1985-2767, design 2768-2847, automations 2848-3525, git 3526-3535, automations 3536-3612, git 3613-3644
- ComposerControls.swift: composer 1-1505, git 1506-1593, composer 1594-1855, voice 1856-2045, composer 2046-2078
- ComposerTimelineExtras.swift: composer 1-930, thread 931-1332, composer 1333-1867, approvals 1868-2320, composer 2321-2449
- FondationMacApp.swift: shell 1-793, chats 794-1986, thread 1987-2813, composer 2814-2984, panel 2985-3539, shell 3540-3768, chats 3769-3789, shell 3790-4005, chats 4006-4240, composer 4241-4423, shell 4424-4582
- MacChrome.swift: design 1-818, chats 819-1450, thread 1451-1656, design 1657-1700
- SettingsPagesAgents.swift: settings-general 1-411, browser 412-763, automations 764-917, settings-system 918-1284, settings-general 1285-1400
- SettingsPagesGeneral.swift: settings-general 1-687, voice 688-915, settings-general 916-949
- SharedViews.swift: thread 1-1445, approvals 1168-1445
- ShellViews.swift: shell 1-478, chats 479-1122
- SurfaceViews.swift: git 1-957, panel 958-2360, git 2361-2885, browser 2886-4062, panel 4063-4287

## Logic for the Rust core

These parts are rules, not screens, and Android needs the same ones: thread ordering, grouping, snooze and settle rules (CHATS), timeline blocks, folds and follow rule (THREAD), markdown and table parsing (MARKDOWN), diff parsing, split rows and conflict parsing (GIT), trigger ranking, follow-up and queue rules (COMPOSER), approval summaries and verbs (APPROVALS), notice rules (NOTIFICATIONS), key binding grammar and `when` expressions (SHELL), preference keys and defaults (SETGEN), schedule rules (AUTOMATIONS), usage figures (USAGE), health math (HEALTH), dictation text clean up (VOICE), human error texts (SHELL-205 and next, TEXTS).

## macOS services and the Windows replacement

| macOS | Windows proposal | Where |
|---|---|---|
| Menu bar of the app (AppKit) | No global menu bar: app menu button in the title bar, same items and keys | SHELL, BOTS |
| Menu bar extra | Tray icon with a flyout | BOTS-087, BOTS-088 |
| launchd agent, keep reachable | Logon task of `fondationd service install` | CONNECT-065 |
| Keychain | Credential Locker | CONNECT, SETSYS |
| Touch ID, LocalAuthentication | Windows Hello | CONNECT, REMOTE, BOTS |
| UserNotifications, Dock badge | App notifications with buttons, taskbar badge | NOTIFICATIONS |
| Sparkle | Signed package feed (texts to be written: Sparkle supplies them on the Mac) | ONBOARD-073 |
| ScreenCaptureKit, CGEvent, AX | Windows.Graphics.Capture, SendInput, UI Automation | REMOTE, SETGEN (SnapShots), BOTSET-090 |
| Global hotkeys | RegisterHotKey, a low level keyboard hook for "both Shift keys" | SETGEN (SnapShots), BOTS |
| TCC permissions | None. The UAC secure desktop and elevated windows stay out of reach | REMOTE-030, BOTSET-090 |
| WKWebView | WebView2 | BROWSER, MARKDOWN |
| Speech, AVAudioEngine | Windows speech or the daemon engines, WASAPI | VOICE |
| Calendar, Contacts, Location | Appointments, Contacts, Geolocator | PROVIDERS |
| AppleScript, Apple Mail | Outlook through COM, classic Outlook only, else unavailable | PROVIDERS |
| Terminal.app, Finder, Quick Look | Windows Terminal, Explorer, built-in preview | PANEL, PROVIDERS, COMPOSER |
| iOS simulators, iMessage, Virtualization framework, HealthKit | Cannot exist. n/a, with what the screen shows in their place | BROWSER, BOTSET, HEALTH |

## Decisions for the owner

1. Keys with Ctrl+Alt: on AZERTY and other European keyboards Ctrl+Alt is AltGr. Ctrl+Alt+E types the euro sign and Ctrl+Alt+2 and 3 type characters. Concerned: SHELL-057, 058, 064, 073, 084, 086, 095, 108, 109, 110 BOTS-001 and 002, and the panel surface keys (EXTENSIONS-018). Another modifier is needed for these commands.
2. In a terminal, Ctrl+C, Ctrl+D, Ctrl+W and the like belong to the shell program. The lists propose Ctrl+Shift there (SHELL-095 to 100, PANEL-063).
3. Quit guard (hold Cmd+Q): keep it on Ctrl+Q or drop it (SHELL-042, SHELL-044).
4. Settings rows hidden on the Mac because nothing reads them (31 uses of `unwiredSetting`): the lists say do not build them. The keys stay (SETGEN-159).
5. Failed commands (rename, delete, fork, compact) are stored but never shown on the Mac, only on the iPhone (TEXTS-004). Same silence on Windows, or a toast.
6. Code is not colored in the chat and in the files panel of the Mac, only on the iPhone (MARKDOWN-059 to 061). 1:1 means no colors on Windows.
7. A French title, "Nouveau thread", is visible for new chats in the Mac app (COMPOSER-164).
8. "There is no Android app yet." is shown in Settings (SETSYS-087) and will be wrong.
9. Destructive command warnings know only Unix commands and paths (APPROVALS): `del /s`, `format`, `C:\Windows` give no warning. A Windows rule list has to be written.
10. Bots allow apps by macOS bundle id (BOTS-062, 100, 104): the Windows daemon needs its own app id (exe path or AppUserModelId).
11. iOS simulators are n/a for a local Windows daemon. If the Windows app opens the environment of a Mac, the stream could work (BROWSER-135 to 138): not planned here.
12. Support e-mail, support page and help page are placeholders in the Swift code: the Help items that need them stay hidden (SHELL-212, ONBOARD-051).

## Coverage and checks

- All 205 Swift files of `Apps/FondationMac/Sources` belong to an area, every line of the split files too, and each file is named in the head of its area list. Files without user-visible content are named there with the reason.
- `check.py` (kept in `~/sdd/parity/.work-mac/`) verified for each line: seven cells, unique ID, the Swift file exists, the line number exists, the texts exist in the Swift sources (a value in braces is skipped), no em dash. Result: 0 errors. It also listed every sentence-like Swift text missing from a list. The ones left out are debug code, preview samples, log or assertion texts, and reasons that are never shown.
- A second check looked whether a quoted text is near its cited line: about 15 lines of 3003 are not (the texts come from a neighbour file or are assembled).
- A reach analysis by type name marked the shared code that no Mac code reaches.
- The numbers in the lines (8552) were compared with the cited Swift files: under 3 percent are not in them, and those are mostly computed values, line references and dates.
- By hand, next to the Swift code: 3 to 8 lines per area, about 90 in total, less than the ten per area that were asked. One wrong line was found and fixed (PANEL-007). Several notes were fixed too: hidden settings rows, the previewer registry, two source lines of the notifications page.

Not proven:
- Routes and payloads against a running daemon.
- The Fluent icon names in design.md: written from knowledge, check them against the font.
- The Windows data folder (`%LOCALAPPDATA%\Fondation`) and the other Windows paths: proposals.
- Pixel sizes were read in the code, not measured on screenshots. The Mac app was not run.
- Lines REMOTE-045 to 064 describe the host contract as the client code sees it. The helper itself (`apple/Tools/FondationComputerHelper`) is outside the target and was not listed.
- `HealthCollector.swift`: its last 108 lines (iPhone only) were not read.

Shared files without a Mac screen (area none): the request and model layer (`FondationAPI*.swift`, `Models.swift`, `RelayMux`, `AccountRelayTunnel`, `AccountNoise`, `AccountCrypto`, `AccountKeychain`, `WireCompatibility`, `WireFrameInbox`, `StreamFrameLimit`, `LongPoll`, `FondationLog`, `ThreadPageCache`, `RecentThreadPages`) belongs to the core list, its texts are in shared-texts.md. iPhone files (`Mobile*`, `*IOS`, `NoticeInboxSheet`, `ScreensComposerContext`, `MarkdownThreadB2*`, `MarkdownVideoPreview`, `PushRegistration`, `IncomingShareIntake`, `Haptics`, `FondationTurnActivity`, `FondationBotActivity`, `FondationDictationActivity`, `FondationWidget*`) belong to the mobile list. The two exceptions drawn by the Mac are listed: `MobileThreadFreshSession.swift` (THREAD-130) and `PreviewStreamMobile.swift` (BROWSER-145 to 147). `ChatPerfProbe` and `E2EMarker` are test tools. The Mac target has no widget extension and no live activity.

## File index of the Mac target

- approvals: WorktreeLayoutApproval
- approvals, composer, thread: ComposerTimelineExtras
- automations: AutomationPage, AutomationsSidebarSection, AutomationsSnapshot, SettingsScheduledEditor, WorkflowLinks
- automations, browser, settings-general, settings-system: SettingsPagesAgents
- automations, design, git, issues, usage: ActivityPages
- bots: BotInspector, BotIssueCard, BotJournalTab, BotPage, BotProfile, BotScreenTab, BotTodayTab, BotsMenuBar, BotsMenus, BotsRoomSheet, BotsSidebarSection, BotsStopHotkey, NewBotSheet, NewBotSheetParts, NewBotSheetView, ProactivePanelOpener
- bots-settings: BotChannelsSettings, BotEngineSection, BotPermissionsSheet, BotProactiveSettings, BotSettingsSections, BotSettingsSheet, BotSettingsTab, BotTeamSettingsSection, BotVMCreateSheet, BotVMSetupGuide, BotWorkspaceSection, SettingsBots
- browser: BrowserCookieImport, BrowserCookieReader, BrowserLocalhost, ServerBrowserPanel
- chats: AddProjectSheet, ProjectIconPicker, ShellNoProject, SidebarConfirmations, SidebarDropInject, SidebarIsolation, SidebarProjectOrder, SidebarRowLayout, SidebarRowLayoutSheet, SidebarThreadStatus, ThreadAccountChip, ThreadDrafts, ThreadLinkBadge
- chats, composer, panel, shell, thread: FondationMacApp
- chats, design, thread: MacChrome
- chats, shell: ShellViews
- composer: ComposerCitations, ComposerContextRow, ComposerDraftModel, ComposerNewlineKey, ComposerPermissionChip, ComposerTriggers, MacAttachmentTray, MacFollowUpRouting, ModelPickerMinimal, PreviousWorktreeChoice
- composer, git, voice: ComposerControls
- connect: AccountConnectSettingsPage, DaemonHelperRegistration, DaemonLauncher, KeepReachableAgent, SettingsAccountVoiceExtras, UseInAnotherAppSheet
- design: AccentPaletteCards, AppFontsRoot, ComposerIcons, EffortBars, MacThemePicker, MacWorkingIndicatorPicker, SettingsComponents, SettingsSegmented, ThemeEditorSheet, TranslucentSidebarView, WordmarkHeroSnapshots
- extensions: SettingsExtensions
- git: ActivityListChrome, ForgeFlowViews, GitActions, PullRequestCodeExtras, PullRequestDetailPage, PullRequestDiffFileView, PullRequestGuideTab, PullRequestLineComments, PullRequestLinkRoute, PullRequestReviewThreads, PullRequestScopeBar, PullRequestSheets
- health: HealthSnapshots, MacHealthPage
- issues: EnvironmentLinkMap, IssueDetailPage
- notifications: CloneToasts, ProviderUpdateToasts, SettingsNotifications, ThreadNotifier, Toasts
- onboarding: AppUpdater, FirstRunGate, MacHelpSupport, MacWhatsNew, WelcomeConnectSection, WelcomeSetupChecklist, WelcomeView, WhatsNewSnapshots
- panel: EnvCardPeek, EnvSSHRouteHint, PanelExtras, PanelSurfaceLauncher, PanelTabStrip, RightSurface
- providers: AddProviderSheet, MacConnectors, ProviderEnvVarRow, SettingsAccounts, SettingsAcp, SettingsMemory, SettingsProviderAccountRow, SettingsProviderEditors, SettingsProviderModels, SettingsProviders, SettingsW3ProviderSources
- remote-desktop: ComputerHelperLauncher, RemoteDesktopRequests, RemoteDesktopSetup, RemoteDesktopSetupSnapshots, SettingsRemoteDesktop
- settings-general: MacSettingsSync, RestartResumeSetting, SettingsAppearanceExtras, SettingsImportSection, SettingsNavCards, SettingsPageTools, SettingsPerfProbe, SettingsPrefs, SettingsRootView, SettingsSnapShots, SettingsUnwired, SettingsW3Labs, SettingsWidgets
- settings-general, voice: SettingsPagesGeneral
- settings-system: DeviceAgentAccessSync, DeviceSourcesSync, DiagnosticsSharingControls, SettingsAboutExtras, SettingsBackgroundActivity, SettingsCheckoutScope, SettingsDeviceHosts, SettingsDiagnostics, SettingsEnvironmentsExtras, SettingsPagesSystem, SettingsPairedClients, SettingsProjectsExtras, SettingsTelemetry, SettingsTraceDiagnostics, SettingsW3Devices, SettingsW3Inheritance, SettingsW3Projects, SettingsW3Secrets, SourceHostDetails
- shell: CoordinatorMenu, FondationMacSupportTypes, KeybindingExtras, LocalDaemonToken, MacFrameProbe, Palette, PaletteGroups, PanelAnimation, QuitShortcutGuard, ReleaseEnvironmentGuard, ScreenReaderSupport, SettingsKeybindings, SettingsView, ShellCommands, ShellMenu
- thread: ActivityBreadcrumb, ExpandableErrorText, SubagentsPanel, ThreadGoalMergeWorkspace, TimelineAppKit, TimelinePerf, TimelineRowActions, TimelineSubagentStatus, TimelineThreadHeader
- usage: SidebarAccountBar, SidebarLimitRing, UsageExtras, UsageLimitRefill, UsageLimitsSetup
- voice: DictationAutoScroll, DictationViews, SettingsReadAloud, SettingsVoiceExtras, SettingsVoiceMicTest, SettingsW3Voice
