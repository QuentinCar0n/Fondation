# Fondation iOS / iPadOS: UI audit (2026-12-17)

Static read-only audit of `apple/Apps/FondationMobile` (196 files, about 67k lines, app plus widgets and Live Activities), branch `feat/bots` at `b4ffbfa` plus uncommitted work. Every finding was checked against the source lines. Line numbers may drift in files that were being edited during the audit (`MobileShell.swift`, `MobileChatsList.swift`, `MobileBotTodayTab.swift`). No build, no simulator run: layout findings are from code, not screenshots.

Severity: **P0** crash, data loss or blocking. **P1** visible broken behavior. **P2** visible polish or inconsistency. **P3** code health.

## Summary

| Part | Scope | P0 | P1 | P2 | P3 | Total |
|---|---|---|---|---|---|---|
| 1 | Shell, tabs, chat list, thread screen, composer, timeline | 1 | 6 | 21 | 12 | 40 |
| 2 | Settings, account, usage, connectors, widgets, Live Activities | 0 | 11 | 33 | 9 | 53 |
| 3 | Bots, pull requests, misc screens, iPad, attachments | 0 | 6 | 23 | 14 | 43 |
| **All** | | **1** | **23** | **77** | **35** | **136** |

## Fix first (top 10)

1. **P0: bulk delete has no confirmation, no undo, no error report.** `MobileChatsList.swift:1407`. Select all, Delete: every thread is gone in one tap. Single delete already uses a `confirmationDialog`.
2. **Every thread screen sends `runtime_mode: full_access`**, whatever the thread mode is. `MobileShell.swift:43` (`@State private var permission = "full_access"` is never seeded from the thread). A Supervised thread opened on iPhone can be escalated past approvals on the next message. Treat as security-relevant.
3. **`submit()` clears the reply quote and context chips before early-return paths**: they are lost. PR "Start thread" text is lost when no thread exists yet.
4. **Alerts ("Message not sent", side chat, approval feedback) never show while the thread is working.**
5. **Bot approval panel locks itself after a failed answer** (same `respondApproval` returns `Void` issue as on Mac).
6. **PR screens**: Guide tab compares state to `"OPEN"` so "Finish review" never shows; reacting to the PR description posts on someone else's comment; a reply in a review discussion does not appear.
7. **About 21 settings keys have no reader**: Color scheme (app is forced dark), Language, Return-sends, thread rows layout editor, Working section, Project grouping, Streaming haptics, microphone order. "Show usage consumed" writes a different key than Usage reads.
8. **Dead ends and fake controls**: hidden-tab overflow rows and the "Usage" search result open an empty page; remote source-control toggles are `.constant`; "All environments" filter does nothing.
9. **Dynamic Type is effectively off**: about 1,700 `.font(.system(size:))`, almost no `relativeTo:` or `@ScaledMetric`; chat list rows use fixed heights computed from fixed fonts and `UIScreen.main`.
10. **QR scanner shows a black box when camera access is denied**; Usage widget overflows `systemMedium`; WebKit JS dialog completion handlers can stay uncalled; swipe-back likely lost on screens that hide the navigation bar.

## Systemic issues (all parts)

- **Settings written but never read**, keys as scattered string literals declared in 2 to 5 views with defaults that must stay in sync. Add a typed prefs enum and a CI test that fails when a key has no reader.
- **Two color systems plus raw hex** (`MStyle` dark-only statics and `FStyle.x(scheme)`), about 100 `FStyle.hex(0x...)`, `.white` on accent instead of `MStyle.onPrimary`, `.preferredColorScheme(.dark)` in 10 places.
- **Networking in views**: about 140 `URLSession.shared` calls bypass the store client, daemon token retry, timeouts and environment-switch guards; errors swallowed with `try?`.
- **NotificationCenter as navigation bus** plus `asyncAfter` and `Task.sleep` chains (350 ms to 1.5 s) to sequence sheets and pushes.
- **Unstructured `Task {}`** (150 vs 65 `.task`), fire-and-forget actions without UI feedback.
- **Tap targets under 44 pt** for chips, chevrons, tabs and menus. The composer send and mic buttons already use the right pattern (visual 36, hit 44).
- **Duplication**: two chat list implementations (one dead), two row-height engines, 4 label-row copies, bot helpers duplicated iPhone/iPad and Mac/iOS.
- **Test hooks in release**: about 110 `FONDATION_*` UserDefaults reads in production paths.

Detailed findings follow, by part. Each part ends with its own cross-cutting patterns and strengths.

---

## Part 1: shell, chat list, thread, composer

Scope: `apple/Apps/FondationMobile/Sources/` (FondationMobileApp, MobileShell, MobileNativeRoot, MobileNativeTabs, MobileHome, MobileChatsList, MobileChatsOrganized, MobileChatUI, MobileComposer*, MobileTimeline*, MobileThread*, MobileTurnActivity, MobileStopStatus, MobileBanners, MobileNoticeCenter, MobileChrome, MobileZoomTransitions, MobileLaunchRoute, MobileListsExtras, MobileSubagents, MobileDictationLive).

Note: `MobileShell.swift` and `MobileChatsList.swift` were being edited by someone else during the audit (both changed at 08:20). Line numbers were checked again just before writing, but they may move.

---

### Bug

#### [P1] Every thread screen sends with "Full access", whatever runtime mode the thread really has
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:43` (also `:817-834`, `:1386`)
- Evidence: `@State private var permission = "full_access"` is never set from `store.selectedThread?.runtimeMode`. `submit` then sends `let mode = permission == "full_access" ? "full_access" : ...` as `runtimeMode` on every turn (`FondationAPI.sendTurn` posts `runtime_mode`).
- Impact: take a thread that was created or set as Supervised on the Mac and open it on the iPhone. The permissions menu says "Full access", and the next message goes out with `runtime_mode: full_access`, which can escalate the agent past approvals. The label is wrong for every thread.
- Fix: seed `permission` from the thread (`.task(id: threadId) { permission = thread.runtimeMode }`), keep it in sync, and only send `runtimeMode` when the user changed it on purpose.
- Confidence: medium. The client side is certain. Whether the daemon applies a per-turn `runtime_mode` to an existing thread was not checked.

#### [P1] `submit()` clears the reply quote and context chips before paths that return early, so they are lost
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:1298-1318`
- Evidence: `replyQuote = nil; replyComment = ""` and `contextRefs = []` run first. Then come the early returns: `"Queued message not updated"` (1310), `sideChatAlert = .init(title: "Ask a side question" ...)` then `return` (1317), and `guard !text.isEmpty || ...` (1306).
- Impact: the user cites a passage or attaches context, then types `/side` (no question) or edits a queued message. The alert shows, but the quote chip and every context chip have already vanished from the draft. The text stays, so the loss is easy to miss.
- Fix: build the serialized text in a local variable and clear `replyQuote` / `contextRefs` only after the last early return (just before the actual send).
- Confidence: high

#### [P1] The "Message not sent", side-chat and approval-feedback alerts never show while the thread is working
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:1050-1064` and `:2692-2707`
- Evidence: the three `.alert`s are attached to `sendButton(size:)`. That view is passed as `AnyView` to `MobileComposerSendControl`, which renders it only in the final `else`. While `runState.isWorking`, it renders `MobileComposerActionButton` instead.
- Impact: while the agent works, type `/side` with no question and press Queue. `sideChatAlert` is set but its alert is not in the view tree, so nothing happens. The alert pops later, out of context, once the turn ends. The same goes for `sendRefusal` set by the outbox flush (`:2070-2073`) during a turn.
- Fix: attach these alerts to a view that is always present, such as `composerBox` or the floating stack, not to the send button.
- Confidence: high

#### [P1] PR "Start thread" text is lost when no thread exists yet
- File: `apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift:181-182`. Receiver: `MobileShell.swift:1976`
- Evidence: `if let tid { ... } else { tab = .chats; path = [.draft(pid)] }` then `DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { NotificationCenter.default.post(name: .fondationAddToChat, ...) }`. On iOS, the only `.fondationAddToChat` receiver is attached inside `threadView(...)`. `newThreadView` (the draft screen) has none.
- Impact: when a PR agent starts a new thread, the draft opens empty and the prompt text is silently dropped. Even with a thread, the 0.8 s guess races the push (slow device, cold thread).
- Fix: pass the text through the route (`.draft(pid, text:)`) or a pending-draft store that the composer reads on appear. Do not post a timed notification.
- Confidence: high

#### [P2] Every thread screen in the navigation stack reacts to global composer notifications
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:290` (`.mobilePaletteCommand`), `:1958` (`.w4PromptLinkApply`), `:1976` (`.fondationAddToChat`), `:1986` (`.fondationCiteText`)
- Evidence: the `onReceive` handlers sit on each `MobileShellView`. NavigationStack keeps the covered screens alive (thread opened from a subagent, fork, Open thread link).
- Impact: with two thread screens stacked, "Cite", "Add to chat" or a prompt link changes the composer of the hidden screen as well. The user then finds a stray quote or text after going back. Palette "files" opens the right panel or fullScreenCover from a hidden screen.
- Fix: carry the target thread id in the notification and ignore it unless `embeddedThreadId` matches, or gate on an "is top of stack" flag.
- Confidence: medium

#### [P2] The header "working" dot freezes dim after it has appeared once
- File: `apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift:1283-1289`
- Evidence: `.opacity(breathe ? 0.35 : 1).animation(.easeInOut(duration: 0.9).repeatForever(...), value: breathe).onAppear { breathe = true }`. `breathe` is never reset, so when the dot is removed (turn ends) and inserted again (next turn), `onAppear` sets an unchanged value and no animation starts.
- Impact: from the second turn on, the dot sits static at 35 % opacity, so it reads as "not working". It also ignores Reduce Motion.
- Fix: put the pulse in its own small view with `@State` local to it (fresh on every insertion), or use `.symbolEffect(.pulse)`. Skip the pulse when `accessibilityReduceMotion` is on.
- Confidence: high

#### [P2] The prompt suggestion is fetched again for every new timeline item
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:2106-2108`
- Evidence: `.task(id: "\(threadId)|\(store.currentPage?.items.count ?? 0)|\(...isWorking...)") { await MobileThreadB1ComposerState.shared.loadSuggestion(...) }`
- Impact: while a turn streams, each new tool call or message triggers a `GET /prompt-suggestion` round trip, which is useless while working. It wastes tunnel bandwidth and battery.
- Fix: key the task on `threadId` and the transition to idle only (`isWorking == false`). Skip the request while working.
- Confidence: high

#### [P2] "Not responding to Stop" can stick forever when the alive poll fails
- File: `apple/Apps/FondationMobile/Sources/MobileStopStatus.swift:13`, `:17-27`, `:44`
- Evidence: `request()` inserts `aliveAfterStop` right away. `watch()` clears it only when a raw `URLSession.shared` GET decodes `alive == false`. On any failure (offline, tunnel, non-JSON) the loop keeps polling every second and the flags stay. The pill shows while `stop.aliveAfterStop.contains(thread.id)`.
- Impact: tap Stop while the connection is flaky. The run stops, but the pill shows "Not responding to Stop" with Force stop indefinitely and polls every 1 s.
- Fix: do not pre-insert into `aliveAfterStop`. Stop the watch when `runState` is no longer working and after N failures. Go through the store's API client.
- Confidence: medium

#### [P2] The thread skeleton has no error or timeout state
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:1949-1956`, `MobileThreadConnectionStatus.swift:325-339`
- Evidence: the overlay shows while `store.currentPage?.thread.id != threadId`. Nothing ends it except the page arriving, and only "not found" is routed elsewhere.
- Impact: if `loadThread` fails while the host is reachable (server error, decode error), the user sees an animated skeleton forever with no message and no retry.
- Fix: track the load state per thread and swap the skeleton for an error card with Retry after a failure or a timeout.
- Confidence: medium

#### [P2] Expanded "Worked for" folds collapse again after scrolling far away
- File: `apple/Apps/FondationMobile/Sources/MobileChrome.swift:211`, `MobileTimelineCollection.swift:311-313`
- Evidence: `@State private var expanded = false` lives in the row view. The collection keeps at most `maxHosts = 160` hosts and recycles them through a `pool`, so a released host loses its SwiftUI state.
- Impact: in a long thread, the user expands a tool-call fold, scrolls far away and comes back. The fold is collapsed and the content height jumps.
- Fix: keep the expanded state outside the row (a `Set<String>` of block ids in an observable owned by the screen) and pass it in.
- Confidence: medium. Depends on whether that row's host is actually released.

#### [P2] "Edit from here" overwrites the draft before the server answers and ignores failure
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:2219`
- Evidence: `onEditFromHere: { req in promptText = req.text; Task { _ = await store.editFromHere(req) } }`
- Impact: any text the user was typing is replaced without a prompt. If the rewind fails, the UI gives no feedback and the draft is gone.
- Fix: ask before replacing a non-empty draft (as the prompt-link flow already does at `:1958`), and handle the result.
- Confidence: high

#### [P2] Sends wait up to 60 s for compaction with no UI
- File: `apple/Apps/FondationMobile/Sources/MobileThreadB1Composer.swift:51-59`, used at `MobileShell.swift:1418`
- Evidence: `compactFirstIfNeeded` calls `compactThread` and then polls up to `240 * 250 ms`. Meanwhile `submit` has already cleared `promptText` and focus.
- Impact: after an hour idle on a big thread, pressing Send clears the composer and nothing appears for up to a minute. It looks like the message was lost.
- Fix: show an optimistic "Compacting before send..." row or keep the composer in a "Sending" state until `sendTurn` starts.
- Confidence: medium

#### [P2] Timed delays and test hooks drive production UI
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:278`, `:357-381`. `MobileNativeRoot.swift:182`, `:431`
- Evidence: `asyncAfter(.now() + 0.45) { composerFocused = true }` ("after the push animation"). `asyncAfter(.now() + 1.5) { screenSheet = r }`. A `.task` that reads `FONDATION_CONTEXT_FIXTURE` / `FONDATION_PASTE_PENDING` / `FONDATION_TEST_ATTACHMENT` on every thread screen.
- Impact: keyboard focus fails or lands late on slow devices or with Reduce Motion (shorter transition). Test hooks ship in Release and run `UserDefaults` reads on every screen.
- Fix: focus from `.onAppear` / `.task` after `NavigationStack` completes (or `defaultFocus`). Wrap test hooks in `#if DEBUG`.
- Confidence: high

#### [P2] Network call from inside a view task, bypassing the store
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:658-659`
- Evidence: `URLSession.shared.data(from: store.baseURL.appendingPathComponent("api/peers"))`, decoded inline, then `store.peers = list` mutates the store from the view.
- Impact: no auth or relay handling, no error surface, and the request runs again each time the draft project changes. The slice has 137 such direct `URLSession.shared` calls (see Cross-cutting).
- Fix: move it to `FondationStoreViewModel.refreshPeers()`.
- Confidence: high

#### [P3] Overlapping quote jumps reset each other
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:1808`
- Evidence: `Task { try? await Task.sleep(for: .seconds(2)); quoteJumpId = nil }` is neither stored nor cancelled.
- Impact: two "Go to message" taps within 2 s: the first task clears the second target early, and focus snaps back to the read-aloud item.
- Fix: keep the task handle and cancel it before starting a new one.
- Confidence: high

#### [P3] The dock-hiding counter relies on balanced onAppear/onDisappear
- File: `apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift:1218-1225`
- Evidence: `.onAppear { pushed += 1 } .onDisappear { pushed = max(0, pushed - 1) }`. Tab switches and covered NavigationStack screens fire these calls asymmetrically.
- Impact: the counter can drift. The iPad dock then stays hidden (`dockVisible` requires `pushed == 0`) or shows over a settings page.
- Fix: derive "dock hidden" from the navigation path or a preference key, not from a global counter.
- Confidence: medium

---

### UI malfunction

#### [P0] Bulk delete deletes every selected thread with no confirmation, no undo and no error report
- File: `apple/Apps/FondationMobile/Sources/MobileChatsList.swift:1407-1410` (menu item at `:1754`)
- Evidence: `case .delete: let ids = plan.delete; selecting = false; selection = []; Task { for id in ids { await store.deleteThread(id) } }`. A single delete goes through `confirmationDialog(deleteTitle, ...)` at `:842`, but the bulk path does not.
- Impact: Select all, then Delete in the selection menu: all threads are permanently deleted in one tap. Failures are swallowed, so a partial delete looks complete.
- Fix: same `confirmationDialog` as the single path, with a count ("Delete 12 threads?"). Collect failures and report them through `reportFailures`.
- Confidence: high

#### [P1] The "All environments" filter does nothing
- File: `apple/Apps/FondationMobile/Sources/MobileChatsList.swift:901-902`
- Evidence: `Button { } label: { Label("All environments", systemImage: "checkmark") }` and `if let env = store.shell?.environment { Button(env.name) { } }`
- Impact: the visible filter chip (advanced mode) offers choices that have no effect and never change the label. It reads as broken.
- Fix: wire it to a real environment scope, or remove the chip until multi-environment filtering exists.
- Confidence: high

#### [P2] "No project scripts" is a permanently disabled placeholder in the Terminal menu
- File: `apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift:897-900`
- Evidence: `Button {} label: { Label { Text("No project scripts"); ... } }.disabled(true)`, shown for every project.
- Impact: projects that do have scripts still show "No project scripts" in the iPhone "more" menu and the iPad Terminal menu.
- Fix: list the project's scripts, or hide the row when the list is unknown.
- Confidence: high

#### [P2] The edge-swipe strip covers the leading 16 pt of the home screen, toolbar included
- File: `apple/Apps/FondationMobile/Sources/MobileHome.swift:125-144`
- Evidence: `Color.clear.frame(width: 16).frame(maxHeight: .infinity).contentShape(Rectangle()).gesture(dragGesture).ignoresSafeArea()` sits above `main()` in a ZStack.
- Impact: taps in the left 16 pt are swallowed, including the left part of the menu button (top bar) and the leading edge of the project chip or composer "+" (composer inset is 12 pt). The fallback with `onTapGesture` passthrough is missing.
- Fix: use `.simultaneousGesture` on the content, or `UIScreenEdgePanGestureRecognizer`, rather than a hit-testable overlay. At least exclude the nav bar height.
- Confidence: medium

#### [P2] Frosted bottom edge: Liquid Glass composer over material, and the frost grows with the pill stack
- File: `apple/Apps/FondationMobile/Sources/MobileChatUI.swift:37-39`, `:65-82`. `MobileShell.swift:1157`
- Evidence: the bottom VStack (pills, banners, composer) gets `.background { MobileEdgeFrost(edge: .bottom) }` (`.ultraThinMaterial` plus a 45 % canvas veil, opaque for the bottom 35 %). The composer itself uses `.glassEffect(.regular, ...)` on top of it.
- Impact: on iOS 26 the glass composer samples an already blurred and tinted layer, so it reads as flat grey rather than Liquid Glass (HIG: avoid glass over materials). When several pills show (usage limit card, outbox, connection card, error banner), the frost band scales with the stack and blurs a large part of the conversation.
- Fix: on iOS 26 use `scrollEdgeEffectStyle(.soft, for: .bottom)` on the collection (as already done for `.top`, `MobileTimelineCollection.swift:1037`) and drop the custom material. Cap the frost height to the composer only.
- Confidence: medium

#### [P2] The git / permissions row is shrunk with `scaleEffect` and dimmed while still interactive
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:719-733`
- Evidence: `.frame(width: width).opacity(0.8).scaleEffect(0.94)` on a horizontal ScrollView that contains `MobileDraftContextRow` and the permissions `Menu`.
- Impact: text renders 6 % smaller than its declared font and is slightly blurry. Tap targets shrink below their 28 pt frames, and 80 % opacity makes enabled controls look disabled. `scaleEffect` also misaligns the row with the composer edges.
- Fix: use a smaller font and secondary foreground style instead of scaling, and keep full opacity for enabled controls.
- Confidence: high

#### [P3] The tap guard against accidental thread switches is inert in the default timeline
- File: `apple/Apps/FondationMobile/Sources/MobileSubagents.swift:55-63`. Fed only at `MobileShell.swift:1920`
- Evidence: `MobileScrollTapGuard.shared.phase` is called only from the SwiftUI fallback (`MobileTimelineMode.uikit == false`). The UIKit collection, which is the default, never feeds it.
- Impact: `blocksTap` is always false in production. If the UIKit path has the same tap-on-stop issue, the guard does not protect it. Otherwise the code is misleading.
- Fix: feed it from `scrollViewWillBeginDragging` / `scrollViewDidEndDecelerating` in the collection coordinator, or delete it.
- Confidence: medium

---

### Layout

#### [P1] Chat list rows have fixed heights computed from fixed fonts and `UIScreen.main`, which breaks Dynamic Type
- File: `apple/Apps/FondationMobile/Sources/MobileChatsList.swift:155-192`, `:1515`. `MobileChatsOrganized.swift:72-90`, `:152`
- Evidence: `UIFont.systemFont(ofSize: 17)`, `var available = UIScreen.main.bounds.width - 40 - 28`, `data.rowHeight = 18 + title + (compact ? 0 : 4 + 17)`, then `.frame(height: selecting ? nil : data.rowHeight, alignment: .top)`.
- Impact: with larger text sizes (if the fonts become scalable), or with a long status label ("Working 1h 5m" is wider than the reserved "Working 59m"), content clips inside a fixed-height cell. `UIScreen.main` is deprecated and ignores the scene width (Slide Over, Stage Manager on iPhone-idiom apps, landscape before re-render).
- Fix: let List self-size (`.fixedSize(horizontal: false, vertical: true)` on the title with `lineLimit(2)`), or measure with the scene's width and `UIFontMetrics`. Drop the `UIScreen.main` reads.
- Confidence: high

#### [P2] Dynamic Type is unsupported across the slice
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:2567` (composer `.font(.system(size: isPad ? 14 : 17))`), `MobileNativeRoot.swift:1266` (thread title 16 pt), `:1294` (subtitle 12 pt), `MobileChatsList.swift:1488` (row title 17 pt)
- Evidence: 488 `.system(size:)` calls in the slice, 0 `@ScaledMetric`, 0 `relativeTo:`, 0 `dynamicTypeSize` reads.
- Impact: users with larger text settings get no change anywhere in the chat, list or composer. This is an accessibility failure and an App Review risk for a chat app.
- Fix: map the scale onto text styles (`.body`, `.subheadline`, `.caption`) or `Font.custom(..., relativeTo:)` for the fixed sizes. Use `@ScaledMetric` for icon frames. Start with the composer, message text, list titles and the header.
- Confidence: high

#### [P2] Dark mode is forced app-wide and the palette is hard-wired to `.dark`
- File: `apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift:20-41`, `:83`. `MobileShell.swift:205`. `MobileComposerViews.swift:1298`
- Evidence: `.preferredColorScheme(.dark)`, `MStyle` reads `FondationThemeStore.shared.palette(.dark)`, and `MobileTabDockView` sets `overrideUserInterfaceStyle = .dark`. Many views still branch on `@Environment(\.colorScheme)` (`FStyle.fg(scheme)`).
- Impact: light mode is impossible and the system setting is ignored. Two color systems coexist (MStyle dark constants and FStyle(scheme)), so removing the override would produce mixed light and dark surfaces. 44 raw `FStyle.hex(0x...)` literals in the slice also bypass the theme.
- Fix: decide explicitly. Either document dark-only and remove the `scheme` branches, or make `MStyle` scheme-aware and drop the forced scheme. Replace the hex literals with palette tokens.
- Confidence: high

#### [P2] Many tap targets are under 44 pt
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:2386` (`MobileIconButton` default `size: 32`), `:2536` (quote "Cancel reply", a 12 pt glyph with no frame in a 28 pt bar), `:2193` ("Un-settle", a plain 12.5 pt text button), `:2596` (iPad attach 32x32). `MobileBanners.swift:41`, `:46`, `:76` (copy / dismiss 28x28). `MobileComposerViews.swift:827`, `:857` (voice error dismiss 28 / 24)
- Evidence: see the frames quoted.
- Impact: hard to hit, especially the quote cancel and the error dismiss, which sit next to other controls.
- Fix: keep the small visual size but add `.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())`, as is already done for the send and mic buttons.
- Confidence: high

#### [P2] Settled, snoozed and working rows are drawn at 55 % opacity over already-tertiary text
- File: `apple/Apps/FondationMobile/Sources/MobileChatsList.swift:1511`
- Evidence: `.opacity(data.shelf == .active ? 1 : 0.55)` on the whole row. Secondary lines already use `MStyle.tertiary` (#818181 on #0A0A0A).
- Impact: the secondary text drops to about #4A4A4A on near-black, well below 4.5:1. Hard to read even without low-vision settings.
- Fix: dim the title only (for example `MStyle.muted`) and keep metadata at its token color, or honor `accessibilityDifferentiateWithoutColor` / Increase Contrast.
- Confidence: high

#### [P2] Hard-coded "Opus 5.5" fallback label, and the effort always says "Medium"
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:838-857`
- Evidence: `return "Opus 5.5"` when no provider is known, and `return (words.isEmpty ? raw : ..., "Medium")`.
- Impact: before providers load (offline-first launch), the model chip and the "unavailable model" option show a model the user never picked. `modelLabel.effort` is always "Medium".
- Fix: show "Choose model" (already the label in `modelControlLabel`) and derive the effort from `effort`.
- Confidence: high

#### [P3] Magic numbers for layout
- File: `apple/Apps/FondationMobile/Sources/MobileChatsList.swift:443`, `:455` (`.padding(.top, 230)`), `:755` (`.padding(.bottom, 96)`). `MobileShell.swift:793` (`Spacer().frame(height: 120)`), `:198` (`.padding(.top, 52)`). `MobileNativeRoot.swift:244` (`.frame(height: 128)`), `:1205` (`contentMargins(.bottom, 72)`)
- Evidence: as quoted.
- Impact: empty and loading states sit off-center in landscape and on small phones (230 pt from the top of a 375 pt landscape list puts the text at the bottom). The selection bar collides with the system tab bar when its height changes.
- Fix: center with `ContentUnavailableView` or `frame(maxHeight: .infinity)`, and use safe-area insets or `safeAreaInset` instead of constants.
- Confidence: high

#### [P3] Hard-coded colors outside the token set
- File: `apple/Apps/FondationMobile/Sources/MobileChatsList.swift:417`. `MobileNativeRoot.swift:549-550`. `MobileThreadComposerControls.swift:166`, `:170`. `MobileThreadConnectionStatus.swift:168-172`. `MobileBanners.swift:30`
- Evidence: `FStyle.hex(0x1F1F1F)`, `FStyle.hex(0x2A2A2A)`, `FStyle.hex(0x3A3A3A)`, `FStyle.hex(0x301214)`, `.foregroundStyle(.black)` on `Capsule().fill(Color.white)`, `FStyle.hex(0xF87171)`.
- Impact: these surfaces ignore the Claude and Codex themes (`FondationThemeStore`), so chips and buttons keep the default grey on a themed background.
- Fix: route them through `MStyle.groupedCard` / `MStyle.danger` / `MStyle.onPrimary`, or new tokens.
- Confidence: high

#### [P3] Dead branch in the right-panel width
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:163-165`
- Evidence: inside `if showRightPanel && !dockedInspector && isPad`: `isPad ? min(560, w * 0.55) : w - 47` and `Color.black.opacity(isPad ? 0.0001 : 0.45)`.
- Impact: the phone branches can never run, so readers misjudge the phone behavior (it is the fullScreenCover at `:219`).
- Fix: remove the dead ternaries.
- Confidence: high

---

### Bad practice

#### [P2] Each keystroke re-renders the whole 2,700-line thread screen and rebuilds the timeline model
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:33` (`@State promptText`), `:1641-1730` (`timelineRows`), `MobileTimelineCollection.swift:373-375`
- Evidence: `promptText` is state of `MobileShellView`, the same view whose body builds `collectionTimeline` → `timelineRows(...)`. That call runs `TimelineBlock.cached`, `sendPlan`, `mobileTimelineMachines` and `activeThreads.first` lookups. In `apply`, every fixed row (`token == nil`) gets `host.view.configuration = configuration(...)` on every update.
- Impact: typing in a long thread re-hosts the header, footers, handoff, lifecycle and similar rows and recomputes the model per character. This risks input lag on older iPhones. `compactionTokens` (`MobileThreadB1Composer.swift:33-46`) also scans the whole history on each composer body update.
- Fix: move the composer into its own view that owns `promptText` (with a binding only where needed), so timeline rows do not depend on draft state. Give fixed rows tokens too.
- Confidence: medium (structural evidence, not profiled)

#### [P3] `MobileShellView` is a god view
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:12-2301`
- Evidence: about 70 `@State` and `@AppStorage` properties, about 20 `.sheet` / `.alert` / `.fullScreenCover` modifiers, 3 `onChange(of: promptText)` paths, legacy web-shell code (`header`, `MobileSidebar`, `MobileModelPicker` overlay) mixed with the native embedded path, and 29 `AnyView` uses in the slice. The code even says type depth caused SIGSEGV (`:1132-1135`, `MobileNativeRoot.swift:146`).
- Impact: state resets and stale-closure risks are hard to reason about, compile times are long, and the stack overflow workarounds via AnyView defeat diffing.
- Fix: split by responsibility into ThreadComposer (draft, attachments, quote, context), ThreadTimeline, ThreadChrome and LegacyWebShell, each with its own state.
- Confidence: high

#### [P3] Large amounts of dead code ship in the target
- File: `apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift:446-659` (`MobileChatsScreen`, never instantiated, with its own no-op filter buttons at `:515`, `:556`), `:57` (unused `keyboard` state). `MobileHome.swift:185-266` (`MobileHomeTabBar`, unused). `MobileNativeTabs.swift:287-360` (`chips` with `Button("Default") { }`, `matches`, `content`, unused), `:390` (`MobileUsageTab`, unused). `MobileThreadComposerControls.swift:12-121` (`MobileDictationButton`, unused). `FondationMobileApp.swift:127-565` (legacy French-language root behind `FONDATION_LEGACY_UI`). `MobileChatUI.swift:70-77` (`.top` branch of `MobileEdgeFrost`, unused). Plus untracked `MobileShell.swift.orig`, `MobileNativeRoot.swift.orig`, `MobileChatsList.swift.orig` in `Sources/`.
- Evidence: grep finds no instantiation of these types or properties.
- Impact: about 1,000 lines of misleading code. The `.orig` files sit inside the synced sources folder and could be picked up by the build or committed by mistake.
- Fix: delete them. Remove the `.orig` files.
- Confidence: high

#### [P3] Repeated linear lookups of the same thread in one body
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:2050-2093`
- Evidence: `store.shell?.activeThreads.first(where: { $0.id == threadId })` is evaluated 7 times in the floating bottom stack, plus once more in `timelineRows` (`:1719`).
- Impact: minor CPU per render. It adds up together with the per-keystroke re-render above.
- Fix: `let active = store.shell?.activeThreads.first { ... }` once at the top of `threadView`.
- Confidence: high

#### [P3] Debug environment and `UserDefaults` hooks read in production view code
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:72`, `:2271-2300` (`applyDebugEnvironment` on every appear), `MobileNativeRoot.swift:425-441`, `MobileTimelineCollection.swift:24-30`
- Evidence: 80 `UserDefaults.standard` reads in the slice, mostly `FONDATION_*` test keys, not behind `#if DEBUG`.
- Impact: a stray defaults key (set once by a capture run, or synced) changes behavior in production, for example `FONDATION_TIMELINE=swiftui` swaps the timeline engine or `FONDATION_FRESH_SESSION` starts fresh sessions.
- Fix: put the test hooks behind `#if DEBUG` or a single `DebugFlags` type read once at launch.
- Confidence: high

#### [P3] The share sheet presents from the first connected scene
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:2428-2433`
- Evidence: `UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first`
- Impact: on iPad with several windows, "Download / Save or share" can open in the wrong window.
- Fix: present via a SwiftUI `ShareLink` or `.sheet`, or pick the `foregroundActive` scene.
- Confidence: high

---

### Accessibility

#### [P2] Reduce Motion is mostly ignored
- File: `apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift:1288` (repeatForever pulse), `MobileShell.swift:710`, `:718`, `:742`, `:1156` (spring and snappy composer animations), `MobileChrome.swift:271-282` (move transitions on each new command), `MobileThreadConnectionStatus.swift:65`
- Evidence: 47 `withAnimation` calls and many `.animation` modifiers in the slice against 4 `accessibilityReduceMotion` reads (home page, zoom, skeleton).
- Impact: with Reduce Motion on, the header dot still pulses forever, the running command still slides in from the bottom on each update and the pills still spring.
- Fix: add a shared `MobileMotion.animation(_:)` that returns nil or a crossfade when Reduce Motion is on, and use it everywhere.
- Confidence: high

#### [P3] Invisible tap-catching scrims have no accessibility label or action
- File: `apple/Apps/FondationMobile/Sources/MobileShell.swift:165`, `:195`
- Evidence: `Color.black.opacity(isPad ? 0.0001 : 0.45).ignoresSafeArea().onTapGesture { ... }` has no label (`:147` and `:185` do). The details popover has no `accessibilityAction(.escape)`.
- Impact: VoiceOver users cannot dismiss the iPad right panel or the details popover with the two-finger scrub gesture.
- Fix: add `.accessibilityAction(.escape)` on the panel and popover, and label or hide the scrims.
- Confidence: high

---

### Cross-cutting patterns

- **Fixed font sizes everywhere**: 488 `.system(size:)` and 0 `@ScaledMetric` / `relativeTo:` in the slice. Dynamic Type is effectively off app-wide (see Layout P2).
- **Two color systems plus raw hex**: `MStyle` (dark-only statics) and `FStyle.x(scheme)` are mixed in the same screens, with 44 `FStyle.hex(0x...)` literals and 45 `Color.white` / `.black` uses. `.preferredColorScheme(.dark)` appears 10 times in the slice.
- **Networking in the view layer**: 137 `URLSession.shared` calls across `FondationMobile/Sources` (for example `MobileShell.swift:658`, `MobileStopStatus.swift:22`, `MobileListsExtras.swift:50`). They bypass the store's client, give no shared error surface, and failures are swallowed with `try?`.
- **NotificationCenter as the navigation and composer bus**: 21 `NotificationCenter.default.publisher` receivers in the slice. Global posts (`fondation.command`, `.fondationAddToChat`, `.mobileReplaceThread`, `.mobileScreensPush`) mean every live screen reacts, and ordering depends on timers (`asyncAfter` 0.45 / 0.8 / 1.5 s, 5 occurrences).
- **AnyView as a type-depth workaround**: 29 uses (`MobileShell.swift:1177`, `:1203`, `:1592`, `:1643`, `:1815`, `MobileNativeRoot.swift:147`, `MobileChatsList.swift:1090`, `:1093`, `MobileTimelineCollection.swift:50-67`). This is a symptom of giant view bodies rather than a fix.
- **Unstructured `Task {}`**: 150 `Task {` against 65 `.task`. Many are fire-and-forget calls (`store.settleThread`, `deleteThread`, `updateThread`) whose result is ignored, so failures give no UI feedback (thread list swipes, context menus, breadcrumb menu).
- **Tap targets under 44 pt**: 26 icon frames between 20 and 32 pt and 14 `frame(height: 2x)` controls. The composer send and mic buttons use the right pattern (visual 36, hit 44); spread it.
- **Debug hooks in Release**: about 80 `UserDefaults.standard` reads of `FONDATION_*` keys inside views and tasks.
- **Copy and paste of components**: there are two chat list implementations (`MobileChatsScreen` dead, `MobileChatsListScreen` live), two row-height engines (`MobileRowMetrics`, `MobileChatsOrganized.sized`), two "All environments" no-op menus, and two `loadingState` / `unavailableState` blocks with `padding(.top, 230)`.

### Strengths

- The timeline is a hand-built virtualized `UIScrollView` with stable ids, measured heights, held anchors for restores and "open at last message", and correct keep-at-end behavior when the composer grows (`MobileTimelineCollection.swift:253-303`). It is solid engineering for 3,000-turn threads.
- Offline-first thread opening (cached page, delayed skeleton, connection pill with escalation to a trouble card, outbox with idempotency keys and run ids) is well thought out (`MobileShell.swift:1408-1426`, `MobileThreadConnectionStatus.swift`).
- Accessibility labels are broadly present: 237 `accessibilityLabel` calls in the slice, row-level hints and custom actions in the chat list, and accessibility containers in hosted timeline rows to fix the UIKit frame issue (`MobileTimelineCollection.swift:1113`).
- The main send and mic controls use a 36 pt visual inside a 44 pt hit area, there is a hidden ⌘↩ keyboard shortcut, and `sensoryFeedback` is used where it helps.
- Equatable row wrappers (`MobileTimelineRow`, `MobileWorkFoldRow`, `MobileListRow`) and the bucketing outside row bodies show a clear performance intent.

---

## Part 2: settings, usage, widgets

Scope: `apple/Apps/FondationMobile/Sources` (MobileSettings*, W4MobileSettingsParity, MobileAccountScreens, MobileUsage*, MobileScreensUsage*, MobileConnectors, MobileEnvironments, MobileScreensEnvironmentPicker, MobileScreensConnection*, MobileThemePicker, MobileWorkingIndicatorPicker, MobileCustomWidgets, MobileWidgetPublisher, MobileWidgetRenders, MobileWhatsNew, MobilePush, MobileHealthScreen, MobileHost*, MobileModelPickerPrefs, QRScannerView) plus `apple/Apps/FondationMobile/{Shared,Widgets}`. Static read only; "no reader" claims were checked with greps over `Apps/FondationMobile` and `Packages` (exact key strings, constructed keys such as `MobileNotificationPrefs.key(_:)`, `AccentStore`, `ImportedClientPrefs`). The `*.orig` backup files are ignored.

Note: the most impactful theme of this slice is that a large number of settings are persisted but never read by the app (see Bug and UI malfunction sections and Cross-cutting patterns).

### Bug

#### [P1] Appearance page: most controls write keys nothing reads, and the app is forced dark
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:135` (keys 135-149, controls 162-227); root at `apple/Apps/FondationMobile/Sources/MobileNativeRoot.swift:83`
- Evidence: `@AppStorage("fondation.mobile.colorScheme") private var scheme = "system"` while the root applies `.preferredColorScheme(.dark)`. Keys `fondation.mobile.baseFontSize`, `.font`, `.monoFont`, `.renderMath`, `.terminalCustomSize`, `.terminalFontSize`, `.codeCustomSize`, `.codeFontSize`, `.wordBreak`, `.toolCalls` have zero readers outside this view (grep over Sources and Packages).
- Impact: Color scheme (System/Light/Dark), Text size slider, Font, Monospace font, Render math, Terminal and Code font sizes, Word break and "Tool calls in chat" (Show all / Hide successful / Hide all / Zen) all appear to save and preview, but nothing changes in the app. Users who pick Light or Zen see no effect.
- Fix: either wire each key into the consumers (root `preferredColorScheme`, timeline font environment, tool-call filtering in the thread view, terminal/code renderers) or hide the rows until implemented. Add a unit test that every `@AppStorage` key declared in a settings page has a non-settings reader.
- Confidence: high

#### [P1] "Show usage consumed" writes a different key than the Usage screen reads
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:149` and `apple/Apps/FondationMobile/Sources/MobileScreensUsageLimits.swift:211`
- Evidence: settings `@AppStorage("fondation.mobile.usageShowUsed")`; usage limits `@AppStorage("fondation.mobile.usage.limitsShowUsed")`.
- Impact: the Appearance toggle never flips the usage bars; only the in-screen "Show percent used" button works. Two sources of truth for one preference.
- Fix: use one shared constant (for example `MobileUsagePrefs.showUsedKey`) in both places and migrate the old value.
- Confidence: high

#### [P1] Language picker has no effect
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:71`
- Evidence: `@AppStorage("fondation.mobile.language") private var language = "system"`; no other reference to the key in the app or packages.
- Impact: choosing Francais/Deutsch/... changes the row value only; UI language is unchanged.
- Fix: remove the row and link to the system per-app language page (`UIApplication.openSettingsURLString`), which is the iOS way, or apply `\.locale` at the root and ship localizations.
- Confidence: high

#### [P1] "Send with" / "Return key" setting is never read by the composer
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:75` (General, lines 103-107) and `:508` (Keyboard, 511-515)
- Evidence: `fondation.mobile.enterSends` is declared in 3 views (MobileSettingsPages x2, MobileNativeTabs) and only bound to toggles; the composer only has `.keyboardShortcut(.return, modifiers: .command)` (`MobileShell.swift:1069`).
- Impact: with a hardware keyboard, choosing "Return sends" does nothing; Return keeps inserting a newline.
- Fix: read the key in the composer (`onKeyPress(.return)` with modifiers check) or remove the setting from both pages.
- Confidence: high

#### [P1] Thread rows layout editor does not drive the real thread list
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsEditors.swift:65` (keys 65-72, editor 92-170)
- Evidence: `fondation.mobile.threadRowLayout`, `rowSameHeight`, `providerStyle`, `showProject`, `showPullRequest` have no reader outside this file (`MSRowLayoutModel` is referenced nowhere else; MobileChatsList only mentions threadRowLayout in a comment). Only `titleForm` and the swipe actions are read.
- Impact: the drag-and-drop lane editor, "Same height", provider "Icon and name" and hiding Project name / Pull request only change the preview. Users spend effort configuring rows that never change.
- Fix: make `MobileChatsList` render rows from `MSRowLayoutModel` (decode once into an observable prefs object), or cut the editor down to what is implemented.
- Confidence: high

#### [P1] General/Chat toggles with no consumer: Working section, Project grouping, Streaming haptics
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:72-73` and `:422`
- Evidence: `fondation.mobile.projectGrouping`, `fondation.mobile.workingSection`, `fondation.mobile.streamingHaptics` are referenced only by their declaring `@AppStorage`.
- Impact: three visible switches/choices (advanced mode) silently do nothing.
- Fix: implement or remove; same lint as above.
- Confidence: high

#### [P1] Microphone order, "Forget" and "Transcribe on" are not used by dictation
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsVoice.swift:122-124`, `:150-160`, `:180-186`
- Evidence: `fondation.mobile.micOrder`, `fondation.mobile.forgottenMics` and `fondation.mobile.transcribeOn` are only read inside settings views (MobileSettingsVoice, MobileSettingsDictation, MobileSettingsPages); no dictation/audio code reads them. Footer says "Voice input uses the first connected one."
- Impact: reordering microphones with Move up/Move down and forgetting a microphone have no effect on which input is used.
- Fix: apply the order via `AVAudioSession.setPreferredInput` before recording, or drop the reorder UI.
- Confidence: medium (dictation engine lives partly in FondationKit; no read of these keys was found anywhere)

#### [P1] Hidden-tab overflow rows and the "Usage" search result open an empty page
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsHome.swift:204-208` and `:58`; router `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:51-56`
- Evidence: overflow builds `MSHomeEntry(title: $0.id ...)` for "PRs", "Issues", "Usage"; `MobileSettingsDetail` has no case for them and `MSLegacyRoutes.section(for:)` returns nil, so the default branch renders `MSNote("Nothing to configure here yet.")`.
- Impact: a user who hides the Usage/PRs/Issues tab (Navigation tabs) loses access to it: the replacement row in Settings shows "Nothing to configure here yet." Searching "Usage" or "Limits" hits the same dead end.
- Fix: add cases `"Usage": MobileUsageScreen(store:)`, `"PRs"`, `"Issues"` to `MobileSettingsDetail` (or route to the tab), and a test that every `MSHomeIndex.leaves` target resolves to a non-default page.
- Confidence: high

#### [P1] Remote environments' source-control toggles are `.constant` and cannot be changed
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:1146`
- Evidence: `isOn: .constant(h.kind != "github")`
- Impact: in "Source control providers . <other env>" every switch looks interactive, animates back, and never saves; it also always shows GitHub off regardless of the real value.
- Fix: bind to `targets.kvBool(env, "offerHost.\(h.kind)")` and write with `targets.writeKV`, or render a read-only detail instead of a Toggle.
- Confidence: high

#### [P1] Usage widget overflows the systemMedium family
- File: `apple/Apps/FondationMobile/Widgets/FondationWidgets.swift:138-196`
- Evidence: `maxWindows` is 2 per provider for medium; each provider block is a 12 pt title plus per window a 15 pt percent line, a linear Gauge and a 10 pt reset line, for Claude and Codex, plus the footer. No `ViewThatFits`, no `minimumScaleFactor`, no per-family provider cap.
- Impact: with both providers reporting two windows (the common case), content height is roughly 200 pt for a ~140 pt content area; WidgetKit clips the bottom provider and the "As of" footer.
- Fix: cap total windows per family (medium: 2 total, or 1 per provider), drop reset lines in medium, or use `ViewThatFits` with a compact layout. Verify with WidgetKit previews for all families.
- Confidence: medium (layout estimate, not rendered)

#### [P1] QR scanner shows a black box when camera access is denied (two entry points)
- File: `apple/Apps/FondationMobile/Sources/QRScannerView.swift:79-97`; ungated callers `apple/Apps/FondationMobile/Sources/MobilePanels.swift:515`, `apple/Apps/FondationMobile/Sources/FondationMobileApp.swift:204`
- Evidence: `guard let device ..., let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }` with no UI; only `MobileAddEnvironmentSheet` wraps the scanner in `.mobileScreensCameraGate`.
- Impact: from the two other entry points, a denied or restricted camera produces an empty dark 300 pt box with no explanation or Settings link.
- Fix: check `AVCaptureDevice.authorizationStatus` inside `QRScannerSheet` itself and show a `ContentUnavailableView` with "Open Settings"; apply the gate in one place.
- Confidence: high

#### [P2] QR preview layer never resizes
- File: `apple/Apps/FondationMobile/Sources/QRScannerView.swift:90-93`
- Evidence: `preview.frame = view.bounds` in `viewDidLoad`, no `viewDidLayoutSubviews` override.
- Impact: in `viewDidLoad` the bounds are not the final 300 pt frame, so the aspect-fill layer is sized to the initial view (screen-sized); the visible crop is off-center and wrong after rotation or on iPad split view.
- Fix: keep a reference to the layer and set `previewLayer.frame = view.bounds` in `viewDidLayoutSubviews`.
- Confidence: high

#### [P2] AVCaptureSession stopped on the main thread
- File: `apple/Apps/FondationMobile/Sources/QRScannerView.swift:101` and `:109`
- Evidence: `if session.isRunning { session.stopRunning() }` in `viewWillDisappear`, and `session.stopRunning()` in the metadata delegate whose queue is `.main`.
- Impact: `stopRunning` is blocking; it causes a hitch during sheet dismissal and right after a successful scan (Apple documents both start and stop as blocking calls to keep off main). Start is already dispatched to a background queue, so the two calls can also race.
- Fix: run start/stop on one private serial `sessionQueue`.
- Confidence: high

#### [P2] Live Activity of a turn ignores staleness
- File: `apple/Apps/FondationMobile/Widgets/FondationTurnLiveActivity.swift:44-52`
- Evidence: `TurnTimer` always shows `Text(timerInterval: state.startedAt...Date.distantFuture ...)` unless the phase is final; no `context.isStale` check. The app sets `staleDate: .now + 30 min` (MobileTurnActivity.swift:70).
- Impact: if the app is suspended and stops updating, the Lock Screen and Dynamic Island keep counting up as "Working" indefinitely after the stale date.
- Fix: pass `context.isStale` into the views and show "Out of date, open Fondation" with a static time instead of the running timer.
- Confidence: medium

#### [P2] "Clear cache for <host>" clears every cache, not one environment
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:1475`, `:1490`, `:1504-1513`
- Evidence: both the per-environment row and "Clear all" call the same `clear()`, which runs `URLCache.shared.removeAllCachedResponses()` and deletes every item in the Caches directory.
- Impact: the per-environment confirmation promises "for this environment" but wipes everything (including other environments' usage-limit caches at `Caches/usage-limits-*.json`).
- Fix: scope the env action to files keyed by that base URL, or remove the per-env row and keep one honest "Clear all".
- Confidence: high

#### [P2] Notification preferences: per-change network writes and racing registrations
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsNotifications.swift:587-594`, `:581-585`, `:682-687`
- Evidence: the quiet-hours `DatePicker` binding setter runs `Task { await updateRegistration() }` on every value change; each switch spawns its own unstructured Task; `register` PUTs the whole body each time.
- Impact: scrolling the time wheel fires a burst of PUTs; responses can land out of order so the daemon may keep an older quiet-hours window. Error alerts can stack.
- Fix: debounce (store a single `Task` and cancel the previous one before scheduling, 500 ms), or register on `onDisappear`.
- Confidence: medium

#### [P2] Per-keystroke KV writes for branch prefix and instructions can be applied out of order
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:1264` and `:1304-1311`; writer `apple/Apps/FondationMobile/Sources/MobileSettingsKit.swift:607-622`
- Evidence: each keystroke calls `prefs.string(store, key).wrappedValue = v`, which spawns a new Task with up to 3 retries, plus `targets.writeKV` for remote targets.
- Impact: typing "fondation/" sends ~10 concurrent PUTs per target; a slower earlier request finishing last leaves a truncated prefix on the daemon even though the field shows the full value.
- Fix: commit on submit/blur, or debounce and keep one in-flight write per key (cancel the previous Task).
- Confidence: medium

#### [P2] Widget limits throttle is armed before the fetch succeeds
- File: `apple/Apps/FondationMobile/Sources/MobileWidgetPublisher.swift:58-63`
- Evidence: `lastLimits = .now` is set before `URLSession.shared.data(...)`; any failure returns silently.
- Impact: the first call happens in `.task(id: store.baseURL)` at launch, often before the tunnel is up; the failure then blocks any retry for 5 minutes, so the Usage widget keeps old or empty data.
- Fix: set `lastLimits` only after a 200 response (or use a shorter backoff on failure).
- Confidence: high

#### [P2] Widget "signed out" state uses a launch-argument key
- File: `apple/Apps/FondationMobile/Sources/MobileWidgetPublisher.swift:24-27`
- Evidence: `UserDefaults.standard.string(forKey: "FONDATION_DAEMON_URL") != nil || store.isConnected` decides between "unavailable" and "signedOut".
- Impact: `FONDATION_DAEMON_URL` is a test/launch override; for a real user with saved environments who is momentarily disconnected, the widget says to connect/sign in instead of "unavailable".
- Fix: use `!MobileEnvironmentStore.shared.saved.isEmpty || AccountStore.shared.isSignedIn`.
- Confidence: medium

### UI malfunction

#### [P2] Turning a connector off skips the Disconnect confirmation
- File: `apple/Apps/FondationMobile/Sources/MobileConnectors.swift:163-166` vs `:181` and `:124-128`
- Evidence: the switch setter runs `on ? await service.connect(kind) : await service.disconnect(kind)` directly; the "Disconnect" row opens a dialog warning that every "Always for this thread" grant is forgotten.
- Impact: the same destructive action is confirmed on one control and silent on the other, right next to each other.
- Fix: route the switch-off path through `confirmDisconnect = true`.
- Confidence: high

#### [P2] "Finished runs" and "Only when a thread needs you" are the same setting, inverted
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsNotifications.swift:506-507` and `:516-517`
- Evidence: `eventSwitch("checkmark.circle", "Finished runs", Binding(get: { !onlyNeeded }, set: { onlyNeeded = !$0 }))`
- Impact: flipping one switch flips the other in a different section; reads as a bug.
- Fix: keep one control (the "Notify me about" list) and drop the other.
- Confidence: high

#### [P2] Device Notifications switch reads Off for provisional authorization
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsNotifications.swift:504` vs `apple/Apps/FondationMobile/Sources/MobilePush.swift:47`
- Evidence: settings `get: { device && status == .authorized }`; push treats `[.authorized, .provisional, .ephemeral]` as enabled.
- Impact: with provisional notifications, push registers and notifications arrive, but the master switch shows Off and every child toggle's `updateRegistration` early-returns (`guard device && status == .authorized`), so changes are never sent to the machine.
- Fix: share one `isAllowed(status)` helper across both files.
- Confidence: medium

#### [P2] Guest links toggle hides failures and keeps the wrong state
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:1388-1391`
- Evidence: `guestLinks = on; Task { try? await store.setGuestShareEnabled(on) }`
- Impact: if the daemon refuses (no Fondation Connect, as the footer says is required), the switch stays On and the user believes guest links work.
- Fix: await the call, revert on error and show the message.
- Confidence: high

#### [P2] Silent failures on destructive actions (widget delete, secret delete, GitHub sign-in)
- File: `apple/Apps/FondationMobile/Sources/MobileCustomWidgets.swift:82-86`; `apple/Apps/FondationMobile/Sources/MobileConnectors.swift:131`; `apple/Apps/FondationMobile/Sources/MobileAccountScreens.swift:198-201`
- Evidence: `widgets.removeAll {...}; publish(); try? await client?.delete(widget: w.id)`; `Task { _ = await service.deleteSecret(d.name) }`; `guard let back = try? await auth.webSignIn(...) else { return }`
- Impact: a failed widget delete removes it locally then it reappears on the next 60 s sync; a failed secret delete gives no feedback; a failed GitHub sign-in just does nothing.
- Fix: surface the error (`model.error`, alert) and roll back optimistic UI on failure.
- Confidence: high

#### [P2] Profile "Sign out" has no confirmation, unlike the Account section
- File: `apple/Apps/FondationMobile/Sources/MobileAccountScreens.swift:286` vs `apple/Apps/FondationMobile/Sources/MobileSettingsHome.swift:366` and `:383-388`
- Evidence: profile `Button("Sign out", role: .destructive) { Task { await account.signOut() } }`; the Account section confirms with "This iPhone stops using Fondation Connect...". Waiting screen line 226 also signs out directly.
- Impact: one tap signs the device out (it then needs re-approval from another device).
- Fix: reuse the same `confirmationDialog`.
- Confidence: high

#### [P2] Add environment closes silently after 8 s when the connection fails
- File: `apple/Apps/FondationMobile/Sources/MobileEnvironments.swift:468-483`
- Evidence: `for _ in 0..<32 where !store.isConnected { try? await Task.sleep(...) }; connecting = false; dismiss()`
- Impact: a typo in the address shows a spinner then the sheet disappears with no error; the user must find the diagnostic inside a collapsed row.
- Fix: on timeout keep the sheet open and show the diagnosis (`MobileScreensConnectionDiagnosisDetails`) inline.
- Confidence: high

#### [P2] Environment picker: dead "switching" spinner and no empty state
- File: `apple/Apps/FondationMobile/Sources/MobileScreensEnvironmentPicker.swift:156-164` and `:48-58`
- Evidence: `switching = env.id; store.reconnect(to: u); switching = nil; dismiss()` (synchronous, the ProgressView at line 110 can never render); when `envs.saved` is empty `surface([])` renders an empty card.
- Impact: no feedback while switching; a blank screen with an empty rounded rectangle for new users.
- Fix: remove the dead state or await connection; add an empty state with "Add environment".
- Confidence: high

#### [P2] Usage sheet close button overlaps the toolbar's trailing filter menu
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsHome.swift:372-381`; toolbar at `apple/Apps/FondationMobile/Sources/MobileUsage.swift:65-102`
- Evidence: `.overlay(alignment: .topTrailing) { Button { usage = false } ... .frame(width: 44, height: 44) }` on top of a `NavigationStack` whose `.topBarTrailing` item is the filter Menu (advanced mode).
- Impact: two controls stacked at the same spot; the X can cover the filter or vice versa, and the X ignores safe area/navigation bar layout.
- Fix: add the Close as a `ToolbarItem(placement: .cancellationAction)` inside the Usage NavigationStack when presented modally.
- Confidence: medium

#### [P2] Auto-presented sheets can collide at launch
- File: `apple/Apps/FondationMobile/Sources/MobileWhatsNew.swift:160-168`; `apple/Apps/FondationMobile/Sources/MobileCustomWidgets.swift:699-701`
- Evidence: What's New sets `showing = true` 0.9 s after connecting; the Widgets onboarding sets `route = .onboarding` 2 s after connecting on Chats home, checking only its own `route == nil`.
- Impact: on the first launch after an update both fire; SwiftUI drops the second presentation or presents it after the first is dismissed unexpectedly, depending on which view hosts the modifiers ("only presenting a single sheet is supported" log).
- Fix: route launch-time sheets through one coordinator queue (present next on dismiss).
- Confidence: medium

#### [P2] Avatar crop sheet is set while the camera cover is still dismissing
- File: `apple/Apps/FondationMobile/Sources/MobileAccountScreens.swift:861-865`
- Evidence: `showCamera = false; if let data, let img = ... { cropping = MobileCropImage(image: img) }` in the same tick.
- Impact: presenting a `.sheet` during a `fullScreenCover` dismissal often fails silently on iOS; the photo is taken but the crop UI never appears.
- Fix: set `cropping` in the cover's `onDismiss`, or store the image and present after dismissal.
- Confidence: medium

#### [P2] Bot Live Activity has no deep link
- File: `apple/Apps/FondationMobile/Widgets/FondationBotLiveActivity.swift:13-15` and `:16-39`
- Evidence: no `.widgetURL` on either the Lock Screen view or the Dynamic Island, unlike the Turn and Dictation activities.
- Impact: tapping the bot activity opens the app wherever it was, not the bot.
- Fix: add `.widgetURL(URL(string: "fondation://bots/<id>"))` (and handle it in `MobileAppShortcuts.open`).
- Confidence: high

#### [P3] Dictation Live Activity buttons fail silently when the bridge is not wired
- File: `apple/Apps/FondationMobile/Shared/FondationDictationIntents.swift:11-13`
- Evidence: `await MainActor.run { FondationDictationBridge.handler?(.stop) }` returns `.result()` when `handler` is nil; the bot intent throws a visible error in the same case (`FondationBotIntents.swift:15`).
- Impact: Stop/Pause on the Lock Screen may do nothing with no feedback if the app was relaunched without the bridge.
- Fix: throw a localized error like `BotStopError.unreachable`.
- Confidence: medium

### Layout

#### [P2] Settings typography ignores Dynamic Type
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsKit.swift:10-18` (MSType), fixed row heights at `:721` and `apple/Apps/FondationMobile/Sources/MobileSettingsHome.swift:310`
- Evidence: `static let body = Font.system(size: 16)`, `footnote = Font.system(size: 14)`; `.frame(height: MSHome.rowHeight)`. Grep: 380 `.font(.system(size:` in this slice vs 14 uses of text styles / `relativeTo:` / `@ScaledMetric`.
- Impact: users with larger text sizes get no scaling across all settings, account, usage and environments screens; VoiceOver/large-text users are poorly served. Fixed-height home rows would clip if text ever scales.
- Fix: define MSType with `Font.system(.body)` / `.custom(_, size:, relativeTo:)` and use `minHeight` instead of fixed `height`.
- Confidence: high

#### [P2] Settings-adjacent screens use their own cards and headers instead of MSSection
- File: `apple/Apps/FondationMobile/Sources/MobileScreensEnvironmentPicker.swift:70-83`; `apple/Apps/FondationMobile/Sources/MobileEnvironments.swift:173-178`; `apple/Apps/FondationMobile/Sources/MobileUsage.swift:212`; `apple/Apps/FondationMobile/Sources/MobileAccountScreens.swift:668-729`
- Evidence: picker uses `Text(title.uppercased()).font(.system(size: 12, weight: .bold))` and `MStyle.card` with radius 16 and `Divider()`; Environments uses `MSType.footnoteMedium` headings; Usage cards use radius 24; MSSection uses `FSectionHeader.titleFont`, `MStyle.groupedCard`, radius `FMetrics.cornerRadius` (19) and inset `MSSeparator`. Radius literals 10-29 appear in 14 files.
- Impact: visibly different header case/weight, card color, corner radius and separator insets when moving between Settings, Computers, Environment picker and Usage.
- Fix: build these screens from MSSection/MSSeparator/MSRowLayout; replace literal radii with `MSMetrics.hig.radius`.
- Confidence: high

#### [P2] Hardcoded colors instead of theme tokens, white text on accent
- File: `apple/Apps/FondationMobile/Sources/MobileScreensEnvironmentPicker.swift:144`, `apple/Apps/FondationMobile/Sources/W4MobileSettingsParity.swift:43`, `apple/Apps/FondationMobile/Sources/MobileUsage.swift:220`, `apple/Apps/FondationMobile/Sources/MobileEnvironments.swift:191` and `:462`, `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:273-281`
- Evidence: `.foregroundStyle(.white)` on `MStyle.primary` backgrounds (11 sites in the slice); `FStyle.hex(0x1A1A1A)`, `FStyle.hex(0x1F1F1F)`, `Color.white.opacity(0.08)`; 44 `FStyle.hex(0x...)` / `Color.white` literals overall.
- Impact: `MStyle.onPrimary` exists precisely because light accent palettes (and Codex monochrome) need dark glyphs; white-on-accent loses contrast there. Literal greys do not follow the Claude/Codex theme palettes.
- Fix: use `MStyle.onPrimary`, `MStyle.card`, `MStyle.border`, `MStyle.fg.opacity(...)`.
- Confidence: high

#### [P2] Accent palette "Use for light mode only" in a dark-only app
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:180-183` and `:174-176`
- Evidence: context menu writes `themeLight`; the app is locked to `.preferredColorScheme(.dark)` (`MobileNativeRoot.swift:83`) and `MStyle.primary` is `FStyle.accent(.dark)`.
- Impact: the light-only choice never shows, while the card shows a "Light" badge suggesting it is active.
- Fix: hide light/dark split options until light mode exists.
- Confidence: high

#### [P2] Small tap targets
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsKit.swift:182-187`; `apple/Apps/FondationMobile/Sources/MobileAccountScreens.swift:457`; `apple/Apps/FondationMobile/Sources/MobileSettingsVoice.swift:152-155`; `apple/Apps/FondationMobile/Sources/W4MobileSettingsParity.swift:308`
- Evidence: MSInfoButton `.frame(width: 28, height: 28)` plus `.padding(.vertical, -8)`; machine row menu `.frame(width: 32, height: 32)`; "Forget <mic>" is a bare `Image(systemName: "minus.circle")` (~17 pt); raw audio mic `.frame(minWidth: 32, minHeight: 32)`.
- Impact: below the 44 pt HIG minimum; the (i) button is used in many section headers.
- Fix: keep the glyph size but give a 44x44 `contentShape`/frame.
- Confidence: high

#### [P2] Widget and Live Activity text uses fixed point sizes
- File: `apple/Apps/FondationMobile/Widgets/FondationWidgets.swift:76-97`, `apple/Apps/FondationMobile/Widgets/FondationTurnLiveActivity.swift:26-28`, `apple/Apps/FondationMobile/Widgets/FondationBotLiveActivity.swift:35`
- Evidence: `.font(.system(size: 13, weight: .semibold))` etc. for `.accessoryRectangular` and Dynamic Island; compact trailing `Text(context.attributes.botName).lineLimit(1).frame(maxWidth: 64)`.
- Impact: Lock Screen accessory widgets are expected to follow system text styles; a header plus two 12-13 pt rows is at the edge of the accessoryRectangular height. Bot names truncate to a few characters in compact trailing.
- Fix: use `.headline`/`.caption` styles in accessory families, and an icon or initials in compact trailing.
- Confidence: medium

#### [P2] QR scanner sheet is in French while the rest of the app is English
- File: `apple/Apps/FondationMobile/Sources/QRScannerView.swift:16-18`, `:31`, `:38`, `:51`, `:55`
- Evidence: "Simulateur iOS", "Ou coller l'URI d'appairage", "Appairer maintenant", "Scanner QR Mac", "Fermer".
- Impact: mixed-language UI in the pairing flow.
- Fix: translate to English (and add to the string catalog).
- Confidence: high

#### [P3] Microphone info text promises swipe-to-forget
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsVoice.swift:145-146`
- Evidence: info says "Swipe left on a named microphone to forget it." but the UI uses a minus button and there is no `swipeActions`.
- Impact: instructions do not match the control.
- Fix: update the text.
- Confidence: high

### Bad practice

#### [P2] Settings account root polls the account service every 10 s forever
- File: `apple/Apps/FondationMobile/Sources/MobileAccountScreens.swift:759-772`
- Evidence: `while !Task.isCancelled { try? await Task.sleep(for: .seconds(account.isApproved ? 10 : 3)); ... await account.reload(); ... await MobileAccountConnect.autoConnect(store: store) }` on the app root.
- Impact: constant network and battery use while the app is open, plus every screen that also calls `account.reload()` on appear (MobileAccountScreen, MobileAccountProfile, MobileSettingsAccountSection, MobileAccountEnvironmentsSection) doubles requests.
- Fix: poll only when not approved; otherwise refresh on scene activation, push or pull-to-refresh.
- Confidence: high

#### [P2] Duplicate pollers for usage limits
- File: `apple/Apps/FondationMobile/Sources/MobileUsageRing.swift:226-233`, `apple/Apps/FondationMobile/Sources/MobileScreensUsageLimits.swift:270-281`, `apple/Apps/FondationMobile/Sources/MobileWidgetPublisher.swift:58-66`
- Evidence: ring button every 120 s, limits screen every 60 s, widget publisher every 5 min, each with its own `URLSession.shared` call and cache.
- Impact: redundant requests over the relay; three caches that can disagree (ring vs screen vs widget).
- Fix: one `MobileUsageStore` owning fetch + cache, consumed by all three.
- Confidence: high

#### [P2] Scheduled tasks load runs three times and serially per task
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:886-895`, `:1024-1028`
- Evidence: both `.task(id: reloadKey)` and `.onAppear { Task { await store.refreshAdminData(); ...; await loadOptions() } }`; `reloadKey` changes once schedules arrive, rerunning `loadOptions`, which awaits 2 requests per task sequentially.
- Impact: with 10 tasks, 60 sequential requests on open; slow "Next run" lines and wasted traffic. The `onAppear` Task is not cancelled on leave.
- Fix: one `.task`, `withTaskGroup` for per-task options/errors.
- Confidence: high

#### [P2] Usage consent answer starts a second polling loop
- File: `apple/Apps/FondationMobile/Sources/MobileUsage.swift:234-237` and `:126-158`
- Evidence: `answer(_:)` runs `Task { await load() }` while `.task(id:)` may already be inside `load()`'s up-to-900-iteration loop; the unstructured Task is not cancelled when the screen goes away.
- Impact: two concurrent pollers hitting `fetchUsage` every 0.4-1.2 s until the scan completes, continuing after the sheet is closed.
- Fix: include `agentConsent` in the `.task(id:)` key and drop the manual Task.
- Confidence: high

#### [P2] 1Password CLI install polling is an uncancelled loop
- File: `apple/Apps/FondationMobile/Sources/MobileConnectors.swift:476-482`
- Evidence: `Task { error = await service.installOnePasswordCLI(); while service.passwordSource(id)?.status == "installing" { try? await Task.sleep(for: .seconds(3)); ... } }` (no `Task.isCancelled` check, unlike the `.task` loop at 467-472).
- Impact: keeps polling every 3 s after the user leaves the page, until install ends.
- Fix: drive it from the existing `.task` loop (trigger by state) or store and cancel the Task on disappear.
- Confidence: high

#### [P3] Dead views, some with divergent settings keys
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:522` (MobileVoiceSettings), `:573` (MobileVoiceAdvancedSettings), `:640` (MobileProvidersSettings), `:1526` (MobileDiagnosticsPage); `apple/Apps/FondationMobile/Sources/MobileSettingsKit.swift:645-729` (MSIndexList, MSIndexRow); plus MobileScheduledTaskEditor, MSAppSignIn, MSEnvironmentVoiceStatus, MobileHostPressureAgentRow, MobileScreensAccountLabel (each referenced only at its declaration)
- Evidence: e.g. MobileVoiceAdvancedSettings writes `fondation.mobile.readAloudSpeed/Background/SkipCode` while playback reads `pref.readAloud.*` (`FondationKit/AppleNativeHelpers.swift:56`, `ReadAloudBar.swift:80`). `MobileSettingsVoice.consent` alert (line 99) is never set to true and `envDescription` (106) is unused.
- Impact: about 600 lines of unreachable UI that look authoritative; reviving one would reintroduce the wrong keys.
- Fix: delete them (git keeps history).
- Confidence: high

#### [P3] Many parallel row components for the same look
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsKit.swift:218` (MSRowLayout), `apple/Apps/FondationMobile/Sources/MobileSettingsHome.swift:293` (MSHomeRowLabel), `apple/Apps/FondationMobile/Sources/MobileSettingsKit.swift:707` (MSIndexRow), `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:1195` (MSProviderRow)
- Evidence: 4 icon+label+value+chevron implementations with different icon widths (21 vs 24), icon sizes (17 vs 19), label sizes (16 vs 17) and row heights; 22 extra ad-hoc `HStack ... .frame(minHeight: MSMetrics.hig.minRow)` rows outside the kit.
- Impact: the home list and section pages have slightly different icon column and text size, so separators and text do not align between levels.
- Fix: make MSHomeRowLabel and MSProviderRow thin wrappers over MSRowLayout.
- Confidence: high

#### [P3] Direct `URLSession.shared` calls to the daemon bypass the store session
- File: e.g. `apple/Apps/FondationMobile/Sources/MobileScreensUsageLimits.swift:299`, `apple/Apps/FondationMobile/Sources/MobileSettingsPages.swift:1091`, `apple/Apps/FondationMobile/Sources/MobileSettingsEnvUpdate.swift:67`
- Evidence: 35 `URLSession.shared` call sites in the slice; the store's session carries the local-daemon `Authorization` header and a 15 s timeout (`LocalDaemonAuth.swift:136-145`).
- Impact: inconsistent auth/timeout/401-retry behavior across screens; requests to a token-protected loopback daemon from these screens would fail while store calls succeed.
- Fix: route through `store.daemonData(for:)`.
- Confidence: medium (on iOS the loopback is usually the relay tunnel, so impact depends on the target)

#### [P3] Filter menu never loads archived flags for projects added later
- File: `apple/Apps/FondationMobile/Sources/MobileSettingsKit.swift:513-515` with `:575`
- Evidence: `.task(id: projects.map(\.id)) { await prefs.load(...) }` but `load` starts with `guard !loaded else { return }`.
- Impact: a project archived or added after the first load shows without "· Archived" in the filter.
- Fix: set `prefs.loaded = false` before reloading (as other pages do).
- Confidence: high

#### [P3] Cold-launch shortcut applied after a fixed 800 ms sleep
- File: `apple/Apps/FondationMobile/Sources/MobileWidgetPublisher.swift:205-210`
- Evidence: `try? await Task.sleep(for: .milliseconds(800))` then `MobileAppShortcuts.perform(item)`.
- Impact: on slow devices the navigation stack may not be ready and the Home Screen quick action is dropped; on fast ones it adds latency.
- Fix: perform once the root signals readiness (for example a `@State` flag set in the root `onAppear`).
- Confidence: medium

#### [P3] AnyView-based widget spec renderer
- File: `apple/Apps/FondationMobile/Shared/CustomWidgetRenderer.swift:226-276`, `:417-470`
- Evidence: 53 `AnyView` wraps; `decorated(_:)` re-wraps for every modifier.
- Impact: acceptable for a data-driven interpreter, but each modifier adds a type-erased layer; widget extensions have a tight memory budget and large layouts could hit it.
- Fix: apply modifiers through a single `ViewModifier` struct with optional values instead of chained AnyView re-wrapping.
- Confidence: medium

### Accessibility

#### [P2] Dismiss-by-tap notices have no accessible action
- File: `apple/Apps/FondationMobile/Sources/MobileAccountScreens.swift:281-284` and `:881-886`
- Evidence: `Text(notice)...onTapGesture { account.connectNotice = nil }`; avatar error `.onTapGesture { account.avatarError = nil }`.
- Impact: VoiceOver users cannot tell these are dismissible and get no button trait.
- Fix: use a Button with "Dismiss" label or `.accessibilityAction(named: "Dismiss")`.
- Confidence: high

#### [P3] Linked environment rows are tap-gesture "buttons"
- File: `apple/Apps/FondationMobile/Sources/MobileScreensConnection.swift:331-333`
- Evidence: `.onTapGesture { ... connecting = ... }` with `.accessibilityAddTraits(.isButton)` on a combined element.
- Impact: works for VoiceOver activation only through the trait; no press feedback; inconsistent with MSPressStyle rows.
- Fix: use `Button` with `MSPressStyle()`.
- Confidence: high

### Cross-cutting patterns

- Settings written but never read: 21 `@AppStorage` keys declared in settings pages have no consumer outside settings (verified individually, including constructed keys): `colorScheme`, `language`, `baseFontSize`, `font`, `monoFont`, `renderMath`, `terminalCustomSize`, `terminalFontSize`, `codeCustomSize`, `codeFontSize`, `wordBreak`, `toolCalls`, `streamingHaptics`, `workingSection`, `projectGrouping`, `enterSends`, `threadRowLayout`, `rowSameHeight`, `providerStyle`, `showProject`, `showPullRequest`, plus `micOrder`/`forgottenMics`/`transcribeOn` outside settings, and one key mismatch (`usageShowUsed` vs `usage.limitsShowUsed`). Recommend a CI test that parses `@AppStorage("...")` in settings files and fails if the key has no reader elsewhere.
- Keys are string literals scattered across files (about 60 distinct `@AppStorage("...")` literals in this slice, several declared in 2 to 5 views with defaults that must stay in sync, for example `transcribeOn` x5, `hiddenTabs` x3, `enterSends` x3). Centralize in typed `enum ...Prefs { static let key }` as already done for `MobileNotificationPrefs` and `MobileModelPickerPrefs`.
- Fixed typography: 380 `.font(.system(size:` vs 14 Dynamic Type aware fonts in the slice; MSType itself is fixed size.
- Fire-and-forget `Task {}` from bindings and buttons (dozens of sites) with `try?` swallowing (80 `try? await`): errors disappear, writes race, loops outlive views. Prefer `.task(id:)`, stored cancellable Tasks, and surfaced errors.
- Polling loops: account root (3-10 s), usage limits (60 s), usage ring (120 s), widgets sync (60 s), usage report (0.4-1.2 s), password source install (3 s), waiting-for-approval (4 s). Consider a single scheduler tied to scene phase.
- Visual tokens: 14 files use literal corner radii (10-29) and 44 literal colors (`FStyle.hex(0x...)`, `Color.white`), 11 `.white` on accent instead of `MStyle.onPrimary`.
- Row components: 4 near-identical label-row implementations plus 22 ad-hoc rows.
- Dead code: 10+ unreferenced view types in the slice.

### Strengths

- Secrets use `SecureField` everywhere they are entered (connector vault, cloud speech keys, source-control tokens, OpenRouter), with "Saved, enter a new value to replace" placeholders.
- A coherent settings kit (MSPage, MSSection, MSRowLayout, MSSwitch, MSChoice) with VoiceOver labels, `.isSelected`/`.isHeader` traits and hints on almost every row; icon-only buttons in toolbars are labeled.
- `MSServerPrefs` caches values per environment and replays pending writes after a tunnel drop, so a toggle survives being offline.
- Many pages have explicit loading, empty and error states (Client Storage, Licenses, Transcription models, Usage scanning progress, Machines load error with Retry, scheduled tasks "Loading tasks...").
- Destructive actions are mostly confirmed (remove environment, deregister/revoke, delete task, delete widget, clear caches, reset credit).
- Widgets: shared code and App Group isolation are clean (no network in the static widgets, App Group entitlements match on both targets), accessibility labels on usage gauges, accented-mode tinting handled, Live Activities ended with explicit dismissal policies in the app.

---

## Part 3: bots, pull requests, misc screens, iPad

Scope: 68 files under `apple/Apps/FondationMobile/Sources/` (MobileBot*, MobileBots*, MobileNewBotSheet, MobilePR*, MobileMisc*, MobileScreens* except Usage/Connection/EnvironmentPicker, MobileAttachment*, MobileAutomations, MobilePanels, MobileParityW3, W4MobileScreensParity, MobileRemoteDesktop, MobileWave19*, MobileFrameProbe). Static read only, nothing built.

Note: `MobileBotTodayTab.swift` changed on disk during the audit (420 lines, then 669 lines with an Undo bar). Findings on that file quote the 669-line working copy.

Tokens used as reference: `MStyle` (MobileNativeRoot.swift:19, theme-driven surfaces, `primary` and `onPrimary`), `FondationPalette`, `MSType` (settings type scale), `BotProactiveStyle`.

### Bug

#### [P1] Approval panel locks itself after a failed answer
- File: `apple/Apps/FondationMobile/Sources/MobileBotPhone.swift:298`
- Evidence: `responding.insert(reqId)` then `Task { await store.respondApproval(...) }`; `responding` is only trimmed in `.onChange(of: cards.compactMap(\.kind.requestId)) { responding.formIntersection(ids) }` (line 281). `respondApproval` (FondationAPI.swift:1252) returns `Void` and swallows every non-401 failure.
- Impact: if the dispatch fails (tunnel drop, daemon busy), the card stays open, its request id stays in `responding`, so Allow, Decline and "Allow for this session" stay disabled at 50% opacity forever. The user cannot answer the bot from the chat until the page is recreated. There is also no error message.
- Fix: make `respondApproval` return a success flag (or throw), remove the id from `responding` on failure and show `MobileBotNotices.error`. Fire the haptic after success, not before.
- Confidence: high

#### [P1] Guide tab never offers "Finish review": state compared to "OPEN"
- File: `apple/Apps/FondationMobile/Sources/MobilePRDetail.swift:72`
- Evidence: `onFinishReview: state == "OPEN" ? { sheet = .review("comment") } : nil`, while `MobilePullRequestDetail.state` is normalized to lowercase (FondationAPI+MobilePR.swift:157: `default: "open"`) and every other check in the file uses `"open"` (lines 162, 249, 310, 379, 600).
- Impact: the review guide's finish action is always nil, so the guided review flow dead-ends without a submit button.
- Fix: compare `state == "open"` (better: an enum `MobilePR.State` so string casing cannot drift).
- Confidence: high

#### [P1] Reacting to the PR description posts the reaction on someone else's comment
- File: `apple/Apps/FondationMobile/Sources/MobilePRDetail.swift:738`
- Evidence: `guard let id = meta?.comments.compactMap(\.commentId).first else {...}; await reactComment(id, reaction)` with the comment "le premier commentaire porte la réaction". `reactComment` then bumps a local counter only (`reactions[reaction, default: 0] += 1`).
- Impact: a 👍 on the description lands on the first conversation comment (possibly by another person) on GitHub. The local counter starts at 0 and never reflects real counts.
- Fix: use the issue reactions endpoint for the PR body (`/repos/{o}/{r}/issues/{n}/reactions`), load real counts with the detail, or hide the reaction bar on the description.
- Confidence: high

#### [P1] Posting a reply in a review discussion does not show the reply
- File: `apple/Apps/FondationMobile/Sources/MobilePRSheets.swift:576`
- Evidence: `try await store.mobileReviewThreadAction(..., action: "reply", body: reply); reply = ""; notice = "Reply posted."; error = nil; onChange()`. `thread` is a `@State var` seeded once; `onChange` reloads the parent's `threads`, never this sheet's `thread`.
- Impact: the user sends a reply, the field clears, "Reply posted." appears, but the list still ends on the previous comment. Looks like the reply was lost; users re-send and create duplicates.
- Fix: after a successful reply call `loadMore()` (it already refetches the thread by id) or append an optimistic comment.
- Confidence: high

#### [P1] Swipe-back is likely lost on screens that hide the navigation bar
- File: `apple/Apps/FondationMobile/Sources/MobileBotPhone.swift:54`, `apple/Apps/FondationMobile/Sources/MobileScreensBrowser.swift:482`
- Evidence: `.toolbar(bot == nil ? .visible : .hidden, for: .navigationBar)` with a custom 40x40 chevron `Button { dismiss() }`; the browser does `.toolbar(.hidden, for: .navigationBar)`. No `interactivePopGestureRecognizer` workaround exists in the target (grep). The terminal screen explicitly keeps the system bar "for interactive swipe back" (MobileScreensTerminal.swift:71), which shows the team hit this.
- Impact: on the redesigned bot chat (the main bot screen on iPhone) the edge swipe back does nothing on iOS versions where a hidden bar disables the pop gesture; only the small custom button works.
- Fix: keep the system navigation bar with a custom `ToolbarItem(.principal)` header (avatar, name, status), or install a small `UINavigationController` delegate that re-enables `interactivePopGestureRecognizer`. Verify on device.
- Confidence: medium (behavior varies by iOS version; needs a device check)

#### [P1] Browser JS dialogs can leave WebKit completion handlers uncalled
- File: `apple/Apps/FondationMobile/Sources/MobileScreensBrowser.swift:379`
- Evidence: alert, confirm, prompt and auth challenges store their `completionHandler` in `model.dialog = Dialog(...)`. A new dialog overwrites the previous one; the screen can `dismiss()` itself (line 491, tabs empty) or be popped while a dialog sheet is up. `finish()` (line 795) is the only caller of `complete`.
- Impact: WebKit raises `NSInternalInconsistencyException` ("Completion handler passed to ... was not called") when the block is released uncalled: crash or a page frozen on its `alert()`.
- Fix: in `MobileScreensBrowserModel`, call the pending completion with a cancel value before replacing `dialog`, and in `deinit`/`onDisappear`; queue dialogs instead of overwriting.
- Confidence: medium

#### [P2] Approve from Today always reports success
- File: `apple/Apps/FondationMobile/Sources/MobileBotTodayTab.swift:211`
- Evidence: `land(item) { await store.respondApproval(threadId: c.threadId, requestId: c.requestId, mode: "once"); return nil }` (also lines 216, 220, 225). `respondApproval` returns `Void`, so the action is always "ok".
- Impact: the button turns into a check, a success haptic plays, the row leaves; if the dispatch failed the card silently comes back on the next 20 s refresh.
- Fix: same as the panel finding: return a result from `respondApproval` and map it to the error string.
- Confidence: high

#### [P2] Deleting a bot from its profile lands on "This bot no longer exists"
- File: `apple/Apps/FondationMobile/Sources/MobileBotSettingsTab.swift:527`
- Evidence: `deleteBot()` calls `dismiss()` (pops the Advanced page); `MobileBotProfile` then sees `.onChange(of: bot == nil) { popToThread() }` (MobileBotProfile.swift:80), which returns to `MobileBotPhonePage`, whose `missing` view shows "This bot no longer exists" (MobileBotPhone.swift:149). Two pops run at once.
- Impact: after confirming Delete, the user ends on an error-looking dead page instead of the bot list, with a possible double-pop animation glitch. iPad: the sheet closes onto the same dead page.
- Fix: after a successful delete, pop to the bots list route (`MobileScreens.push(.bots())` / replace root) in one navigation change.
- Confidence: medium

#### [P2] Persona autosave spams "Persona saved" toasts and VoiceOver announcements
- File: `apple/Apps/FondationMobile/Sources/MobileBotProfile.swift:410`
- Evidence: `.onChange(of: persona) { personaSave = Task { try? await Task.sleep(for: .seconds(1.5)); ... savePersona() } }`; each save goes through `MobileBotSettingsWriter.save`, which ends with `notices.success(BotSettingsPatch.confirmation(...))` ("Persona saved") and `MobileBotNotices.show` posts an `AccessibilityNotification.Announcement`.
- Impact: every typing pause pops a toast at the bottom (over the keyboard area) and interrupts VoiceOver; each pause also costs a GET and a PATCH.
- Fix: pass a `quiet` flag for autosaves (no success toast), save persona on focus loss and on disappear only, or debounce to a longer interval.
- Confidence: high

#### [P2] New bot: a failed proactive override is ignored
- File: `apple/Apps/FondationMobile/Sources/MobileNewBotSheet.swift:154`
- Evidence: `_ = await store.saveBotProactiveSettings(bot.id, proactiveSettings)`.
- Impact: the user flips "Proactive" off for the Assistant template, creation succeeds, the save fails, and the bot starts checking in on its own with no notice.
- Fix: check the result and show `MobileBotNotices.error("Could not turn off check-ins", ...)` after `onCreated`.
- Confidence: high

#### [P2] Undo bar actions can be lost when leaving Today within 5 seconds
- File: `apple/Apps/FondationMobile/Sources/MobileBotTodayTab.swift:312`
- Evidence: `deferred` hides the row, stores the closure in `@State actions`, then `Task { try? await Task.sleep(for: .seconds(5)); if pending == p { commit(p) } }`. Nothing commits pending work on `onDisappear` or on `bot.id` change.
- Impact: Done / Snooze / Dismiss followed by Back within 5 s relies on `@State` of a view that is gone; the row is hidden locally (`proactive.hide`) but the Mac may never receive the action, so the follow-up reappears later.
- Fix: commit `pending` in `.onDisappear` and when `bot.id` changes, or keep the pending queue in `BotProactiveStore` instead of view state.
- Confidence: medium (depends on SwiftUI state lifetime after removal)

#### [P2] Browser model and its WKWebView are rebuilt on every parent re-render
- File: `apple/Apps/FondationMobile/Sources/MobileScreensBrowser.swift:422`
- Evidence: `@State private var model = MobileScreensBrowserModel()` where `init()` creates a `WKWebViewConfiguration`, a user script and a `WKWebView` (lines 249-260). Same pattern for `pip = MobilePictureInPicture()` and `remote = PreviewStreamRemote()`.
- Impact: the `@State` initial expression runs every time the struct is initialized; SwiftUI keeps the first instance but each re-init allocates (and tears down) a full WKWebView and web content process plumbing. Visible as hitches when the parent updates.
- Fix: make the model lazily created: `@State private var model: MobileScreensBrowserModel?` set in `.task`, or hold it in a parent-owned store.
- Confidence: high

#### [P2] Picture in picture leaks its host view and leaves the audio session active
- File: `apple/Apps/FondationMobile/Sources/MobileScreensPiP.swift:58`
- Evidence: `prepare()` does `window?.addSubview(v); host = v`; `stop()` (line 53) only stops the controller and the timer. `setCategory(.playback ...)`/`setActive(true)` (line 34) is never undone.
- Impact: each browser or device screen that used PiP leaves a 16x9 view plus an `AVSampleBufferDisplayLayer` in the key window for the app's lifetime, and the audio session stays in playback mode (can change how other audio behaves).
- Fix: in `stop()` (and a `deinit` path) remove `host` from its superview, nil the controller, and `setActive(false, options: .notifyOthersOnDeactivation)`.
- Confidence: high

#### [P2] Journal thumbnails and inspector thread bypass the store's networking
- File: `apple/Apps/FondationMobile/Sources/MobileBotJournalTab.swift:325`, `apple/Apps/FondationMobile/Sources/MobileScreensIPadInspectorThread.swift:145`
- Evidence: `try? await URLSession.shared.data(from: url)` while all other bot routes go through `botsRequestWithHeaders` -> `daemonData` (FondationAPI+Bots.swift:427, "Local daemon: its API token, re-read and retried once after a 401"). The inspector decodes with a bare `JSONDecoder()`.
- Impact: when the daemon requires its token (or after a token rotation) thumbnails stay as the "photo" placeholder and the inspector shows "Couldn't load this thread." with no retry on 401. The thumbnail `UIImage(data:)` also decodes on the main actor.
- Fix: add `store.botThumbnail(_:) async -> UIImage?` and `store.fetchThreadPage(_:)` in FondationKit using the authenticated session; decode with `byPreparingForDisplay()`.
- Confidence: medium (depends on whether the tunnel injects auth itself)

#### [P2] iPad: size class change rebuilds the detail and the bot page
- File: `apple/Apps/FondationMobile/Sources/MobileScreensIPad.swift:157`, `apple/Apps/FondationMobile/Sources/MobileBotPage.swift:83`
- Evidence: `if active { GeometryReader { HStack { sidebar; detail() } } } else { detail() }` and `if sizeClass == .compact { MobileBotPhonePage(...) } else { regularBody }`.
- Impact: resizing in Split View or Stage Manager across compact and regular gives `detail()` a new structural identity: scroll position, segment, composer draft of the embedded bot chat (`MobileShellView`) and any `@State` reset; the bot page switches between two unrelated view trees mid-session.
- Fix: keep one container (`NavigationSplitView`, or always the same `HStack` with a zero-width sidebar) so `detail()` keeps its identity; for the bot page, share the chat subtree and only swap the chrome.
- Confidence: medium

#### [P2] Bot screen capture cannot be zoomed or opened full screen on iPhone
- File: `apple/Apps/FondationMobile/Sources/MobileBotScreenTab.swift:74`
- Evidence: `Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)` inside a plain `ScrollView`, no gesture, no `fullScreenCover`.
- Impact: a 1512 to 3024 pt wide Mac screenshot shown in ~360 pt is unreadable; the amber target ring around what the bot wants to click is a few pixels wide. The user cannot verify what they approve.
- Fix: tap to open a full-screen zoomable viewer (the app already has `MobilePRMediaPreview` and a PDF/image full screen in MobileMiscFiles), or a `ScrollView([.horizontal, .vertical])` with `MagnifyGesture`.
- Confidence: high

#### [P2] Unsaved MEMORY.md edits are dropped on Back without warning
- File: `apple/Apps/FondationMobile/Sources/MobileBotSettingsTab.swift:394`
- Evidence: the memory editor saves only via "Save memory" (line 419); no `onDisappear`, no `interactiveDismissDisabled`, no confirmation when `memory != memorySaved`.
- Impact: on the iPhone Advanced page (pushed) a swipe back loses the edit; on iPad the sheet's swipe down does the same.
- Fix: confirm on leave when dirty (`.interactiveDismissDisabled(dirty)` plus an alert on Back), or keep a draft per bot.
- Confidence: high

#### [P2] PR review discussion "Resolve" can fire twice
- File: `apple/Apps/FondationMobile/Sources/MobilePRSheets.swift:570`
- Evidence: `Button(thread.resolved ? "Unresolve" : "Resolve") { Task { await act(...) } }` with no busy flag or `.disabled`.
- Impact: a double tap sends resolve then resolve (or resolve/unresolve toggling if state refreshes between), producing a provider error alert.
- Fix: add `@State var acting` and disable the button while the call runs.
- Confidence: high

### UI malfunction

#### [P2] Approval panel covers the end of the bot conversation
- File: `apple/Apps/FondationMobile/Sources/MobileBotPhone.swift:40`
- Evidence: `.overlay(alignment: .bottom) { if !cards.isEmpty { MobileBotApprovalPanel(...) } }` over the `VStack` that contains `MobileShellView`; the panel is roughly 27 + 124 (preview) + 56 + 108 + 44 pt tall and does not add a bottom inset to the timeline.
- Impact: the bot's last message (usually the explanation of what it wants to do) sits under the panel and cannot be scrolled above it while the card is open.
- Fix: use `.safeAreaInset(edge: .bottom)` for the panel (and hide the composer explicitly), or measure its height and pass it as a bottom content margin to the thread.
- Confidence: medium (exact overlap depends on the thread's own bottom inset)

#### [P2] Line comments in the PR diff are only reachable by long press
- File: `apple/Apps/FondationMobile/Sources/MobilePRFiles.swift:270`
- Evidence: "Add review comment" and "Move draft to this line" exist only in `.contextMenu` on each diff line; no tap action, no visible affordance; the replacing banner even tells the user to "choose ... from its menu".
- Impact: the primary review action on phone is hidden; first-time users cannot find how to comment on a line.
- Fix: tap on a line selects it and shows a small "Comment" button, keep the context menu as a shortcut.
- Confidence: high

#### [P2] iPad sidebar lists give no selected state for the open item
- File: `apple/Apps/FondationMobile/Sources/MobileScreensIPad.swift:205`
- Evidence: `MobileScreensDetailLink` renders `Button { opener.open(value) } label: { label() }.buttonStyle(.plain)`; `MobilePRListRow(item:busy:)` (MobilePRList.swift:478) has no selected parameter. Bots get one (`MobileBotsSelection`), PRs do not.
- Impact: on iPad the PR list in the sidebar never highlights which PR is shown in the detail column.
- Fix: pass a `selectedId` through the environment opener and draw a selection background plus `.isSelected` trait.
- Confidence: medium

#### [P3] Command palette shows ⌘1 to ⌘9 hints on iPhone
- File: `apple/Apps/FondationMobile/Sources/MobileMiscCommandPalette.swift:253`
- Evidence: `if index < 9 { Text("⌘\(index + 1)") ... }` unconditionally.
- Impact: keyboard hints with no hardware keyboard take 32 pt of each row and read as noise (VoiceOver reads them too).
- Fix: show only when a hardware keyboard is attached (`GCKeyboard.coalesced != nil`) or on iPad regular width.
- Confidence: high

### Layout

#### [P2] White label on the accent instead of `MStyle.onPrimary`
- File: `apple/Apps/FondationMobile/Sources/MobilePRFiles.swift:145`
- Evidence: `.foregroundStyle(.white) ... .background(MStyle.primary, in: Capsule())`. Same at MobilePRDetail.swift:542, MobileScreensIPad.swift:86, 102, 292, 333, 436, MobileScreensGuestShare.swift:111 and 141, MobileScreensReview.swift:379, MobileBotsList.swift:508 (`MobileBotWideButton`). `MStyle.onPrimary` exists for exactly this ("blanc ou encre selon le contraste", MobileNativeRoot.swift:33) and is used in only 8 places.
- Impact: with a light accent from the theme store (Claude/Codex palettes or a user accent) the primary buttons become white on pale yellow/green: unreadable.
- Fix: replace `.white` on accent fills with `MStyle.onPrimary`; add a `PrimaryCapsuleButtonStyle` so it cannot drift.
- Confidence: high

#### [P2] Tap targets under 44 pt on frequent controls
- File: `apple/Apps/FondationMobile/Sources/MobileBotSettingsTab.swift:283`
- Evidence: chip remove `xmark` `.frame(width: 22, height: 22)`; bot chat back button `.frame(width: 40, height: 40)` (MobileBotPhone.swift:93) and iPad bot menu 40x40 (MobileBotPage.swift:214); PR comment menu `.frame(width: 28, height: 24)` (MobilePRDetail.swift:524); PR file collapse chevron and "viewed" checkbox with no frame at all (MobilePRFiles.swift:217, 228); terminal session tabs `.frame(height: 30)` and "+" 30x30 (MobileScreensTerminal.swift:324, 333); PR filter chips `.frame(height: 30)` (MobilePRList.swift:264); journal turn menu `.frame(height: 32)` (MobileBotJournalTab.swift:150).
- Impact: mis-taps, especially the 22 pt remove button next to the chip text (removes an allowed app by accident).
- Fix: keep the visual size but extend the hit area: `.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())`.
- Confidence: high

#### [P2] Text uses fixed point sizes everywhere: Dynamic Type has no effect
- File: `apple/Apps/FondationMobile/Sources/MobileBotPhone.swift:105`
- Evidence: bot header name `.font(.system(size: 13, weight: .semibold))`, chevron `size: 9`, status line `size: 11.5` (line 177). Across the 68 files: 908 `.font(.system(size:` and 0 uses of `relativeTo:`, `@ScaledMetric` or `dynamicTypeSize`.
- Impact: users with larger text settings see no change; 11.5 pt gray status text on the main bot screen is below comfortable reading size.
- Fix: map the sizes onto `MSType` / text styles (`.font(.footnote)`, `.caption`) or `Font.custom(..., size:, relativeTo:)`; start with the bot chat header and PR detail.
- Confidence: high

#### [P2] Welcome screen sized from `UIScreen.main.bounds`
- File: `apple/Apps/FondationMobile/Sources/MobileMiscWelcome.swift:53`
- Evidence: `.frame(maxWidth: .infinity, minHeight: UIScreen.main.bounds.height - 120)`.
- Impact: in iPad Split View, Slide Over or Stage Manager the window is shorter than the screen, so the content is pushed below the fold and the main "Sign in" button needs scrolling; `UIScreen.main` is deprecated since iOS 16.
- Fix: `containerRelativeFrame(.vertical)` or a `GeometryReader` on the scroll view.
- Confidence: high

#### [P2] Hardcoded hex colors bypass the theme tokens
- File: `apple/Apps/FondationMobile/Sources/MobileScreensIPad.swift:37`
- Evidence: `FStyle.hex(0x2A2A2A)` divider, `FStyle.hex(0x222222)` sidebar border (line 167), `FStyle.hex(0x5A5A5A)` icon (95), `FStyle.hex(0x1F1F1F)` button (447); `FStyle.hex(0x1F1F1F)` user bubble (MobileScreensIPadInspectorThread.swift:132); `FStyle.hex(0x161616)` palette (MobileMiscCommandPalette.swift:209); `FStyle.hex(0xF472B6)` instead of `BotProactiveStyle.pink` (MobileBotTodayTab.swift:664); `Color(red: 0xAA/255...)` (MobileMiscWelcome.swift:27, 42-43); `Color(red: 0.2, green: 0.78, blue: 0.35)` instead of `FondationPalette.doneGreen` (MobileBotIssue.swift:245). 55 `FStyle.hex(0x` literals in scope.
- Impact: `MStyle` surfaces follow the selected theme (FondationThemeStore), these do not: dividers and bubbles keep the default grays on the Claude/Codex themes.
- Fix: use `MStyle.border`, `MStyle.card`, `MStyle.tertiary`, `BotProactiveStyle.pink`, `FondationPalette.doneGreen`.
- Confidence: high

#### [P2] Browser dialog sheets use fixed heights
- File: `apple/Apps/FondationMobile/Sources/MobileScreensBrowser.swift:513`
- Evidence: `.presentationDetents([.height(d.kind == .auth ? 330 : 240)])` with `interactiveDismissDisabled()`.
- Impact: a long `alert()` message or larger text clips the Accept/Dismiss buttons, and the sheet cannot be dragged to see them: the page stays blocked on the dialog.
- Fix: `.presentationDetents([.medium, .large])` or measure the content height.
- Confidence: high

### Bad practice

#### [P2] Journal and diff lists build every row eagerly
- File: `apple/Apps/FondationMobile/Sources/MobileBotJournalTab.swift:41`, `apple/Apps/FondationMobile/Sources/MobilePRFiles.swift:240`
- Evidence: journal: `LazyVStack { ... VStack(spacing: 0) { ForEach(Array(entries.enumerated()), ...) } }`, the inner VStack is not lazy and grows by 50 per page. Diff: each file card holds `ScrollView(.horizontal) { VStack { ForEach(hunks) { ForEach(h.lines) { lineRow } } } }` and each `lineRow` scans `drafts`.
- Impact: a journal with a few hundred actions, or a PR with a 2,000-line file, lays out all rows (and starts every thumbnail task) at once: scroll hitches and memory spikes on older iPhones.
- Fix: make the journal rows direct children of the `LazyVStack` (draw the card background per row) or use `List`; for diffs use a `LazyVStack` of lines and collapse large files by default.
- Confidence: high

#### [P3] Sheet chaining through fixed sleeps
- File: `apple/Apps/FondationMobile/Sources/MobileBotsList.swift:80`
- Evidence: `showNewBot = false; Task { try? await Task.sleep(for: .milliseconds(450)); MobileScreens.push(.bot(id: bot.id)) }`. Nine such delays in scope (MobileBotsList.swift:71, MobileBotPage.swift:272, MobilePRFiles.swift:163 and 313, MobilePRSheets.swift:234, MobileAutomations.swift:176, MobileMiscCommandPalette.swift:291 and 405, plus `asyncAfter` 0.45 s in MobileAttachmentTray.swift:1018 and 1064).
- Impact: on a slow device or with Reduce Motion the second presentation races the dismissal ("Attempt to present while a presentation is in progress"), so the push or sheet silently does not happen.
- Fix: use `.sheet(onDismiss:)` to trigger the next step, or drive both from one state enum.
- Confidence: high

#### [P3] Test hooks read from UserDefaults in production paths
- File: `apple/Apps/FondationMobile/Sources/MobilePRList.swift:166`
- Evidence: `if UserDefaults.standard.bool(forKey: "FONDATION_SAVED_VIEWS_FAIL") { alert = ... }`; also `FONDATION_INSPECTOR_THREAD` in `MobileScreensInspectorThread.init` (MobileScreensIPadInspectorThread.swift:22), `FONDATION_PALETTE_QUERY` (MobileMiscCommandPalette.swift:220), `FONDATION_HIDDEN_TABS_SEED` overwriting a real preference (MobileScreensA11yDump.swift:13, outside its `#if DEBUG`), `FONDATION_PR_TAB` (MobilePRDetail.swift:40). 29 such reads in scope; only `MobileScreensRenderFailures` is wrapped in `#if DEBUG`.
- Impact: dead branches in release, and a stale defaults key can change behavior for real users.
- Fix: route all of them through one `MobileTestHooks` type compiled only in DEBUG.
- Confidence: high

#### [P3] Bot logic duplicated between iOS and Mac instead of FondationKit
- File: `apple/Apps/FondationMobile/Sources/MobileBotSettingsTab.swift:554`
- Evidence: `MobileBotSettingsWriter` is a line-for-line copy of Mac `BotSettingsWriter` (FondationMac/Sources/BotSettingsTab.swift:488). Also duplicated: `targetSummary` (MobileBotJournalTab.swift:273 vs BotJournalTab.swift:242), `timeLabel` (264 vs 233), `scheduleSummary` (MobileBotSettingsTab.swift:504 vs BotSettingsTab.swift:427), `folderKey` (338 vs 259), `engineIsComplete` (MobileNewBotSheet.swift:135 vs NewBotSheet.swift:365).
- Impact: fixes to serialization of PATCHes or target formatting must be made twice; they already diverge (`folderKey` home defaults differ).
- Fix: move the writer and these pure formatters into FondationKit next to `BotSettingsPatch` and `BotStatusLine`, which already shows the pattern.
- Confidence: high

#### [P3] Duplicated helpers and dead branches inside the iOS bot screens
- File: `apple/Apps/FondationMobile/Sources/MobileBotPage.swift:142`
- Evidence: the compact back button in `regularBody.topBar` is unreachable (`body` routes compact to `MobileBotPhonePage`). `missing`, `conversation(_:)`, the `.task(id: botId)` bootstrap and `spareVoice` are copied between MobileBotPage.swift:337-410 and MobileBotPhone.swift:130-159; the `act(_:_:)` helper exists in MobileBotPage, MobileBotProfile and MobileBotScreenTab (plus `run` in MobileBotsList); `MobileBotRoundAvatar` repeats `MobileBotAvatar`'s emoji test. The iPad Settings tab persona has a Save button (MobileBotSettingsTab.swift:137) while the iPhone Edit page autosaves (MobileBotProfile.swift:410): two behaviors for one field.
- Impact: the two layouts drift (they already differ on persona saving and on status display).
- Fix: extract a `MobileBotChat` view and a `BotActions` helper; delete the dead compact branch; pick one persona save model.
- Confidence: high

#### [P3] Avatar "two characters or fewer is an emoji" heuristic
- File: `apple/Apps/FondationMobile/Sources/MobileBotsList.swift:545`
- Evidence: `if !emoji.isEmpty && emoji.count <= 2 { Text(emoji).font(.system(size: size * 0.8)) }` (same in MobileBotPhone.swift:198). The avatar field is free text.
- Impact: an avatar "QC" or "AI" renders as large plain text without the tinted disc, misaligned with other rows.
- Fix: test `unicodeScalars.first?.properties.isEmojiPresentation` (or `isEmoji` with a variation selector) before treating it as an emoji.
- Confidence: medium

#### [P3] App tile guess depends on dictionary order
- File: `apple/Apps/FondationMobile/Sources/MobileBotPhone.swift:369`
- Evidence: `for (id, k) in known where words.contains(k.0) { return ... }` iterates a `[String: ...]` dictionary.
- Impact: an action naming two apps ("Copy from Notes to Mail") shows a different tile from launch to launch.
- Fix: iterate the words in order and look each one up in a name-keyed dictionary.
- Confidence: high

#### [P3] AnyView used to pass views through closures
- File: `apple/Apps/FondationMobile/Sources/MobileMiscWorkflows.swift:404`
- Evidence: `let renderQuestion: (MobileWfQuestion) -> AnyView; let pause: AnyView?` and `AnyView(questionCard(run, q))` (580-581); `isImage ? AnyView(imageBody) : AnyView(documentBody)` (MobileAttachmentTray.swift:545); `images.reduce(AnyView(content)) {...}` (W4MobileScreensParity.swift:154); MobileWave19QuestionAttachments.swift:19. 8 uses in scope.
- Impact: loses structural identity and diffing for these subtrees (workflow timeline re-renders fully on every run update).
- Fix: generic `@ViewBuilder` parameters (`MobileWorkflowTimeline<Q: View, P: View>`), `if/else` in a `@ViewBuilder` for the tile.
- Confidence: high

#### [P3] Expensive work recomputed in `body`
- File: `apple/Apps/FondationMobile/Sources/MobilePRDetail.swift:447`
- Evidence: `allActivity` (timeline + threads with `meta?.comments.first {...}` per item) is rebuilt by `activityRows` and again by `hiddenCount` on each render; `MobileAutomations.date(_:)` creates a `DateFormatter()` per row (MobileAutomations.swift:431, used at 386) with a fixed `"EEE d MMM · HH:mm"` that ignores the user's locale and 12/24 h setting; `ISO8601DateFormatter()` per call (MobilePRReviewGuide.swift:103-104, MobileMiscIssues.swift:68).
- Impact: jank in long PR activity tabs and automation run lists; wrong date format for US users.
- Fix: compute rows once per data change (cache in state on load), use `Date.FormatStyle` (`.formatted(date:time:)`) or static formatters.
- Confidence: high

#### [P3] Deprecated `UIScreen.main`
- File: `apple/Apps/FondationMobile/Sources/MobileScreensIPad.swift:38`
- Evidence: `1 / UIScreen.main.scale` (also line 167, MobileScreensBrandMark.swift:243, MobileMiscWelcome.swift:53).
- Impact: wrong scale on an external display; deprecation warnings.
- Fix: `@Environment(\.displayScale)` or `.frame(height: 1).scaleEffect` hairline helpers.
- Confidence: high

#### [P3] Disabled buttons with empty actions used as info rows
- File: `apple/Apps/FondationMobile/Sources/MobilePRDetail.swift:618`
- Evidence: `Button {} label: { Label(busy ? "Deleting…" : "Reconnect to delete this branch.", ...) }.disabled(true)`; `tile("Pause", icon: "pause.fill", disabled: true) {}` (MobileBotProfile.swift:169) for stopped/unknown states.
- Impact: VoiceOver announces a dimmed button that does nothing; the Pause tile for a stopped bot gives no hint why.
- Fix: use a `Text`/`Label` row with a hint, or show the actual next action (Resume all).
- Confidence: high

#### [P3] Live Activity sync polls every second forever
- File: `apple/Apps/FondationMobile/Sources/MobileBotActivity.swift:53`
- Evidence: `task = Task { [weak self] in while !Task.isCancelled { self?.sync(store); try? await Task.sleep(for: .seconds(1)) } }` capturing `store` strongly, independent of scene phase.
- Impact: constant main-actor work while the app is foregrounded even with no bots; could be driven by changes to `store.bots` / `botLatestJournal`.
- Fix: observe the store (`withObservationTracking`) or poll only while a bot is `working`.
- Confidence: medium

#### [P3] PR review errors discard the provider message
- File: `apple/Apps/FondationMobile/Sources/MobilePRSheets.swift:405`
- Evidence: `catch { self.error = "The provider could not complete this action. Try again." }`; same in discussion `post()`/`act()` (582, 587) while other screens use `mobilePRErrorText(error)`.
- Impact: "Review cannot request changes on your own pull request" or a 422 validation reason is hidden behind a generic retry message.
- Fix: `self.error = mobilePRErrorText(error)`.
- Confidence: high

### Accessibility

#### [P2] Diff file controls have no accessible names
- File: `apple/Apps/FondationMobile/Sources/MobilePRFiles.swift:217`
- Evidence: collapse/expand `Button { ... } label: { Image(systemName: isCollapsed ? "chevron.right" : "chevron.down") }` has no `accessibilityLabel`, no frame (11 pt glyph).
- Impact: VoiceOver reads "Forward" / "Down" with no file context; hard to hit with a finger.
- Fix: `.accessibilityLabel(isCollapsed ? "Expand \(f.path)" : "Collapse \(f.path)")` and a 44 pt hit area.
- Confidence: high

#### [P3] Reduce Motion mostly ignored
- File: `apple/Apps/FondationMobile/Sources/MobileBotPhone.swift:46`
- Evidence: `.animation(.spring(response: 0.38, dampingFraction: 0.86), value: cards.map(\.id))` with a `.move(edge: .bottom)` transition; 70 `withAnimation`/`.animation(` uses in scope and 4 reads of `accessibilityReduceMotion` (MobileBotTodayTab and MobileScreensBrandMark only).
- Impact: sliding panels and spring transitions play regardless of the user's setting.
- Fix: a shared `Animation.fondation(reduceMotion:)` helper that returns `.easeOut(0.2)` / opacity when Reduce Motion is on.
- Confidence: high

### Cross-cutting patterns

- **Fixed font sizes**: 908 `.font(.system(size:` in the 68 files, 0 `relativeTo:` / `@ScaledMetric` / `dynamicTypeSize`. `MSType` exists and is used only by the settings-style pages (MobileNewBotSheet, MobileBotSettingsTab, the new Today tab). Dynamic Type is effectively unsupported in this slice.
- **Networking outside the store**: 54 `URLSession.shared` calls in scope (MobileMiscFiles, MobileScreensAddProject, MobileScreensThreadPullRequests, MobileParityW3, MobileScreensBrowser, PiP, Terminal, Review...). They skip the store's session, the local daemon token retry (`daemonData`), timeouts and environment switching guards. Several also ignore the HTTP status (MobileMiscCommandPalette.swift:304).
- **Accent contrast**: 28 `.foregroundStyle(.white)` in scope, at least 14 on `MStyle.primary` fills, versus 8 uses of `MStyle.onPrimary`.
- **Hardcoded colors**: 55 `FStyle.hex(0x...)` literals plus raw `Color(red:...)`, many for surfaces that the theme store should own.
- **Sleep-based sequencing**: 9 `Task.sleep(350 to 450 ms)` plus 11 `DispatchQueue.main.asyncAfter` to chain sheet dismissal and navigation.
- **Test hooks in release**: 29 `UserDefaults.standard.(bool|string)(forKey: "FONDATION_...")` reads in production code paths.
- **String-typed state**: PR state, review events, decisions and checks are compared as raw strings ("open", "OPEN", "APPROVED", "failure"); the "OPEN" bug above is a direct result.
- **Bot screens**: four copies of the `busy` + `Task` + `notices.error` helper, two copies of the chat/missing/bootstrap code (iPhone vs iPad), and a FondationKit-ready writer duplicated with the Mac. `respondApproval` returning `Void` breaks error handling in both the new approval panel and Today.
- **Tap targets**: many 22 to 32 pt controls (chips, chevrons, tabs, menus) without an enlarged `contentShape`.

### Strengths

- The redesigned bot chat delegates status text, approval queue and app names to FondationKit (`BotStatusLine`, `BotApprovalQueue`, `BotAppName`, `BotIssue`), so iPhone and Mac agree on wording.
- Careful concurrency in several places: `MobileBotSettingsWriter` serializes PATCHes and re-reads the bot to avoid stale bodies; the journal uses a generation counter to drop late pages; PR merge sends `expectedHeadSha`; MEMORY.md saves use `If-Match` with a clear conflict banner.
- Long-poll loops are bounded and cancel with `.task(id:)` (screen capture, PR head refresh, terminal status), and the screen poll stops in the background.
- Accessibility is generally considered: 295 `accessibilityLabel` uses, combined row elements, hints on destructive or non-obvious actions, adjustable actions on the iPad pane divider, VoiceOver announcements for notices.
- Good empty, loading and error states almost everywhere (bots list, Today, journal, PR list skeletons, terminal permission states), and destructive actions (Delete bot, Full access, Close PR, Delete branch) go through confirmations.
