# Parity list: iPhone and iPad app, for Android

Source: `apple/Apps/FondationMobile` at commit 8e13dc08 of `origin/main` (the base of `feat/platforms`), and the views of `apple/Packages/FondationKit` that this app shows.
Target: the Android app. The state "On Android today" is `origin/feat/android-app` at ce08b057.
Spec: `~/sdd/parity-spec.md`.

3203 lines: 3027 to build, 74 that describe an element already listed in another area, 102 that do not apply (reason on each line).

## How to read a line

- IDs are stable. New lines get the next number of their area. Never renumber.
- `todo`: to build. A line becomes `done` only with a named test or a screenshot (spec, section 4).
- `n/a: same element as X`: two areas met the same element. Build and test it once, under X. Read both lines: each can hold a detail that the other lacks.
- `n/a: test hook`, `n/a: dead code`, `n/a: Mac only`: nothing to build. The line stays so that nobody looks for the feature again.
- Texts are word for word. `{name}` is a value put in the text. `{em dash}` stands for that character in the source text.
- Paths are relative to `apple/`. The line number is where the behavior starts.
- Each area file ends with the files that have no visible content and with its doubts. Read the doubts before you build.


## Areas

| Step | File | ID prefix | Lines | todo | Same as another line | n/a | Size | On Android today |
|---|---|---|---|---|---|---|---|---|
| 1 | [design.md](design.md) | DSGN | 54 | 37 | 12 | 5 | M | theme/ exists with other colors (Material indigo), no tokens |
| 1 | [shell.md](shell.md) | SHELL | 114 | 96 | 8 | 10 | L | MainActivity with 5 routes and snackbars |
| 2 | [connect.md](connect.md) | CONN | 100 | 92 | 1 | 7 | L | pairing and e-mail sign-in exist, texts and states differ |
| 2 | [environments.md](environments.md) | ENV | 58 | 55 | 0 | 3 | M | machine screen with name, state, sign out |
| 2 | [chats.md](chats.md) | CHATS | 147 | 138 | 6 | 3 | L | plain grouped list with two badges |
| 2 | [home.md](home.md) | HOME | 70 | 67 | 1 | 2 | L | title, project chips, text field, send |
| 2 | [add-project.md](add-project.md) | PROJ | 25 | 25 | 0 | 0 | M | absent |
| 2 | [ipad.md](ipad.md) | PAD | 60 | 53 | 2 | 5 | M | absent |
| 3 | [thread.md](thread.md) | THREAD | 137 | 113 | 19 | 5 | L | top bar, list, error line |
| 3 | [timeline.md](timeline.md) | TL | 84 | 77 | 0 | 7 | L | list that follows the end, user and assistant rows |
| 3 | [timeline-items.md](timeline-items.md) | ITEM | 62 | 61 | 0 | 1 | M | tool rows as plain text |
| 3 | [message-content.md](message-content.md) | MSG | 111 | 96 | 13 | 2 | L | Markdown through a library, no actions |
| 4 | [composer.md](composer.md) | COMP | 97 | 91 | 5 | 1 | L | text field, Send or Stop |
| 4 | [attachments.md](attachments.md) | ATT | 83 | 81 | 1 | 1 | M | absent |
| 4 | [approvals.md](approvals.md) | APPR | 131 | 128 | 0 | 3 | L | Allow and Deny, one free text answer |
| 4 | [thread-relations.md](thread-relations.md) | REL | 117 | 110 | 1 | 6 | L | absent |
| 4 | [notifications.md](notifications.md) | NOTIF | 81 | 78 | 0 | 3 | L | FCM token, 3 channels, tap opens the thread |
| 5 | [settings-general.md](settings-general.md) | SETG | 143 | 137 | 0 | 6 | L | absent |
| 5 | [git.md](git.md) | GIT | 149 | 148 | 0 | 1 | L | absent |
| 5 | [pull-requests.md](pull-requests.md) | PR | 146 | 145 | 0 | 1 | L | absent |
| 5 | [issues.md](issues.md) | ISS | 45 | 45 | 0 | 0 | M | absent |
| 5 | [files.md](files.md) | FILES | 74 | 74 | 0 | 0 | M | absent |
| 5 | [terminal.md](terminal.md) | TERM | 42 | 42 | 0 | 0 | M | absent |
| 5 | [browser.md](browser.md) | BROW | 79 | 78 | 0 | 1 | L | absent |
| 6 | [settings-appearance.md](settings-appearance.md) | SETA | 56 | 51 | 3 | 2 | M | absent |
| 6 | [settings-agents.md](settings-agents.md) | SETB | 87 | 86 | 0 | 1 | L | absent |
| 6 | [usage.md](usage.md) | USE | 67 | 66 | 0 | 1 | M | absent |
| 6 | [voice.md](voice.md) | VOICE | 87 | 83 | 0 | 4 | L | absent |
| 6 | [help.md](help.md) | HELP | 39 | 38 | 0 | 1 | S | absent |
| 7 | [bots.md](bots.md) | BOT | 124 | 119 | 0 | 5 | L | absent |
| 7 | [bot-settings.md](bot-settings.md) | BOTSET | 116 | 113 | 1 | 2 | L | absent |
| 7 | [automations.md](automations.md) | AUTO | 102 | 97 | 1 | 4 | M | absent |
| 7 | [workflows.md](workflows.md) | WF | 47 | 46 | 0 | 1 | M | absent |
| 8 | [widgets.md](widgets.md) | WID | 128 | 124 | 0 | 4 | L | absent |
| 8 | [live-activities.md](live-activities.md) | LIVE | 43 | 41 | 0 | 2 | M | absent |
| 8 | [health.md](health.md) | HEALTH | 63 | 62 | 0 | 1 | L | absent |
| 8 | [remote-desktop.md](remote-desktop.md) | RDP | 35 | 34 | 0 | 1 | L | absent |
| | Total | | 3203 | 3027 | 74 | 102 | | |

Size is the work on Android with the shared logic already in the core: S is a few simple screens, M is one screen family with several states, L is a screen family with its own engine, many states or a native part. It is a judgment from the lists, not a measurement.

## Build order, and why

Before step 1, the core needs the generic authenticated call, its byte variant and the generic event subscription (spec, section 3). Nearly every line that has a route needs them. Reading a daemon KV value is also missing: only `putKv` exists.

1. **design, shell.** Colors, type, spacing, cards, buttons, haptics and motion are used by every screen. The shell gives the tabs, the stacks, the deep links, the toasts and the opening screen.
2. **connect, environments, chats, home, add-project, ipad.** Without a connection model nothing can show its offline state. Then the ways to reach a thread. The tablet layout comes here because it decides how lists and details are placed: later it means a second pass on each screen.
3. **thread, timeline, timeline-items, message-content.** The heart of the app, and the largest risk for performance (a list that stays on its end while text streams).
4. **composer, attachments, approvals, thread-relations, notifications.** They sit in the thread screen. Notifications answer approvals through the same outbox.
5. **settings-general, git, pull-requests, issues, files, terminal, browser.** settings-general brings the shared settings rows (SETG-030 and next) that step 6 and bot-settings need. The others are the work panels of a thread.
6. **settings-appearance, settings-agents, usage, voice, help.**
7. **bots, bot-settings, automations, workflows.** They reuse the thread, the approval cards, the settings rows and the data cards of design.
8. **widgets, live-activities, health, remote-desktop.** Each needs a native part (Glance, Live Updates, Health Connect, MediaCodec) and none blocks another area.

## What can be built at the same time

Checked on the Swift files that the lines quote (lines marked as the same element are left out). Two areas are "free" of each other when no Swift file of the mobile app is quoted by both.

- **Step 1:** design first, at least its colors, type and motion, then shell.
- **Step 2:** connect with chats, home, add-project or ipad. chats with neither ipad nor home (they share the list and its header). environments shares the account and connection status files with connect: same builder, one after the other.
- **Step 3:** no area is free of another. The thread screen, the timeline and the rows all meet in `MobileShell.swift` and `MobileTimelineCollection.swift`. One builder does thread, then timeline. message-content and timeline-items can run beside them if the row interface (item, callbacks, scopes) is fixed first, since their own files are separate views.
- **Step 4:** all five meet in `MobileShell.swift` (what opens them), and their own views are separate. They can run at the same time once the thread screen has a slot for each: above the composer, in the composer, sheets. composer and attachments also share the composer files: same builder.
- **Step 5:** three groups are free of each other: settings-general with git; pull-requests with files; issues with git. terminal, git and browser meet in the work panel (`MobilePanels.swift`): build the panel frame first (PAD and GIT-095 and next), then all three can run.
- **Step 6:** usage with either settings area; help and voice with usage except the entry in the shell. settings-appearance and settings-agents share only `MobileSettingsPages.swift`.
- **Step 7:** automations with bot-settings or workflows; workflows with everything. bots and bot-settings share the bot page files: same builder, or bots first.
- **Step 8:** all four at the same time (widgets and live-activities only share one settings page; health and remote-desktop only their entry points in the chats list).

On Android give each area its own package under `ui/`. What stays common is the navigation graph, the strings, the theme and the core client: one owner, small commits.

## Decisions that the owner has to take

1. **Sign in with Apple** (CONN-012, 013, 030) is n/a: the account service takes only the token of the Apple sheet. An account made with Apple alone cannot sign in on Android until it has an e-mail, a GitHub link or a passkey, or until the service has a web flow.
2. **Words "Mac", "iPhone", "Apple Health"** are in many texts (connection, failures, help, privacy policy, voice, health). Word for word is the rule of the spec, but on an Android phone "this iPhone" is false. Suggested rule: change only the name of the device itself, and keep the rest.
3. **Default theme**: the iPhone app is dark by default, whatever the system says (DSGN-002). The Android app follows the system today. 1:1 means dark.
4. **Faults of the iPhone app** (next section): copy them or not. A line describes what the code does, faults included.
5. **Push while the app is closed** for live activities needs the Firebase project and a new path in the daemon and in the account service.

## Faults and dead code found in the iPhone app

None of it was changed. Details are in the doubts of each area.

- Project page, "Remove checkout": the alert speaks of one checkout, the action deletes the whole project (SETA-052, checked in the code: both alerts call the same `remove()`).
- Tokens for GitHub and GitLab hosts entered on the phone are stored on the phone, and no code of the app was found that reads them (settings-agents).
- Voice has two sets of cloud settings. Dictation reads only one of them (voice).
- The "Ultracode" switch stores a value that nothing sends. `/compact` and `/fork` in the slash menu only remove their token, and `/btw`, which says "Same as /side", is sent as a normal message (COMP-049, COMP-097, checked in the code).
- A picture chosen in a review comment is counted but not sent (git).
- The privacy policy says there is no crash reporting, while Diagnostics offers "Share crash reports" (settings-general).
- Help addresses are placeholders that end in `.invalid`, so the online help rows are hidden (help).
- A turn that the user stops ends its Live Activity as "Done" (live-activities).
- The files viewer always uses the dark syntax colors, also in a light theme (files).
- The command palette opens only with Cmd+K on a hardware keyboard: a phone user cannot reach it, nor the Workflows screen that opens from it (shell, workflows, checked with grep).
- Three old layouts are still in the code and not in a normal run: the first root view (`FONDATION_LEGACY_UI`), the web shell (`FONDATION_WEB_SHELL`) and the iPad branches of `MobileNativeRoot`.
- Previews of Office files, databases and notebooks exist in FondationKit but only the Mac reaches them (files).
- The app is English. The permission texts of `project.yml` (camera, microphone, photos, local network) are in French, except the Face ID text. Android needs English permission explanations of its own.

## What was checked, and what was not

- Every Swift file of the target is in the table below: 257 in the app, the extensions and the shared folder, and 7 test files.
- A script checked each line: number of cells, IDs without gaps, target, source file and line that exist, no em dash. It also looked for each quoted text in the Swift source. The remaining differences are texts that the code builds from pieces (plurals, joined parts) and texts with escaped quotes.
- A second script took the literals of texts, buttons, menus, alerts and labels in the mobile files and looked for them in the lists. What was left was built from pieces, a test value or dead code, plus two texts of the Projects page that were missing and are now SETG-143. The same test on the views of FondationKit found nothing missing.
- Ten random lines of each area were compared with the code by hand. One source line was a few lines off and is fixed (PAD-054). No behavior was wrong.
- Not checked: nothing was run. No screenshot of the iPhone app was made, and no daemon was called. Routes come from the Swift client, not from the daemon source. Limits that only the daemon knows are quoted from the client or from the widget specification.
- Not checked: the mapping from HealthKit types to Health Connect record types (HEALTH area) and the remark that Android phones have no Lock Screen widgets (WID-006). Both come from memory: read the Android documentation before you build.
- Behaviors that show no text (gestures, timings, colors) could only be checked by reading and by the samples. This is where a forgotten detail is most likely. The builder must read the Swift files named by the area, not only its lines.


## Every Swift file of the target and where it is described

Made from the lists. "Main area" is the area that read the file in full. The other areas quote some of its lines.

| File (under apple/Apps/FondationMobile/) | Main area | Lines that quote it | Other areas |
|---|---|---|---|
| NotificationContent/NotificationViewController.swift | approvals | 6 (from APPR-124) |  |
| Shared/CustomWidgetIntents.swift | widgets | 3 (from WID-037) |  |
| Shared/CustomWidgetRenderer.swift | widgets | 30 (from WID-042) |  |
| Shared/CustomWidgetTheme.swift | widgets | 16 (from WID-044) |  |
| Shared/FondationBotIntents.swift | live-activities | 1 (from LIVE-039) |  |
| Shared/FondationDictationIntents.swift | voice | 1 (from VOICE-082) |  |
| Shared/FondationTurnIntents.swift | live-activities | 2 (from LIVE-019) |  |
| Sources/FondationMobileApp.swift | shell | 9 (from SHELL-001) | ipad, live-activities, notifications, pull-requests, settings-agents, thread |
| Sources/MobileAccountScreens.swift | connect, environments | 49 (from CONN-001) |  |
| Sources/MobileActionFeedback.swift | shell | 6 (from SHELL-091) |  |
| Sources/MobileApprovalOutbox.swift | approvals | 14 (from APPR-110) |  |
| Sources/MobileAttachmentChipRow.swift | attachments | 5 (from ATT-025) |  |
| Sources/MobileAttachmentScreen.swift | attachments | 7 (from ATT-074) |  |
| Sources/MobileAttachmentTray.swift | attachments | 38 (from ATT-001) | settings-general |
| Sources/MobileAutomations.swift | automations | 45 (from AUTO-001) |  |
| Sources/MobileBanners.swift | shell | 3 (from SHELL-097) | thread |
| Sources/MobileBotActivity.swift | bots | 7 (from BOT-094) | live-activities |
| Sources/MobileBotChannels.swift | bot-settings | 13 (from BOTSET-071) |  |
| Sources/MobileBotChrome.swift | bots | 1 (from BOT-059) |  |
| Sources/MobileBotEngineSection.swift | bot-settings | 10 (from BOTSET-039) |  |
| Sources/MobileBotIssue.swift | bots | 3 (from BOT-052) |  |
| Sources/MobileBotJournalTab.swift | bots | 9 (from BOT-113) |  |
| Sources/MobileBotPage.swift | bots | 13 (from BOT-043) | bot-settings |
| Sources/MobileBotPhone.swift | bots | 10 (from BOT-033) | bot-settings |
| Sources/MobileBotProactiveSettings.swift | bot-settings | 13 (from BOTSET-051) |  |
| Sources/MobileBotProfile.swift | bot-settings | 7 (from BOTSET-064) |  |
| Sources/MobileBotScreenTab.swift | bots | 9 (from BOT-104) |  |
| Sources/MobileBotSettingsSections.swift | bot-settings | 8 (from BOTSET-005) | bots |
| Sources/MobileBotSettingsTab.swift | bot-settings | 23 (from BOTSET-017) |  |
| Sources/MobileBotSheet.swift | bot-settings | 11 (from BOTSET-001) |  |
| Sources/MobileBotSurface.swift | bots | 1 (from BOT-068) |  |
| Sources/MobileBotTodayTab.swift | bots | 18 (from BOT-069) |  |
| Sources/MobileBotWorkspace.swift | bot-settings | 9 (from BOTSET-085) |  |
| Sources/MobileBotsAvatarStrip.swift | bots | 7 (from BOT-001) |  |
| Sources/MobileBotsList.swift | bots | 26 (from BOT-009) | bot-settings |
| Sources/MobileBotsStrip.swift | bots | 1 (from BOT-009) | bot-settings |
| Sources/MobileBotsTeam.swift | bot-settings | 4 (from BOTSET-095) |  |
| Sources/MobileChatUI.swift | thread | 4 (from THREAD-034) | timeline |
| Sources/MobileChatsHeader.swift | home | 4 (from HOME-017) | chats, remote-desktop |
| Sources/MobileChatsLanding.swift | home | 13 (from HOME-002) | bots, health, remote-desktop |
| Sources/MobileChatsList.swift | chats | 92 (from CHATS-001) | automations, bots, environments, health, home, ipad, message-content, notifications, remote-desktop, thread-relations, usage |
| Sources/MobileChatsListBulk.swift | chats | 6 (from CHATS-079) |  |
| Sources/MobileChatsOrganized.swift | chats | 16 (from CHATS-011) | environments |
| Sources/MobileChatsPager.swift | home | 7 (from HOME-021) |  |
| Sources/MobileChatsPagerTabBar.swift | home | 3 (from HOME-024) |  |
| Sources/MobileChrome.swift | timeline-items | 13 (from ITEM-001) | bots, timeline |
| Sources/MobileColors.swift | design | 3 (from DSGN-001) |  |
| Sources/MobileComposerInbox.swift | composer | 1 (from COMP-041) |  |
| Sources/MobileComposerLogic.swift | composer | 14 (from COMP-002) |  |
| Sources/MobileComposerParts.swift | composer | 13 (from COMP-001) | attachments, message-content, settings-appearance, settings-general, thread, voice |
| Sources/MobileComposerViews.swift | composer | 37 (from COMP-012) | attachments, chats, voice |
| Sources/MobileConnectionPresence.swift | connect | 6 (from CONN-080) | design, thread |
| Sources/MobileConnectionStatus.swift | connect, environments | 7 (from CONN-086) | bots |
| Sources/MobileConnectors.swift | settings-agents | 22 (from SETB-047) | health |
| Sources/MobileCoordinatorLimits.swift | settings-general | 1 (from SETG-074) |  |
| Sources/MobileCustomWidgets.swift | widgets | 28 (from WID-097) |  |
| Sources/MobileDiagnosticsSharing.swift | settings-general | 2 (from SETG-118) |  |
| Sources/MobileDictationAutoScroll.swift | voice | 1 (from VOICE-056) |  |
| Sources/MobileDictationBackground.swift | voice | 4 (from VOICE-083) |  |
| Sources/MobileDictationLive.swift | voice | 11 (from VOICE-069) |  |
| Sources/MobileE2E.swift | shell | 1 (from SHELL-112) |  |
| Sources/MobileEnvironments.swift | environments | 18 (from ENV-001) | message-content, pull-requests, remote-desktop |
| Sources/MobileFadingHeader.swift | shell | 1 (from SHELL-060) |  |
| Sources/MobileFileOpen.swift | timeline | 1 (from TL-040) |  |
| Sources/MobileFilesGlassGroup.swift | files | 1 (from FILES-073) |  |
| Sources/MobileFollowUpSettings.swift | settings-general | 2 (from SETG-058) | composer |
| Sources/MobileFrameProbe.swift | ipad | 1 (from PAD-060) |  |
| Sources/MobileHealthScreen.swift | health | 2 (from HEALTH-001) |  |
| Sources/MobileHelpSettings.swift | help | 12 (from HELP-023) |  |
| Sources/MobileHome.swift | home | 5 (from HOME-001) |  |
| Sources/MobileHomeContinueCard.swift | home | 3 (from HOME-009) |  |
| Sources/MobileHostLaunch.swift | environments | 2 (from ENV-031) |  |
| Sources/MobileHostPressure.swift | environments | 5 (from ENV-054) | notifications |
| Sources/MobileHostRelaunch.swift | environments | 5 (from ENV-033) |  |
| Sources/MobileHostRelaunchRenders.swift | environments | 1 (from ENV-039) |  |
| Sources/MobileLanguage.swift | settings-general | 1 (from SETG-142) |  |
| Sources/MobileLaunchRoute.swift | shell | 8 (from SHELL-018) | ipad, settings-general |
| Sources/MobileListsExtras.swift | chats | 4 (from CHATS-094) | composer |
| Sources/MobileMiscArchive.swift | chats | 8 (from CHATS-128) |  |
| Sources/MobileMiscCommandPalette.swift | shell | 12 (from SHELL-079) | chats, ipad, thread-relations, workflows |
| Sources/MobileMiscFiles.swift | files | 71 (from FILES-001) | message-content |
| Sources/MobileMiscIssues.swift | issues | 44 (from ISS-001) | message-content, workflows |
| Sources/MobileMiscWelcome.swift | help | 8 (from HELP-001) | shell |
| Sources/MobileMiscWorkflows.swift | workflows | 45 (from WF-002) |  |
| Sources/MobileMiscZip.swift | files | 5 (from FILES-063) |  |
| Sources/MobileModelPickerPrefs.swift | composer | 2 (from COMP-061) | settings-general |
| Sources/MobileModelSelects.swift | composer | 1 (from COMP-082) |  |
| Sources/MobileNativeRoot.swift | shell | 39 (from SHELL-011) | add-project, help, home, issues, message-content, pull-requests, terminal, thread, thread-relations, usage, voice, widgets |
| Sources/MobileNativeTabs.swift | shell | 15 (from SHELL-030) | home, ipad, settings-general |
| Sources/MobileNewBotSheet.swift | bot-settings | 14 (from BOTSET-101) |  |
| Sources/MobileNewMessagesPill.swift | thread | 1 (from THREAD-047) |  |
| Sources/MobileNoticeCenter.swift | notifications | 9 (from NOTIF-015) | environments |
| Sources/MobilePRCompletions.swift | pull-requests | 2 (from PR-096) |  |
| Sources/MobilePRDetail.swift | pull-requests | 40 (from PR-040) |  |
| Sources/MobilePRFiles.swift | pull-requests | 16 (from PR-098) |  |
| Sources/MobilePRFixture.swift | pull-requests | 1 (from PR-039) |  |
| Sources/MobilePRList.swift | pull-requests | 37 (from PR-001) |  |
| Sources/MobilePRReviewGuide.swift | pull-requests | 13 (from PR-114) |  |
| Sources/MobilePRShared.swift | pull-requests | 13 (from PR-019) |  |
| Sources/MobilePRSheets.swift | pull-requests | 17 (from PR-079) | message-content |
| Sources/MobilePairing.swift | connect | 5 (from CONN-064) | shell |
| Sources/MobilePairingIntro.swift | connect | 5 (from CONN-070) |  |
| Sources/MobilePanelHeader.swift | ipad | 1 (from PAD-055) |  |
| Sources/MobilePanels.swift | ipad | 6 (from PAD-045) | browser, chats, git, terminal |
| Sources/MobileParityW3.swift | connect | 3 (from CONN-061) | pull-requests |
| Sources/MobilePermissionChip.swift | composer | 4 (from COMP-029) |  |
| Sources/MobileProjectGrouping.swift | chats | 3 (from CHATS-089) |  |
| Sources/MobilePush.swift | notifications | 4 (from NOTIF-020) |  |
| Sources/MobileRailBackButton.swift | shell | 1 (from SHELL-056) |  |
| Sources/MobileRemoteDesktop.swift | remote-desktop | 5 (from RDP-001) |  |
| Sources/MobileRoundBarButton.swift | shell | 3 (from SHELL-053) | home |
| Sources/MobileScreensA11yDump.swift | ipad | 1 (from PAD-059) |  |
| Sources/MobileScreensAddProject.swift | add-project | 25 (from PROJ-001) | message-content |
| Sources/MobileScreensBrandMark.swift | design | 6 (from DSGN-016) | home |
| Sources/MobileScreensBrowser.swift | browser | 54 (from BROW-001) | message-content, pull-requests |
| Sources/MobileScreensCitation.swift | message-content | 8 (from MSG-076) |  |
| Sources/MobileScreensConnection.swift | connect, environments | 12 (from CONN-079) |  |
| Sources/MobileScreensConnectionNotice.swift | connect | 3 (from CONN-088) | terminal |
| Sources/MobileScreensContext.swift | attachments | 13 (from ATT-058) |  |
| Sources/MobileScreensEnvironmentPicker.swift | home | 6 (from HOME-059) |  |
| Sources/MobileScreensFavicon.swift | design | 1 (from DSGN-024) |  |
| Sources/MobileScreensGuestShare.swift | thread-relations | 9 (from REL-082) |  |
| Sources/MobileScreensIPad.swift | ipad | 13 (from PAD-003) | shell |
| Sources/MobileScreensIPadInspectorThread.swift | ipad | 4 (from PAD-049) |  |
| Sources/MobileScreensListToggleRow.swift | settings-general | 1 (from SETG-036) |  |
| Sources/MobileScreensLocalPreview.swift | browser | 8 (from BROW-037) |  |
| Sources/MobileScreensPasteField.swift | attachments | 4 (from ATT-050) |  |
| Sources/MobileScreensPiP.swift | browser | 4 (from BROW-029) |  |
| Sources/MobileScreensPreviewHost.swift | browser | 2 (from BROW-026) |  |
| Sources/MobileScreensRepositoriesPicker.swift | home | 4 (from HOME-065) |  |
| Sources/MobileScreensReview.swift | git | 20 (from GIT-075) | attachments |
| Sources/MobileScreensRouter.swift | shell | 5 (from SHELL-025) | bots, browser, design, terminal, thread-relations, timeline-items |
| Sources/MobileScreensSecretField.swift | voice | 1 (from VOICE-021) |  |
| Sources/MobileScreensTaskBranchPicker.swift | automations | 5 (from AUTO-093) |  |
| Sources/MobileScreensTerminal.swift | terminal | 39 (from TERM-002) | settings-appearance |
| Sources/MobileScreensThreadPullRequests.swift | git | 9 (from GIT-061) |  |
| Sources/MobileScreensThreadSearch.swift | chats | 4 (from CHATS-099) |  |
| Sources/MobileScreensTriage.swift | chats | 2 (from CHATS-114) |  |
| Sources/MobileScreensUploads.swift | attachments | 4 (from ATT-022) |  |
| Sources/MobileScreensUsageLimits.swift | usage | 22 (from USE-021) |  |
| Sources/MobileScreensUsageSpeed.swift | usage | 1 (from USE-032) |  |
| Sources/MobileSettingsAccounts.swift | settings-agents | 2 (from SETB-024) |  |
| Sources/MobileSettingsAppearance.swift | settings-appearance | 18 (from SETA-001) | design, settings-general, terminal |
| Sources/MobileSettingsAppearanceParts.swift | settings-appearance | 2 (from SETA-012) |  |
| Sources/MobileSettingsCustomize.swift | settings-agents | 7 (from SETB-001) | widgets |
| Sources/MobileSettingsDatabaseStorage.swift | settings-general | 1 (from SETG-116) |  |
| Sources/MobileSettingsDiagnostics.swift | settings-general | 5 (from SETG-117) |  |
| Sources/MobileSettingsDictation.swift | voice | 15 (from VOICE-005) |  |
| Sources/MobileSettingsEditors.swift | settings-appearance | 13 (from SETA-031) |  |
| Sources/MobileSettingsEnvUpdate.swift | environments | 7 (from ENV-047) |  |
| Sources/MobileSettingsEnvironmentDetail.swift | environments | 8 (from ENV-040) | message-content |
| Sources/MobileSettingsExtensions.swift | settings-agents | 6 (from SETB-026) |  |
| Sources/MobileSettingsGlobalVoice.swift | voice | 9 (from VOICE-053) | composer |
| Sources/MobileSettingsHome.swift | settings-general | 28 (from SETG-001) | add-project, bots, settings-agents, widgets |
| Sources/MobileSettingsKit.swift | settings-general | 16 (from SETG-027) | settings-appearance |
| Sources/MobileSettingsManagedPolicy.swift | settings-general | 3 (from SETG-067) |  |
| Sources/MobileSettingsMemory.swift | settings-agents | 1 (from SETB-033) | thread-relations |
| Sources/MobileSettingsNotifications.swift | notifications | 46 (from NOTIF-001) | approvals, live-activities |
| Sources/MobileSettingsOpenRouter.swift | settings-agents | 2 (from SETB-086) |  |
| Sources/MobileSettingsOverrides.swift | settings-general | 1 (from SETG-044) |  |
| Sources/MobileSettingsPages.swift | settings-general | 59 (from SETG-049) | attachments, automations, composer, help, live-activities, settings-agents, settings-appearance, thread-relations, widgets |
| Sources/MobileSettingsProviders.swift | settings-agents | 15 (from SETB-008) | composer |
| Sources/MobileSettingsReadAloud.swift | voice | 5 (from VOICE-022) | message-content |
| Sources/MobileSettingsSearchTerms.swift | settings-general | 1 (from SETG-024) |  |
| Sources/MobileSettingsSourceControl.swift | settings-agents | 7 (from SETB-073) |  |
| Sources/MobileSettingsSourceControlStates.swift | settings-agents | 4 (from SETB-074) |  |
| Sources/MobileSettingsSpeechModels.swift | voice | 6 (from VOICE-046) |  |
| Sources/MobileSettingsSwipeActions.swift | settings-appearance | 6 (from SETA-043) | chats, settings-general, thread, timeline |
| Sources/MobileSettingsTabPages.swift | settings-general | 1 (from SETG-049) |  |
| Sources/MobileSettingsTargets.swift | settings-general | 4 (from SETG-045) |  |
| Sources/MobileSettingsTaskDeliveries.swift | automations | 4 (from AUTO-098) |  |
| Sources/MobileSettingsTaskEditor.swift | automations | 35 (from AUTO-059) | settings-general |
| Sources/MobileSettingsTestHooks.swift | settings-general | 2 (from SETG-140) |  |
| Sources/MobileSettingsThreadRowsEditor.swift | settings-appearance | 7 (from SETA-035) |  |
| Sources/MobileSettingsVoice.swift | voice | 26 (from VOICE-001) | settings-agents |
| Sources/MobileShell.swift | thread | 90 (from THREAD-001) | approvals, attachments, bot-settings, bots, browser, chats, composer, design, git, home, ipad, message-content, notifications, terminal, thread-relations, timeline, timeline-items |
| Sources/MobileSkeletonReveal.swift | shell | 1 (from SHELL-107) |  |
| Sources/MobileStopStatus.swift | thread | 5 (from THREAD-083) |  |
| Sources/MobileSubagents.swift | thread-relations | 9 (from REL-001) | ipad |
| Sources/MobileSwipeBack.swift | shell | 1 (from SHELL-057) |  |
| Sources/MobileTextStyle.swift | design | 1 (from DSGN-009) |  |
| Sources/MobileThemePicker.swift | settings-appearance | 6 (from SETA-003) |  |
| Sources/MobileThreadA11yDump.swift | ipad | 1 (from PAD-059) |  |
| Sources/MobileThreadAArrange.swift | chats | 14 (from CHATS-097) | thread-relations |
| Sources/MobileThreadAComposerNotices.swift | composer | 4 (from COMP-034) |  |
| Sources/MobileThreadALinkedPRs.swift | git | 5 (from GIT-070) |  |
| Sources/MobileThreadAPending.swift | chats | 4 (from CHATS-111) |  |
| Sources/MobileThreadAPiStatus.swift | composer | 2 (from COMP-038) |  |
| Sources/MobileThreadARepositoryPins.swift | home | 1 (from HOME-069) |  |
| Sources/MobileThreadB1Composer.swift | composer | 6 (from COMP-004) | attachments |
| Sources/MobileThreadB1NewTask.swift | home | 14 (from HOME-034) | attachments, shell |
| Sources/MobileThreadB1Outbox.swift | composer | 6 (from COMP-055) | chats |
| Sources/MobileThreadB2CloneBanner.swift | home | 3 (from HOME-054) |  |
| Sources/MobileThreadB2Git.swift | git | 2 (from GIT-007) |  |
| Sources/MobileThreadB2Quote.swift | message-content | 2 (from MSG-082) |  |
| Sources/MobileThreadB2RepositoryRows.swift | git | 6 (from GIT-051) |  |
| Sources/MobileThreadB2Support.swift | timeline | 5 (from TL-039) | add-project, git, message-content |
| Sources/MobileThreadB2Thinking.swift | timeline | 3 (from TL-052) |  |
| Sources/MobileThreadBHandoff.swift | thread-relations | 1 (from REL-042) |  |
| Sources/MobileThreadBMove.swift | thread-relations | 7 (from REL-044) |  |
| Sources/MobileThreadBRemoteAgents.swift | thread-relations | 1 (from REL-015) |  |
| Sources/MobileThreadBRouteState.swift | thread | 7 (from THREAD-028) | ipad |
| Sources/MobileThreadBSideChat.swift | thread-relations | 2 (from REL-031) |  |
| Sources/MobileThreadBSubagents.swift | thread-relations | 14 (from REL-010) |  |
| Sources/MobileThreadBUsageLimit.swift | composer | 1 (from COMP-040) |  |
| Sources/MobileThreadBWorkflow.swift | thread-relations | 6 (from REL-024) |  |
| Sources/MobileThreadChildInputPill.swift | thread-relations | 2 (from REL-035) |  |
| Sources/MobileThreadComposerControls.swift | composer | 3 (from COMP-021) | thread |
| Sources/MobileThreadConnectionStatus.swift | thread | 5 (from THREAD-023) |  |
| Sources/MobileThreadDraftContext.swift | home | 8 (from HOME-035) |  |
| Sources/MobileThreadFeedControls.swift | timeline | 4 (from TL-019) |  |
| Sources/MobileThreadFork.swift | thread-relations | 2 (from REL-036) |  |
| Sources/MobileThreadGit.swift | git | 49 (from GIT-001) | thread-relations |
| Sources/MobileThreadGoals.swift | thread-relations | 4 (from REL-062) |  |
| Sources/MobileThreadGroups.swift | chats | 5 (from CHATS-103) |  |
| Sources/MobileThreadHandoff.swift | thread-relations | 4 (from REL-044) |  |
| Sources/MobileThreadLinkMachines.swift | thread-relations | 1 (from REL-061) |  |
| Sources/MobileThreadLinkedThread.swift | thread-relations | 8 (from REL-053) |  |
| Sources/MobileThreadMenu.swift | thread | 11 (from THREAD-012) | thread-relations |
| Sources/MobileThreadMergeBack.swift | thread-relations | 4 (from REL-038) |  |
| Sources/MobileThreadOutboxRows.swift | timeline | 5 (from TL-074) |  |
| Sources/MobileThreadPRLinks.swift | git | 4 (from GIT-057) | thread-relations |
| Sources/MobileThreadQueue.swift | thread-relations | 11 (from REL-066) | design |
| Sources/MobileThreadRowLanes.swift | chats | 1 (from CHATS-137) |  |
| Sources/MobileThreadRowToggle.swift | composer | 1 (from COMP-080) |  |
| Sources/MobileThreadSideChatsRow.swift | thread-relations | 2 (from REL-033) |  |
| Sources/MobileThreadStatusLine.swift | thread | 1 (from THREAD-052) |  |
| Sources/MobileThreadWorkspace.swift | thread-relations | 5 (from REL-096) |  |
| Sources/MobileThreadWorktreeSetup.swift | thread | 4 (from THREAD-123) |  |
| Sources/MobileTimelineCollection.swift | timeline | 16 (from TL-001) | thread |
| Sources/MobileTimelineExtras.swift | timeline | 5 (from TL-021) | message-content, thread, thread-relations, timeline-items |
| Sources/MobileTurnActivity.swift | live-activities | 9 (from LIVE-001) |  |
| Sources/MobileTurnActivityLive.swift | live-activities | 7 (from LIVE-007) | approvals |
| Sources/MobileTurnHaptics.swift | thread | 1 (from THREAD-088) | shell |
| Sources/MobileType.swift | design | 4 (from DSGN-009) | usage |
| Sources/MobileUsage.swift | usage | 33 (from USE-001) |  |
| Sources/MobileUsageRing.swift | usage | 13 (from USE-007) |  |
| Sources/MobileWave19ContextImport.swift | attachments | 2 (from ATT-062) |  |
| Sources/MobileWave19QuestionAttachments.swift | approvals | 8 (from APPR-054) | attachments |
| Sources/MobileWhatsNew.swift | help | 4 (from HELP-009) |  |
| Sources/MobileWhatsNewSheet.swift | help | 6 (from HELP-016) |  |
| Sources/MobileWidgetPublisher.swift | widgets | 10 (from WID-016) | shell, voice |
| Sources/MobileWidgetRenders.swift | widgets | 1 (from WID-096) |  |
| Sources/MobileWordmarkHeroRenders.swift | design | 1 (from DSGN-054) |  |
| Sources/MobileWorkingIndicatorPicker.swift | settings-appearance | 3 (from SETA-009) |  |
| Sources/MobileZoomTransitions.swift | shell | 3 (from SHELL-045) |  |
| Sources/Pad/PadChatsTab.swift | ipad | 12 (from PAD-014) |  |
| Sources/Pad/PadEntryBridge.swift | ipad | 7 (from PAD-009) |  |
| Sources/Pad/PadNavigationModel.swift | ipad | 7 (from PAD-003) |  |
| Sources/Pad/PadRoot.swift | ipad | 14 (from PAD-001) | usage, voice |
| Sources/QRScannerView.swift | connect | 4 (from CONN-075) |  |
| Sources/W4MobileScreensParity.swift | message-content | 21 (from MSG-091) | add-project, browser, chats, composer, environments, files, issues, shell |
| UITests/AccessibilityAuditTests.swift | none | no user-visible content: run by the E2E bench on a simulator | |
| UITests/CommandServer.swift | none | no user-visible content: run by the E2E bench on a simulator | |
| UnitTests/DictationBackgroundAppTests.swift | none | no user-visible content: unit test | |
| UnitTests/MobileSurfaceKeysTests.swift | none | no user-visible content: unit test | |
| UnitTests/PadNavigationModelTests.swift | none | no user-visible content: unit test | |
| UnitTests/SmokeTests.swift | none | no user-visible content: unit test | |
| UnitTests/TimelineRowRecyclingTests.swift | none | no user-visible content: unit test | |
| Widgets/FondationBotLiveActivity.swift | live-activities | 4 (from LIVE-028) |  |
| Widgets/FondationCustomWidget.swift | widgets | 6 (from WID-036) |  |
| Widgets/FondationDictationLiveActivity.swift | voice | 3 (from VOICE-079) |  |
| Widgets/FondationTurnLiveActivity.swift | live-activities | 11 (from LIVE-012) |  |
| Widgets/FondationWidgets.swift | widgets | 18 (from WID-001) |  |
