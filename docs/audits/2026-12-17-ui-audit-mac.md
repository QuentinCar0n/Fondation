# Fondation Mac: UI audit (2026-12-17)

Static read-only audit of `apple/Apps/FondationMac/Sources` (159 files, about 68k lines), branch `feat/bots` at `b4ffbfa` plus uncommitted work. Every finding was checked against the source lines. Line numbers may drift by a few lines in files that were being edited during the audit (`FondationMacApp.swift`). No build, no runtime test: layout findings are from code, not screenshots.

Severity: **P0** crash, data loss or blocking. **P1** visible broken behavior. **P2** visible polish or inconsistency. **P3** code health.

## Summary

| Part | Scope | P0 | P1 | P2 | P3 | Total |
|---|---|---|---|---|---|---|
| 1 | Shell, sidebar, timeline, composer, panels, palette | 0 | 4 | 31 | 11 | 46 |
| 2 | Settings, account, usage, themes, connectors | 0 | 9 | 32 | 8 | 49 |
| 3 | Bots, pull requests, issues, automations, project sheets | 0 | 12 | 23 | 15 | 50 |
| **All** | | **0** | **25** | **86** | **34** | **145** |

## Fix first (top 10)

1. **Composer newline inserted at the end, not at the caret** (Shift+Return, and Return in "⌘ Enter" mode). `ComposerNewlineKey.swift:10`, `FondationMacApp.swift:2801`. Basic editing of a multi-line prompt is broken.
2. **Digits 1 to 9 are captured app-wide while a single-choice question is pending**, and auto-send an answer 200 ms later, even when typing in another field. `ComposerTimelineExtras.swift:2264`.
3. **Bot approval panel locks forever after a failed answer**, and **Today tab hides a card permanently after a failed Approve/Deny**. Root cause: `respondApproval` returns `Void` and swallows errors.
4. **Bot approval panel: Return approves and Escape declines with no focus requirement**, and the Today tab skips the helper-input guard. Risk of an accidental approval.
5. **Commit & push reports success when the push failed** (`gitPush` swallows errors).
6. **Dead shortcuts**: the key router consumes ⌘⌥B, ⌘⌥A and ⇧⌘E before the views that also declare them.
7. **About 110 settings keys have no reader** (Appearance "Text size", worktree location, branch prefix...). Three settings read a different key than they write (Thread details, Labs "Suggest next prompt", Default merge method), three diff settings disagree on the default.
8. **Automation settings: toggling "On" discards unsaved edits.**
9. **PR page**: Escape navigates back while typing a comment, commit-scope switches race and can show the wrong diff, long diff lines truncate with no horizontal scroll.
10. **Publish dialog ignores the Protocol (SSH/HTTPS) picker**; Add project palette advertises ↑↓ and Backspace that do nothing.

## Fix status (2026-12-18)

All ten top items are fixed: f9233c0 (1, 2, 3, 4b, 5, 8, 9a, 9b, 10b), then:

- 4a: 0fe9064. Go needs Command-Return; Go and Not now answer only a card on screen for 0.8 s.
- 6: e5719ad. Browser opens with Option-Command-R and Subagents with Option-Command-G (the catalog keeps Option-Command-B and A); Shift-Command-E and Shift-Command-M open the model picker through the router.
- 7: 39f494c (Thread details, Suggest next prompt and Default merge method share their consumer's key; diff and word wrap defaults come from FondationKit `SharedPrefs`), then df16208 (that commit also carries this work: terminal close confirmation and the Add project base folder are wired, readerless rows are hidden with `.unwiredSetting(_:)`, and `SettingsKeyReaderTests` lists every remaining key without a reader with its reason).
- 9c: a2f28d9. With Wrap off each hunk scrolls sideways.
- 10a: a39c4a3. The daemon writes the remote URL in the chosen protocol.
- Also fixed: worktree command approval continuation and Guest links switch (b47de35).

Still open: Preview tunnel (Sharing & access page, left to the pairing work), browser profiles' "Set as default" (stored only), and the hidden rows, each waiting for its feature.

## Systemic issues (all parts)

- **No design tokens in practice.** About 880 `.font(.system(size:))` with 20+ distinct sizes (8.5, 9.5, 10.5...), 11+ corner radius values, about 150 `FStyle.hex(0x...)` literals, three different error reds. `FMetrics` and `SFont.ui` exist but are mostly bypassed (72 `.padding(.horizontal, 16)` vs 7 `FMetrics.hPadding`).
- **Fire-and-forget `Task {}` with `try?`**: failures never reach the UI. Root cause of the stuck approval panel, false push success, toggles that do not revert.
- **Two keyboard systems** (`ShellKeyRouter` catalog plus 45 hard-coded `.keyboardShortcut` plus 3 local monitors) with collisions and bare-letter shortcuts.
- **Hover-only affordances and `onTapGesture` used as buttons**: not reachable by keyboard or VoiceOver.
- **Custom popovers and dialogs** re-implementing dismissal and focus (`fPopover` 16 sites, hidden `Button("")` for Escape).
- **Timing hacks**: 21 `asyncAfter` for focus and layout sequencing.
- **Duplication**: 5 settings row primitives, 3 sidebar row copies, about 6 bot helpers copied byte for byte between Mac and iOS instead of FondationKit.
- **Test hooks in production views**: dozens of `FONDATION_*` environment reads in view bodies.

Detailed findings follow, by part. Each part ends with its own cross-cutting patterns and strengths.

---

## Part 1: shell, sidebar, timeline, composer

Scope: `apple/Apps/FondationMac/Sources/` (FondationMacApp, Shell*, MacChrome, Timeline*, Composer*, Sidebar*, Palette, Toasts, Welcome, FirstRunGate, Panel*, W4Panels*, ActivityPages, ActivityListChrome, MacAttachmentTray, SubagentsPanel, ServerBrowserPanel, ThreadLinkBadge, ThreadNotifier, ThreadDrafts, ExpandableErrorText, ModelPickerMinimal, W4ShellConnectOnboarding). About 29.5k lines. Static read only.

Note: the working tree is being edited while this audit ran; line numbers in `FondationMacApp.swift` were re-checked at the end but can drift by a few lines.

---

### Bug

#### [P1] Shift+Return (and Return in "⌘ Enter to send" mode) appends the newline at the end of the text, not at the caret
- File: `apple/Apps/FondationMac/Sources/ComposerNewlineKey.swift:10`, `apple/Apps/FondationMac/Sources/FondationMacApp.swift:2801`
- Evidence: `text.wrappedValue += "\n"` and `if sendShortcut == "cmdEnter" { promptText += "\n" } else { submitPrompt() }`
- Impact: editing the middle of a multi-line prompt and pressing Shift+Return (or Return in cmdEnter mode) puts the line break at the very end; the caret jumps, the text is mangled. Basic text editing in the main composer is broken.
- Fix: let the field editor insert the newline (`NSTextView.insertNewlineIgnoringFieldEditor(_:)` on the current first responder) or move the composer to an `NSTextView`-backed representable that handles `insertNewline:` itself. Never rebuild the string by appending.
- Confidence: high

#### [P1] Digits 1 to 9 are swallowed app-wide while a single-choice question is pending, and auto-send an answer
- File: `apple/Apps/FondationMac/Sources/ComposerTimelineExtras.swift:2264`
- Evidence: the local `keyDown` monitor checks only `mods.isEmpty`, `(1...9).contains(n)`, `attachedSheet == nil`; for single-choice questions it never checks the first responder, then `choose(opts[n - 1])` sends the answer 200 ms later.
- Impact: typing a free-form answer in the composer ("use 2 workers"), the sidebar search, the rename field or the palette answers the agent's question with option N and eats the digit.
- Fix: return the event untouched when the first responder is an editable `NSTextView`/`NSTextField` (same `composerEmpty` test already used for arrows), or only accept digits when the drawer has focus.
- Confidence: high

#### [P1] Global shortcut collisions: the router consumes ⌘⌥B, ⌘⌥A and ⇧⌘E before the views that also bind them
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:3085` (hidden ⌘⌥ + first letter buttons), `apple/Apps/FondationMac/Sources/ComposerControls.swift:406`, `apple/Apps/FondationMac/Sources/SettingsPrefs.swift:240,270,312`
- Evidence: hidden buttons bind ⌘⌥B (Browser, key "browser") and ⌘⌥A (Subagents, key "agents"); the catalog binds `rightPanel.toggle` = `alt+cmd+b`, `theme.select` = `alt+cmd+a`, `composer.effort` = `shift+cmd+e`. `ShellKeyRouter` is a local `keyDown` monitor that returns `nil` when `shellCommand` handles the id, so the SwiftUI shortcuts never fire. `ModelPickerButton` binds ⇧⌘E to open the picker, but the router's `case "composer.effort"` (line 3948) cycles effort and shows a toast instead.
- Impact: "Open Browser" and "Open Subagents" shortcuts are dead; ⇧⌘E silently changes the effort level instead of opening the picker its comment promises.
- Fix: route surface opening through the catalog (`rightPanel.open.<key>` commands) and remove the hidden buttons; pick one meaning for ⇧⌘E. Add a unit test that no catalog default collides with a hard-coded `.keyboardShortcut`.
- Confidence: high

#### [P2] Keybinding catalog exposes commands that are never implemented
- File: `apple/Apps/FondationMac/Sources/SettingsPrefs.swift:269-279`, `apple/Apps/FondationMac/Sources/FondationMacApp.swift:3840-3980` (`shellCommand`)
- Evidence: `composer.sendAndNextThread`, `composer.sendAndNewThread`, `composer.sendBackground`, `composer.sendAlternate`, `composer.dictation`, `composer.stash` appear only in `SettingsPrefs.swift` (grep finds no handler). `shellCommand` falls to `default: return false`.
- Impact: users can rebind these in Settings > Keybindings and nothing happens; the real actions stay on hard-coded `.keyboardShortcut(.return, .command)` / `("d", [.command, .shift])` (FondationMacApp.swift:2861) and ignore the user's binding.
- Fix: implement the ids in `shellCommand` and drop the hard-coded shortcuts, or hide unimplemented ids from the Keybindings page.
- Confidence: high

#### [P2] `composerFocus` is true for any text field, so composer-only bindings fire in search and rename fields
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:3775`, handler at `:3890`
- Evidence: `"composerFocus": editable && !terminal` where `editable` is any editable `NSTextView` or `NSTextField`.
- Impact: ⌥↑ (`thread.editQueuedMessage`, when `composerFocus`) in the sidebar search or thread rename field loads the last queued message into the composer; other `composerFocus` clauses misfire the same way.
- Fix: identify the composer field (accessibility label prefix "Message", or a tag set via an introspection hook) and set `composerFocus` only for it.
- Confidence: high

#### [P2] Right-click menu provider is left armed with a stale thread
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:2049`, `apple/Apps/FondationMac/Sources/ShellMenu.swift:268-281`
- Evidence: `.onHover { inside in ShellRightClick.shared.provider = inside ? { threadSMItems(t) } : nil }`; the global `rightMouseDown` monitor pops that menu and returns `nil` whenever `provider` is set.
- Impact: if the title view disappears while hovered (thread switch by shortcut, page change, rename starts), `onHover(false)` never runs; every later right-click anywhere in the window shows the old thread's menu and swallows native context menus (text fields, timeline).
- Fix: clear `provider` in `.onDisappear` and on `selectedThreadId` change, and make the monitor check that the click location is inside the stored title frame.
- Confidence: medium (depends on SwiftUI not sending a final hover-exit on removal, which it typically does not)

#### [P2] Pending-question key monitor is never reinstalled when the question changes
- File: `apple/Apps/FondationMac/Sources/ComposerTimelineExtras.swift:2060-2062`, `:2244-2248`
- Evidence: `.onAppear { model.sync(item); installKeys() }`, `.onChange(of: item.kind.requestId) { _, _ in model.sync(item) }`; `installKeys` captures `opts`, `multiQs` and `self.item` once and is guarded by `keyMonitor == nil`.
- Impact: when a second question replaces the first in the same panel instance, digits use the old options and old `requestId`; `choose` then fails its `model.requestId == rid` guard and nothing is sent (or the wrong option set is toggled).
- Fix: in the `onChange` call `removeKeys(); installKeys()`, or read options from `PendingQuestionModel` inside the monitor instead of capturing.
- Confidence: medium

#### [P2] Hover card timer reads a stale `suppressed` value
- File: `apple/Apps/FondationMac/Sources/ShellViews.swift:930-938`
- Evidence: `DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { if hovered == id && !suppressed { card = id } }`; `suppressed` is a `let` captured at hover time.
- Impact: start a drag or an inline rename within 0.8 s of hovering and the hover popover still opens over the row.
- Fix: use `.task(id: hovered)` with `Task.sleep`, re-reading current state after the sleep, or pass `suppressed` as a closure.
- Confidence: high

#### [P2] Attachment upload reads whole files on the main actor and delivers results to whichever composer is current
- File: `apple/Apps/FondationMac/Sources/TimelineThreadHeader.swift:251`, `:107`, `:206-219`
- Evidence: `AttachmentUploads` is `@MainActor`; `guard let data = try? Data(contentsOf: entry.url)`; `.onAppear { AttachmentUploads.shared.onAttached = onAttached }` sets a global callback; `upload` returns all refs only after the whole loop.
- Impact: attaching a large video or PDF freezes the UI during the read. Switching thread during a multi-file upload puts the files into the new thread's draft.
- Fix: read with `Task.detached` or stream the file; tag each upload with the thread id at start and route the result to that thread's draft (`ThreadDraftStore`).
- Confidence: high (main-thread read), medium (wrong thread)

#### [P2] Agent browser watcher keeps polling the old daemon URL forever after a relaunch on a new port
- File: `apple/Apps/FondationMac/Sources/ServerBrowserPanel.swift:195-200`, `apple/Packages/FondationKit/Sources/FondationKit/LongPoll.swift:42-52`
- Evidence: the loop rebuilds `watch` only when `next()` returns, but `LongPoll.next()` retries failures in its own `while !Task.isCancelled` loop and only returns on success or cancel.
- Impact: after `supervisor.onDaemonRelaunched` moves the store to a new port, pages opened by agents no longer pop the Browser panel until the app restarts.
- Fix: restart the task on `store.baseURL` change (observe it, cancel and recreate), or give `next()` a way to return on repeated failure.
- Confidence: medium

#### [P2] Palette search: one unstructured Task per keystroke, no debounce, results can arrive out of order
- File: `apple/Apps/FondationMac/Sources/Palette.swift:119`
- Evidence: `Task { await onQuery(v); if query == v { searchingMessages = false } }` inside `onChange(of: query)`; `onQuery` calls `store.search(q)`, which writes shared results.
- Impact: fast typing fires N parallel searches; a slow early query can overwrite results for the final query. Extra load on the daemon.
- Fix: use `.task(id: query)` with a 150 to 250 ms sleep before the call (auto-cancels), and have `store.search` drop stale responses.
- Confidence: high

#### [P2] Synchronous directory listing inside view body
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:3541` (palette root), `apple/Apps/FondationMac/Sources/AddProjectSheet.swift:272`, `apple/Apps/FondationMac/Sources/Palette.swift:279-291`
- Evidence: `PaletteDirectories.list(query)` runs `contentsOfDirectory` plus one `fileExists` per entry; it is reached from `sections`, which `CommandPaletteView.body` recomputes on every render, including each hover (`onHover { highlight = idx }`).
- Impact: typing `~/` in ⌘K or Add Project does file I/O on the main thread on every mouse move; slow or network volumes stall the UI.
- Fix: compute the listing in `.task(id: query)` into `@State`, off the main actor.
- Confidence: high

#### [P2] Keybinding JSON is decoded on every key press and many times per render
- File: `apple/Apps/FondationMac/Sources/ShellCommands.swift:121-129`, `:180`, `apple/Apps/FondationMac/Sources/FondationMacApp.swift:3491`, `apple/Apps/FondationMac/Sources/SettingsPrefs.swift:377`
- Evidence: `command(for:)` calls `KeybindingCatalog.load()` (UserDefaults read + `JSONDecoder` + `migrate`) for every `keyDown` the local monitor sees, including plain letters typed in the composer; `shortcutGlyph` (20 call sites) and the menu `glyph()` do the same per item.
- Impact: extra work on every keystroke and every root-body evaluation; noticeable typing latency on long sessions.
- Fix: cache the decoded catalog in a static, invalidated when `Pref.keybindings` changes; short-circuit events without ⌘/⌃/⌥ that cannot match any binding.
- Confidence: high

#### [P2] Device tab rename can commit twice, and Escape may still commit
- File: `apple/Apps/FondationMac/Sources/PanelTabStrip.swift:108-110`
- Evidence: `.onSubmit { onCommit(text) }`, `.onExitCommand { onCommit(nil) }`, `.onChange(of: focused) { _, f in if !f { onCommit(text) } }`
- Impact: Return commits, then focus loss commits again; Escape cancels, then the focus change commits the edited text, defeating cancel.
- Fix: keep a `done` flag set by the first of submit/exit, and ignore the focus-loss path once set.
- Confidence: medium

#### [P2] Tab scroller arrows use their own counter, not the real scroll position
- File: `apple/Apps/FondationMac/Sources/PanelTabStrip.swift:169`
- Evidence: `scrollTarget = max(0, scrollTarget + dir)`; no upper clamp, and not updated by `proxy.scrollTo(activeId)` or trackpad scrolling.
- Impact: after any manual scroll or tab activation, the arrows jump to the wrong tab or do nothing for several clicks (counter past the last index).
- Fix: derive the target from `offset` and the known tab frames, or clamp to `0..<tabCount` and resync `scrollTarget` from `activeId`.
- Confidence: high

#### [P2] Global shortcuts stay live behind the ⌘K palette, file picker and other overlays
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:3787`
- Evidence: `keyRouter.suspended = { showSettings || showAddProject || showWelcome }`; `showSearchSheet`, `showFilePicker`, `showProjectSearch`, `page == .usage`, group/snooze dialogs are not included although the comment says the palette and file picker handle their own keyboard.
- Impact: with the palette open, ⌘N, ⌘B, ⌘[ and others act on the window behind it.
- Fix: include every modal overlay flag in `suspended` (better: a single `activeModal` enum).
- Confidence: medium

---

### UI malfunction

#### [P1] Usage page single-letter shortcuts eat typing in its own text fields
- File: `apple/Apps/FondationMac/Sources/ActivityPages.swift:2276-2278`, `:2157`; fields in `apple/Apps/FondationMac/Sources/UsageExtras.swift:400-418`
- Evidence: `.keyboardShortcut("c", modifiers: [])`, `"t"`, `"l"` attached in `.background { shortcuts }` of the Usage modal, which also hosts `UsagePricesDialog` ("Model ID", "Optional", rate fields).
- Impact: typing "claude" in "Model ID" switches tabs on "c" and "l" and drops those letters (SwiftUI modifier-less shortcuts take precedence over the field editor on macOS).
- Fix: remove the shortcuts while `pricesOpen || modelDialog != nil`, or handle them with `.onKeyPress` on the page container that only fires when no text field is focused.
- Confidence: medium

#### [P2] Menu entries and rows with empty actions
- File: `apple/Apps/FondationMac/Sources/ActivityPages.swift:1770-1771`, `:2250-2252`; `apple/Apps/FondationMac/Sources/PanelExtras.swift:534`
- Evidence: Issues "Tracker" menu: `AUMenuItem(id: "t.github", ..., selected: false, action: {})`; Usage env menu `"env.local"` `action: {}`; "Side chats" `EnvCardRow(...) action: {}` (a `Button` with hover style).
- Impact: clickable-looking items that close the menu and do nothing; "GitHub" can never be selected.
- Fix: implement or remove; render the Side chats header as a non-interactive `EnvSectionHeader`.
- Confidence: high

#### [P2] App menu items are never disabled and render shortcuts as title text
- File: `apple/Apps/FondationMac/Sources/ShellCommands.swift:186-243`
- Evidence: `Button("Pin / Unpin" + glyph("thread.pin")) { post("thread.pin") }` and no `.disabled(...)` anywhere in `FondationCommands`.
- Impact: Thread > Archive, Stop, Rename, Find are enabled with no thread and silently do nothing. Shortcuts appear as "Pin / Unpin  ⇧⌘P" in the title, not in the right-aligned key column; VoiceOver reads the glyphs; the text does not refresh after rebinding until SwiftUI rebuilds `Commands`.
- Fix: expose selection state via `@FocusedValue`/`focusedSceneValue` and disable items; set `.keyboardShortcut` from the catalog (non-consuming, the router stays the source of truth) or at least render via `NSMenuItem.keyEquivalent`.
- Confidence: high

#### [P2] Pop-out "Surface" window is half wired
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:197-238` (`:234`, `:223`)
- Evidence: `SubagentsPanelView(store: store, subagents: SubagentsPanelView.testSubagents, onOpenInMainView: { _ in }, onClose: {})`; `testSubagents` is empty unless `FONDATION_SUBAGENTS_TEST=1`. The PR surface posts a French prompt `"Résoudre l'issue #..."`. No `.preferredColorScheme` / `.tint` like the main window.
- Impact: "Open in separate window" on Subagents always shows "No agents yet", with dead "Open in main view" and "Close" buttons; the app theme override (light/dark setting) is ignored in that window; an English UI sends a French prompt.
- Fix: pass the real child threads and real callbacks; apply the same scheme/tint modifiers; localize the prompt.
- Confidence: high

#### [P2] Welcome overlay cannot be dismissed except by "Start"
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:598-603`, `apple/Apps/FondationMac/Sources/WelcomeView.swift:707-723`
- Evidence: the overlay is shown by Go > Welcome (`case "welcome": showWelcome = true`); `WelcomeView` has no close button, no `.cancelAction`, and the key router is suspended while it shows. Its only exit is `start()`, which imports any checked projects.
- Impact: a user who opens Welcome to look at it must run "Start" (possibly importing projects) to get back to the app.
- Fix: add a close button and Escape when onboarding is already completed.
- Confidence: high

#### [P2] Sidebar inline rename never ends on focus loss
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:1584-1590`
- Evidence: the sidebar `TextField("Thread title", ...)` has only `.onSubmit` and `.onExitCommand`; the header rename at `:2017` commits on blur via `onChange(of: renameFocused)`, guarded by `headerRenaming`.
- Impact: click elsewhere and the row stays in edit mode indefinitely; inconsistent with the header rename.
- Fix: add the same blur commit for `renamingThreadId`; split the shared `renameFocused`/`renameText` state between the two editors.
- Confidence: high

#### [P2] Sidebar row single click waits for the double-click timeout
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:1669-1670`; same idea in `ShellMenu.swift:253-262` (`ShellClickTimer`)
- Evidence: `.onTapGesture(count: 2) { startRename(thread) }` followed by `.onTapGesture { rowClick(thread) }`.
- Impact: every thread selection lags by the system double-click interval (about 0.3 to 0.5 s); the title-bar menu likewise opens late.
- Fix: select on the first click immediately (`.simultaneousGesture`) and treat the second as rename, or move rename to the context menu / Return key.
- Confidence: high

#### [P2] Subagents panel: invisible hit targets, no keyboard path, no loading or error state
- File: `apple/Apps/FondationMac/Sources/SubagentsPanel.swift:249`, `:190-195`
- Evidence: `.opacity(visible ? 1 : 0)` on action buttons that stay hit-testable; `load` does one raw `URLSession` fetch with `try?`, sets `page` once, no spinner, no error, no refresh while the subagent runs.
- Impact: clicking the empty right edge of a row triggers "Open in main view" or "Stop subagent" invisibly; the detail view stays blank on failure and frozen for running subagents.
- Fix: `.allowsHitTesting(visible)` plus keyboard focus reveal; reuse the store's timeline loading (live updates) with loading/error UI.
- Confidence: high

#### [P2] Browser address bar promises search but builds invalid URLs
- File: `apple/Apps/FondationMac/Sources/ServerBrowserPanel.swift:109`
- Evidence: placeholder "Search or enter URL"; `navigate(raw.contains("://") ? raw : "https://" + raw)`.
- Impact: typing `swiftui focus bug` navigates to `https://swiftui focus bug`.
- Fix: if the input has spaces or no dot, build a search URL; otherwise prefix the scheme.
- Confidence: high

#### [P2] Toasts disappear under the pointer and persistent toasts can be evicted
- File: `apple/Apps/FondationMac/Sources/Toasts.swift:58`, `:63-71`
- Evidence: fixed `asyncAfter(deadline: .now() + d)` dismissal with no hover pause; `if toasts.count > 4 { toasts.removeFirst(...) }` drops the oldest even when `duration == nil`.
- Impact: toasts with action buttons (Undo, Open file) vanish while the user reaches for them; "Invalid keybindings configuration" or "Some requests are slow" silently disappear when four other toasts arrive.
- Fix: pause timers on hover; evict only timed toasts first.
- Confidence: high

#### [P2] Quit from the menu with the mouse requires two clicks
- File: `apple/Apps/FondationMac/Sources/ShellCommands.swift:199`, `apple/Apps/FondationMac/Sources/Toasts.swift:205-226`
- Evidence: the "Quit Fondation" menu item calls `QuitGuard.shared.request()`, which only arms and shows "Hold ⌘Q or press twice to quit" on the first call.
- Impact: clicking Fondation > Quit does nothing visible except a hint about ⌘Q.
- Fix: apply the guard only when `NSApp.currentEvent?.type == .keyDown`.
- Confidence: medium

#### [P3] First-run gate blames "saved settings" for any connection error
- File: `apple/Apps/FondationMac/Sources/FirstRunGate.swift:22-24`
- Evidence: any non-nil `store.lastError` shows "Your saved settings could not be loaded."
- Impact: a daemon that is down or unreachable is reported as a settings problem.
- Fix: map error kinds (unreachable, auth, decode) to distinct messages.
- Confidence: medium

---

### Layout

#### [P2] Traffic-light clearance is three different magic numbers
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:798`, `:1953`, `:1970`
- Evidence: `Spacer().frame(width: 82)` (sidebar), `74` (activity page header), `76` (chat header); `TrafficLights` uses `firstCenterX = 26`.
- Impact: the sidebar toggle shifts by 2 to 8 pt between chat and PR/Issues pages; in full screen (lights hidden, `layout` returns early) an empty 74 to 82 pt gap remains.
- Fix: one constant derived from `TrafficLights` (for example `TrafficLights.reservedWidth`), set to 0 when `styleMask.contains(.fullScreen)`.
- Confidence: high

#### [P2] Header thread title never truncates
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:2043-2044`
- Evidence: `Text(t.title)...lineLimit(1)` then `.fixedSize()`.
- Impact: long titles push the badge, merge button, details and right-panel toggles off the header or compress the breadcrumb; `lineLimit(1)` never applies.
- Fix: drop `fixedSize()`, add `.truncationMode(.tail)` and `layoutPriority` below the trailing controls.
- Confidence: high

#### [P2] Fixed 539 pt right panel squeezes the chat column at the minimum window size
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:449`, `:139`, `:451`
- Evidence: `rightWidth: CGFloat = 539`, window `minWidth: 1120`, sidebar width up to 420.
- Impact: 1120 - 420 - 539 - 2 = 159 pt for timeline and composer; with the default 255 pt sidebar, 324 pt. The panel is not resizable.
- Fix: make the panel resizable like the sidebar (stored width with min/max), and collapse it or the sidebar when the chat column falls under about 480 pt.
- Confidence: high

#### [P2] Inconsistent modal scrims and palette radii
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:513,530` (0.8), `:542,565,3627` (0.64); `apple/Apps/FondationMac/Sources/WelcomeView.swift:126` (0.78); `apple/Apps/FondationMac/Sources/ActivityPages.swift:2641,2649` (0.45); `apple/Apps/FondationMac/Sources/Palette.swift:162` (radius 16) vs `apple/Apps/FondationMac/Sources/ShellNoProject.swift:167` (12, documented as "Ligne de la palette")
- Evidence: five scrim opacities for the same "centered dialog" pattern; palette-family panels use 16, 12 and 8 pt corners.
- Impact: dialogs feel unrelated; dimming jumps when one dialog opens another (Usage to Prices).
- Fix: `FStyle.scrim` and `FStyle.radius.dialog/popover/row` tokens; one `CenteredDialog` container.
- Confidence: high

#### [P2] Hard-coded shortcut hints, some wrong
- File: `apple/Apps/FondationMac/Sources/MacChrome.swift:1430`, `:94-98`; `apple/Apps/FondationMac/Sources/FondationMacApp.swift:799`, `:2060`, `:3099-3100`
- Evidence: project pin button `.help("\(pinned ? "Unpin" : "Pin") \(title) (⇧⌘P)")` but ⇧⌘P is `thread.pin`; the right-panel button shows "(⌘⌥B)" while also binding `.keyboardShortcut("\\", modifiers: .command)`; "Toggle sidebar (⌘B)", "(⌘⇧B)" ignore Settings > Keybindings, while other spots use `shortcutGlyph(...)`.
- Impact: tooltips advertise shortcuts that do something else or that the user has rebound.
- Fix: build every hint with `shortcutGlyph(id)`; remove the undocumented ⌘\ binding or add it to the catalog.
- Confidence: high

#### [P3] In-window popovers and AU menus are not clamped to the window
- File: `apple/Apps/FondationMac/Sources/MacChrome.swift:686`, `apple/Apps/FondationMac/Sources/ActivityPages.swift:458-459`
- Evidence: `.position(pt)` from the anchor with no bounds check; AU menus use alignment guides from the anchor; submenus always open to the right (`offset(x: g.size.width - 5, ...)`).
- Impact: popovers anchored near the right or bottom edge (narrow window, maximized right panel) are cut off.
- Fix: clamp `pt` against `geo.size` minus the measured content size; flip submenus when they overflow.
- Confidence: medium

---

### Accessibility

#### [P2] Custom AU menus are mouse-only
- File: `apple/Apps/FondationMac/Sources/ActivityPages.swift:563-570`
- Evidence: rows are `HStack` plus `.onTapGesture`; no `Button`, no `.isButton` trait, no arrow-key navigation, submenus open on hover only.
- Impact: PR/Issues/Usage sort, filter, view and provider menus are unreachable with the keyboard and VoiceOver.
- Fix: rows as `Button`s with `.accessibilityAddTraits(.isSelected)`; reuse `PaletteKeys` for arrows/Return; open submenus with → / Return.
- Confidence: high

#### [P2] Project scope rows and their hover actions are inaccessible
- File: `apple/Apps/FondationMac/Sources/MacChrome.swift:1404-1438`
- Evidence: `ScopeRow` is `.onTapGesture(perform: action)`; gear and pin buttons appear only `if hover` and have `.help` but no `.accessibilityLabel`.
- Impact: keyboard users cannot pick a scope, pin a project or open its settings; VoiceOver reads "gearshape" / "pin".
- Fix: make the row a `Button`; always render the actions (opacity 0 with `.accessibilityHidden(false)`) or add `.accessibilityActions`.
- Confidence: high

#### [P2] `ChromeIcon` has no label; header sidebar toggles are unlabeled
- File: `apple/Apps/FondationMac/Sources/MacChrome.swift:27-45`; uses at `apple/Apps/FondationMac/Sources/FondationMacApp.swift:1954`, `:1971`
- Evidence: `ChromeIcon` builds `Image(systemName:)` in a plain `Button` without `.help`/`.accessibilityLabel`; the header uses `ChromeIcon(symbol: "sidebar.left", size: 13) { showSidebar.toggle() }` with neither.
- Impact: no tooltip; VoiceOver announces the symbol name.
- Fix: give `ChromeIcon` a required `label` used for both `.help` and `.accessibilityLabel` (as `FIconButton` does), or replace it with `FIconButton`.
- Confidence: high

#### [P3] Thread title button hides the title from VoiceOver
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:2041-2050`
- Evidence: the title `Button` has `.accessibilityLabel("More thread actions")`.
- Impact: VoiceOver users never hear which thread is open from the header.
- Fix: label = title, `.accessibilityHint("Shows thread actions")`.
- Confidence: high

#### [P3] Toasts are not announced
- File: `apple/Apps/FondationMac/Sources/Toasts.swift:42-60`
- Evidence: `show(...)` appends to the array only; no `AccessibilityNotification.Announcement` / `NSAccessibility.post`.
- Impact: errors such as "Could not copy" are silent for VoiceOver users.
- Fix: post an announcement with title and description on insert (priority high for `.error`).
- Confidence: medium

---

### Bad practice

#### [P3] 4,264-line root view with 113 `@State`
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:248-4506`
- Evidence: `FondationMacRootView` holds 113 `@State`/`@AppStorage`, 4+ sheets, 2 alerts, 9 overlays, the command router, palette builders and sidebar rows. Isolation helpers (`IsolatedSubtree`, `ComposerDraftModel`) exist to work around invalidation of this body.
- Impact: any state change re-evaluates a huge body; ordering bugs between overlays (Settings, Usage, palette, Add Project, Welcome all independent flags that can stack); very hard to review.
- Fix: extract `SidebarColumn`, `ChatColumn`, `RightPanel`, `ShellModals` (one `enum ActiveModal`), and a `ShellCommandHandler` object.
- Confidence: high

#### [P3] `asyncAfter` focus and layout hacks
- File: `apple/Apps/FondationMac/Sources/Palette.swift:173-174`, `:360`, `:461`; `apple/Apps/FondationMac/Sources/ShellNoProject.swift:175-176`; `apple/Apps/FondationMac/Sources/FondationMacApp.swift:1918` (21 `asyncAfter` in scope)
- Evidence: `DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil); focused = true }` then `asyncAfter(0.35) { focused = true }` a second time.
- Impact: timing-dependent focus (fails on slow frames, steals focus if the user already clicked elsewhere).
- Fix: `.defaultFocus` / `.focused` with `.onAppear` once; resign the composer explicitly through a focus coordinator.
- Confidence: high

#### [P3] Timers created in `body`; sidebar list rebuilt every 5 s forever
- File: `apple/Apps/FondationMac/Sources/SidebarIsolation.swift:112`, `apple/Apps/FondationMac/Sources/ShellViews.swift:824`
- Evidence: `.onReceive(Timer.publish(every: 5, ...).autoconnect()) { clock.now = $0 }` always on, even with no snoozed threads and the app in background.
- Impact: every 5 s every sidebar row (AnyView-wrapped, each doing `activeThreads.reduce` and `projects.first`) re-evaluates; wasted energy.
- Fix: `.task` loop that only ticks while a snoozed/woke deadline exists, sleeping until the next deadline, paused when `!NSApp.isActive`.
- Confidence: high

#### [P3] Parallel color-token systems and raw hex
- File: `apple/Apps/FondationMac/Sources/ActivityPages.swift:19-23` (`AU`), `apple/Apps/FondationMac/Sources/ComposerTriggers.swift:617-619`, `PaletteColor`, `OnbColor`; 69 `FStyle.hex(0x...)` literals in scope
- Evidence: `AU.controlBg`, `AU.hairline`, `PaletteColor.panel`, `OnbColor.muted` duplicate `FStyle.*` roles with their own `Color.white/black.opacity(...)` values; dead ternaries `.padding(.leading, item.glyphSize > 14 ? 6 : 6)` (ActivityPages.swift:530-531, 539).
- Impact: theme changes (custom themes, accent palettes) do not reach these surfaces; light/dark drift between pages.
- Fix: fold into `FStyle` semantic tokens; delete the dead ternaries.
- Confidence: high

#### [P3] Uncached SVG parsing in view bodies
- File: `apple/Apps/FondationMac/Sources/MacChrome.swift:771`, `:786-788`
- Evidence: `SVGPathParser.parse(...)` called inside `GeometryReader` bodies, while `FIcons.path` caches.
- Impact: re-parsing on every redraw of the VS Code and Finder logos.
- Fix: `static let` paths like `mask` at line 759.
- Confidence: medium

#### [P3] Hard-coded fallback model label
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:2771`
- Evidence: `return "Opus 5.5 Medium"`
- Impact: stale label shown whenever providers are not loaded, regardless of the real default.
- Fix: return an empty or "Choose model" placeholder.
- Confidence: high

#### [P3] Settings scene unreachable
- File: `apple/Apps/FondationMac/Sources/FondationMacApp.swift:240-242`, `apple/Apps/FondationMac/Sources/ShellCommands.swift:194-196`
- Evidence: `Settings { FondationSettingsView(store: store) }` while `CommandGroup(replacing: .appSettings)` routes ⌘, to the in-window overlay.
- Impact: dead scene that still costs a scene graph and can confuse `openSettings` callers (`BotTodayTab.swift:74`).
- Fix: remove the scene or make it the single settings path.
- Confidence: medium

---

### Cross-cutting patterns

- **Two keyboard systems fight.** `ShellKeyRouter` (catalog-driven local monitor, consumes events) plus 45 hard-coded `.keyboardShortcut` calls in scope plus 3 more local `keyDown` monitors (`PaletteKeys`, the question drawer, `QuitGuard`). Result: dead shortcuts (⌘⌥B, ⌘⌥A, ⇧⌘E), unimplemented catalog ids, bare-letter shortcuts eating text. One registry with collision tests would fix the whole class.
- **Hover-only affordances.** 52 `.onHover` in scope; row actions (sidebar Snooze/Settle/Archive, subagents, scope rows) appear only on hover, several with opacity 0 hit targets. 23 `.onTapGesture` used as buttons (FondationMacApp 12, ActivityPages 6, MacChrome 3, WelcomeView 3, ComposerTimelineExtras 1), not keyboard or VoiceOver reachable.
- **Custom chrome instead of system controls.** In-window popovers (`fPopover`, 16 call sites), AU menus, palette, dialogs as overlays with `Color.black.opacity(0.001)` tap catchers and hidden `Button("")` for Escape (6 instances). Each re-implements dismissal, focus and keyboard and none clamps to the window.
- **Magic numbers.** 675 `font(.system(size:))` calls with 20 distinct sizes (incl. 8.5, 9.5, 10.5, 11.5, 12.5, 13.5); corner radii 2.5, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16 (8 is most common: 67); four scrim opacities. No spacing or radius tokens.
- **Timing hacks.** 21 `DispatchQueue.main.asyncAfter`, 49 `DispatchQueue.main.async` in scope; focus and layout sequencing depend on delays (0.05, 0.3, 0.35, 0.8, 2 s).
- **AnyView.** 42 uses; the timeline's AppKit hosting needs some, but the sidebar card row wraps 4 AnyViews per row (`SidebarRowLayout.swift:138-148`) and the header slots are AnyView.
- **GeometryReader to @State feedback.** 26 GeometryReaders; several write sizes back into state (`SidebarAccountBar.swift:184`, `PanelTabStrip.swift:131,142`, `ActivityPages.swift:431,1276`) while `.onGeometryChange` is already used elsewhere (`FondationMacApp.swift:2063`).
- **Debug hooks in production views.** Dozens of `ProcessInfo.processInfo.environment["FONDATION_*"]` reads in view bodies and initializers (e.g. `PanelSurfaceAvailability.init`, `AUMenuPanel.openSub`, `WelcomeView.isReady`), evaluated on every render.

### Strengths

- The AppKit timeline (`TimelineAppKit.swift`) is careful: weak coordinator captures, observers removed in `dismantleNSView`/`teardown`, `sizeThatFits` override to avoid Auto Layout cost, live-scroll aware prewarm and position saving.
- Long-running loops mostly use `.task` / `.task(id:)` with `Task.isCancelled` (banner clock in `ShellViews.swift:182`, usage scan, limits refresh), and the 1 s banner clock only runs when a time-dependent banner exists.
- `FIconButton`, `GlyphIcon`, `EnvCardRow`, toast close buttons and most composer controls set both `.help` and `.accessibilityLabel` (277 labels in scope); palette rows expose `.isSelected`.
- Keystroke isolation was considered: `ComposerDraftModel` and `SidebarClockModel` keep typing and ticks out of the root body.
- Empty and error states exist in many places (palette "No results", FirstRunGate, Welcome catalog errors, SlowRequestWatch busy toast, attachment retry).

---

## Part 2: settings and account

Scope: `Settings*.swift`, `SettingsRootView.swift`, `W4Settings*.swift`, `AccountConnectSettingsPage.swift`, `SidebarAccountBar.swift`, `Usage*.swift`, theme pickers and sheets, `MacConnectors.swift`, `MacHealthPage.swift`, `MacSettingsSync.swift`, `UseInAnotherAppSheet.swift`, `EnvironmentLinkMap.swift`, `SourceHostDetails.swift` (63 files, about 24.8k lines). Static read only, nothing built or run.

Method note for the "setting never read" findings: every `static let x = "pref..."` key in `SettingsPrefs.swift` was searched (as `Pref.x` and as the raw string) in all Swift sources of `Apps/FondationMac`, `Apps/FondationMobile` and `Packages/FondationKit`, excluding `Settings*.swift`, `SettingsRootView.swift` and `W4Settings*.swift`. About 110 keys have no reader outside the settings UI. Some may be consumed by the Rust daemon through another path, but none are pushed to the daemon from the views quoted below (those that are, such as `settings.worktreeSubmodules` and `settings.fallbackModel`, are written explicitly with `MacKV.write` / `SettingSave.put`, and those were left out).

### Bug

#### [P1] Appearance "Text size" (simple mode) and the whole Interface / Typography block change nothing
- File: `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift:143` (also 134-155, row at 267)
- Evidence: `@AppStorage(Pref.uiFontSize) private var uiFontSize = 16`. No reader of `Pref.uiFontSize` / `"pref.appearance.uiFontSize"` exists anywhere outside Settings. Same for `contrast`, `glassOpacity`, `uiFontFamily`, `monoFontFamily`, `codeFontSize`, `panelAnimationMs`, `effortDisplay`, `renderMath`, `envIdentification`, `composerContext`, `separateFonts`, `fontSmoothing`, `promptFontFamily/Size`, `terminalFontFamily/Size`, `htmlPreviewWidth`.
- Impact: "Text size" is one of the four Appearance settings exposed in simple mode, so most users who touch it see no change. In advanced mode about 18 visible controls (sliders, font pickers, live previews) are placebo.
- Fix: wire each key to a consumer (environment value / `FondationUI` font scale), or hide the rows until they are implemented. Add a unit test that every `Pref` key has at least one non-settings reader.
- Confidence: high

#### [P1] "Thread details" picker writes a key the thread-details card never reads
- File: `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift:138` and `:288`
- Evidence: settings write `Pref.threadDetails = "pref.appearance.threadDetails"`; the card reads `static let itemsKey = "pref.threadDetails.items"` (`PanelExtras.swift:104`).
- Impact: toggling items in Settings > Appearance > Thread details has no effect on the card; the card's own right-click list is the only thing that works, and the two lists disagree.
- Fix: make the settings row read/write `ThreadDetailsPrefs.itemsKey` (and order key), delete `Pref.threadDetails`.
- Confidence: high

#### [P1] Labs "Suggest next prompt" toggle is disconnected and shows the opposite state
- File: `apple/Apps/FondationMac/Sources/SettingsPagesSystem.swift:977` and `:1003`
- Evidence: Labs binds `@AppStorage(Pref.suggestNextPrompt) ... = false` (`pref.labs.suggestNextPrompt`). The composer reads `UserDefaults.standard.object(forKey: "pref.chat.suggestNextPrompt") as? Bool ?? true` (`ComposerTimelineExtras.swift:43`).
- Impact: the switch reads Off while suggestions are on (each one is "an extra cached request on your plan" per the row's own copy), and turning it on or off does nothing.
- Fix: one key, one default. Point both at the same constant.
- Confidence: high

#### [P1] "Default merge method" is ignored by the pull request UI
- File: `apple/Apps/FondationMac/Sources/SettingsPagesSystem.swift:21` and `:69`
- Evidence: Settings writes `Pref.mergeMethod = "pref.sc.mergeMethod"` (default `"last"`); the PR pages use `@AppStorage("activity.pr.mergeMethod") private var mergeMethod = "squash"` (ActivityPages / PullRequestDetailPage).
- Impact: choosing "Rebase and merge" in Settings has no effect; PRs keep merging with squash or the last menu choice.
- Fix: have the PR menus fall back to `Pref.mergeMethod` when it is not `"last"`, or drop the settings row.
- Confidence: high

#### [P1] Diff defaults in Settings disagree with what the diff view does when the key is unset
- File: `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift:652-653` (consumer `Packages/FondationKit/Sources/FondationKit/SurfaceViews.swift:76,157,161`)
- Evidence: Settings shows `hideWhitespace = true`, `fileState = "collapsed"`, `wordWrap = true` as defaults. The diff view reads `bool(forKey: "pref.diff.hideWhitespace")` (false when unset), `string(forKey: "pref.diff.fileState") != "collapsed"` (expands when unset), `object(forKey: "pref.appearance.wordWrap") as? Bool ?? false`.
- Impact: on a fresh install Settings says "Hide whitespace: on, Collapsed, Word wrap: on" while diffs show whitespace, expanded files and no wrap. The user has to toggle a switch off and on to get the advertised behavior.
- Fix: register defaults once (`UserDefaults.register(defaults:)` at launch) from a single table shared by Settings and consumers.
- Confidence: high

#### [P1] Many Chat, Diffs and General rows have no consumer at all
- File: `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift:578-588`, `:654-656`, `:32`, `:35`
- Evidence: no reader found for `Pref.richTextComposer`, `toolCallsInChat`, `openSubagentsIn`, `screenReaderAnnouncements`, `screenReaderWindowTitle`, `diffColors`, `openPRsInApp`, `openPanelsProactively`, `timeFormat`, `confirmTerminalClose`.
- Impact: "Tool calls in chat: Zen", "Diff colors: Blue & orange", "Time format: 24-hour", the screen reader options (an accessibility promise) and others silently do nothing.
- Fix: implement or hide; at minimum mark unimplemented rows "Coming soon" and remove them from search keywords.
- Confidence: high (grep over all Apple sources)

#### [P1] Worktrees, Threads, Browser, Source control, Maintenance and Labs rows stored only in local AppStorage
- File: `apple/Apps/FondationMac/Sources/SettingsPagesSystem.swift:206-217` (also `SettingsPagesAgents.swift:12,18-19,393-407`, `SettingsPagesSystem.swift:19-32,804-809,974-981`)
- Evidence: `@AppStorage(Pref.worktreeLocation) private var location = ""`, `worktreeFromRemote`, `worktreeBranchNaming`, `worktreeBranchPrefix`, `worktreeDeleteMerged`, ... have no reader and, unlike `submodules` (line 249, `MacKV.write(store, "settings.worktreeSubmodules", ...)`), are never sent to the daemon. Same for `resumeAfterLimits`, `snoozeUntilLimits`, `cloneIntoHostFolders`, `recordingFps`, `recordKeys`, `recordMouse`, `browserViewport*`, `autoPull`, `removeAgentCredits`, `commitWriting`, `providerUpdateChecks`, `deleteLogsDays`, `linkedEnvironments`, `mcpGateway`, `agentFeedback`, `fastWorktreeCheckout`.
- Impact: a user who sets "Worktree location: ~/worktrees" or "Branch prefix" gets worktrees created with defaults; "Resume after usage limits" does not resume. These are behavior settings the daemon owns, so the Mac UI is a facade.
- Fix: route each through `MacKV.write`/`serverBinding` like `submodules`, or remove the rows.
- Confidence: high for "no Swift reader and no push"; medium that the daemon has no other source

#### [P1] Scope bar implies per-project values but most rows are global
- File: `apple/Apps/FondationMac/Sources/SettingsComponents.swift:1418-1433` (used e.g. `SettingsPagesGeneral.swift:765`, `SettingsPagesSystem.swift:984`)
- Evidence: "Applying settings for [project]" lets the user pick a project, but Voice, Labs, Browser and most Threads/Worktrees rows are plain `@AppStorage` with no `scopeProject` in the key. Only a few rows (`autoSettle`, `submodules`, project dictionary) honour the scope.
- Impact: the user selects project X, flips a switch, and has changed it for every project without warning.
- Fix: disable rows that are not scope-aware when a project is selected (as done for "New projects" at `SettingsPagesAgents.swift:45`), or show the scope bar only on pages whose rows support it.
- Confidence: high

#### [P1] Guest links toggle can lie about server state
- File: `apple/Apps/FondationMac/Sources/SettingsPagesSystem.swift:994-995`
- Evidence: `.task { if let st = try? await store.guestShareSettings(), st.enabled != guestLinks { guestLinks = st.enabled } }` then `.onChange(of: guestLinks) { _, on in Task { try? await store.setGuestShareEnabled(on) } }`
- Impact: a failed PUT is swallowed and the switch stays in the new position while the daemon keeps the old one (turning off guest links is a security action). Also the sync in `.task` triggers `onChange`, which writes the server value back to the server.
- Fix: keep a `loaded` flag to skip the echo write; on failure revert the switch and toast the error.
- Confidence: high

#### [P2] Restore device defaults wipes non-preference state
- File: `apple/Apps/FondationMac/Sources/SettingsPrefs.swift:200`
- Evidence: `for key in d.dictionaryRepresentation().keys where key.hasPrefix("pref.") { d.removeObject(forKey: key) }`
- Impact: also deletes `pref.sc.account.<host>` / `pref.sc.extraAccounts.<host>` (linked GitHub/GitLab accounts, tokens stay orphaned in the Keychain), `pref.devices.setupDone` (Devices setup reappears), `pref.provider.<id>.signInMethod`, `pref.voice.micNames`, project dictionary mirrors. The confirmation text lists only appearance/chat/diffs/etc.
- Fix: reset an explicit allow-list (the `deviceKeys` of each page) instead of the whole prefix, and move state/identity keys out of `pref.`.
- Confidence: medium (keys verified to exist with that prefix; exact user impact depends on each consumer)

#### [P2] Read-aloud speed label rounds wrong
- File: `apple/Apps/FondationMac/Sources/SettingsReadAloud.swift:38` (duplicate at `SettingsW3Voice.swift:135`)
- Evidence: `Text(String(format: "%.2g×", speed))` with step 0.25
- Impact: `%.2g` keeps 2 significant digits: 1.25 shows "1.2×", 1.75 shows "1.8×". The slider's VoiceOver value is `Int(value)` (`SettingsComponents.swift:1326`), so 1.5 is announced "1".
- Fix: `speed.formatted(.number.precision(.fractionLength(0...2)))`; give `SSlider` a formatted `accessibilityValue`.
- Confidence: high

#### [P2] Hosted read-aloud preview button gets stuck on "Stop preview"
- File: `apple/Apps/FondationMac/Sources/SettingsW3Voice.swift:144`
- Evidence: `previewing = true` after `v.speak(...)`; nothing sets it back when speech ends. If `VoiceController.active` is nil the button silently does nothing.
- Impact: after the sample finishes the button still says "Stop preview"; a click then just flips state without playing.
- Fix: observe the controller's speaking state (as `ReadAloudPreview` does with its delegate), disable the button when no controller exists.
- Confidence: high

#### [P2] System voice preview keeps talking after Settings closes; voice list rebuilt every render
- File: `apple/Apps/FondationMac/Sources/SettingsReadAloud.swift:13-20`
- Evidence: `@StateObject private var preview = ReadAloudPreview()` with no `.onDisappear { preview.stop() }`; `voices` calls `AVSpeechSynthesisVoice.speechVoices()` and sorts on every body pass (each keystroke and each slider tick).
- Impact: closing Settings mid-preview leaves speech playing; sluggish slider and search on Macs with many voices.
- Fix: stop on disappear; cache the voice list in `@State` once and filter that.
- Confidence: medium (stop), high (recompute)

#### [P2] About > Version stays "Copied" forever
- File: `apple/Apps/FondationMac/Sources/SettingsPagesSystem.swift:1052`
- Evidence: `Button { SettingsShell.copy(version); copied = true } label: { Text(copied ? "Copied" : version) ...`; `copied` is never reset.
- Impact: after one click the version number disappears from About until Settings is reopened. (`AccountConnectSettingsPage.swift:537` does reset after 1.5 s, so behavior is inconsistent.)
- Fix: reset after a delay in a cancellable `.task(id: copied)`.
- Confidence: high

#### [P2] Masked provider account email is revealed by its tooltip
- File: `apple/Apps/FondationMac/Sources/SettingsProviderAccountRow.swift:55`
- Evidence: `.help(email ?? statusText)` on the masked text; the eye toggle only changes `statusText`.
- Impact: hovering the masked "a•••@example.com" shows the full address, defeating the privacy toggle (screen sharing scenario the masking exists for).
- Fix: `.help(revealed ? email : "Email hidden")`.
- Confidence: high

#### [P2] Provider sign-in state does not refresh after signing in from Terminal
- File: `apple/Apps/FondationMac/Sources/SettingsProviderAccountRow.swift:77`
- Evidence: `.task(id: provider.driverKind) { email = await ProviderAccountEmail.read(...) }`
- Impact: after "Sign in" opens Terminal and the login succeeds, the row keeps "Not signed in" (email is only read once per driver) until the page is rebuilt.
- Fix: include a refresh token (provider status revision or app-activation notification) in the task id.
- Confidence: medium

#### [P2] Account page signs out with one click, sidebar asks first
- File: `apple/Apps/FondationMac/Sources/AccountConnectSettingsPage.swift:52` and `:124`
- Evidence: `Button("Sign out") { Task { await account.signOut() } }`; the sidebar bar uses a `confirmationDialog("Sign out of Fondation?")` (`SidebarAccountBar.swift:220`).
- Impact: an accidental click disconnects Fondation Connect for this Mac; inconsistent destructive pattern. "Remove" sign-in method (line 144) is also unconfirmed.
- Fix: reuse the same confirmation dialog in both places.
- Confidence: high

#### [P2] E-mail sign-in buttons are enabled for invalid input and fail silently
- File: `apple/Apps/FondationMac/Sources/AccountConnectSettingsPage.swift:181`, `:189`, `:208`, `:217-227`
- Evidence: `sendLink()` returns on `guard e.contains("@")`, `verify()` returns unless 8 digits; buttons have no `.disabled`. GitHub: `guard let back = try? await auth.webSignIn(...) else { return }`.
- Impact: clicking "Send link" or "Sign in" does nothing with no message; a cancelled or failed GitHub web sign-in gives no feedback.
- Fix: disable the buttons until input is valid; surface `auth` errors in `account.errorMessage`.
- Confidence: high

#### [P2] Saving any custom theme switches the active theme; renaming breaks light/dark halves
- File: `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift:258-262`
- Evidence: `onSave: { t, old in ... addCustom(t); themeName = "custom:\(t.name)" }`
- Impact: "Edit" on a theme that is not in use makes it active. Renaming a theme used as light-only or dark-only leaves `themeLight`/`themeDark` pointing at `custom:<old name>`, which no longer exists.
- Fix: only set `themeName` when creating, or when the edited theme was active; rewrite `themeLight`/`themeDark` on rename.
- Confidence: high

#### [P2] Theme editor duplicate-name error does not say what is wrong
- File: `apple/Apps/FondationMac/Sources/ThemeEditorSheet.swift:181`
- Evidence: `error = editing == nil ? "Could not create the theme." : "Could not save the theme."` when the name exists.
- Impact: the user cannot tell the name is taken.
- Fix: "A theme named X already exists."
- Confidence: high

#### [P2] `Timer.publish` created inside `body`
- File: `apple/Apps/FondationMac/Sources/MacHealthPage.swift:61` (also `UseInAnotherAppSheet.swift:70`, `SettingsSnapShots.swift:601`)
- Evidence: `.onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect())`
- Impact: each body evaluation builds a new publisher and `onReceive` resubscribes, restarting the countdown. On the Health page, any store update more often than every 30 s means the refresh never fires. In `UseInAnotherAppSheet` the 1 s tick re-renders the whole sheet every second, including `NSWorkspace.urlForApplication` and icon lookups in `appIcon`.
- Fix: store the publisher in a `let` property (as `SettingsSnapShots.swift:342` does) or use `.task { while ... sleep }`; limit the 1 s tick to the countdown subview.
- Confidence: medium (depends on how often parents re-render)

#### [P2] 1Password CLI install polling outlives the page
- File: `apple/Apps/FondationMac/Sources/MacConnectors.swift:486-491`
- Evidence: `Task { error = await service.installOnePasswordCLI(); while service.passwordSource(id)?.status == "installing" { try? await Task.sleep(for: .seconds(3)); ... } }`
- Impact: unstructured loop with no cancellation check; if brew hangs, it polls every 3 s for the app's lifetime after Settings closes. The `.task` at line 479 already does the same polling in a cancellable way.
- Fix: just call the install and let the existing `.task` loop poll (trigger it with a `task(id:)` token).
- Confidence: high

#### [P2] Usage limits: any load failure says "No environments connected."
- File: `apple/Apps/FondationMac/Sources/UsageLimitsSetup.swift:179-181`
- Evidence: `Text(failed != nil ? "No environments connected." : "No limits to show")`; `failed` is set on any `loadRemembering` failure (timeout, 500).
- Impact: a connected user with a slow daemon is told nothing is connected and has no Retry; the real error string in `failed` is never shown.
- Fix: distinguish "not connected" (`store.isConnected`) from "could not load", show the message and a Retry button.
- Confidence: high

#### [P2] Notification category switches are bound to UserDefaults without observation
- File: `apple/Apps/FondationMac/Sources/SettingsNotifications.swift:48-50`
- Evidence: `Binding(get: { UserDefaults.standard.object(forKey: Pref.notifyCategory(s)) as? Bool ?? s.defaultEnabled }, set: { UserDefaults.standard.set($0, ...) })`
- Impact: no SwiftUI state changes on toggle, so the view is not invalidated; the switch relies on AppKit's own state and can desync after a reset or a change from elsewhere until the page is rebuilt.
- Fix: a small `@AppStorage`-backed row view per category (dynamic key via `AppStorage(wrappedValue:_:)` init as done in `ProviderEnvVarRow`).
- Confidence: medium

#### [P2] Language change has no effect until relaunch and says so nowhere
- File: `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift:83-93`
- Evidence: writes `AppleLanguages`; comment "Appliqué au prochain lancement de l'app." is not in the UI. Description reads "System default follows your browser or OS language" (web copy, also on Time format line 94).
- Impact: user picks Français, nothing happens, assumes it is broken.
- Fix: show "Takes effect after you restart Fondation" with a Restart button; fix "browser" copy.
- Confidence: high

#### [P2] Provider "not found" text shows literal backticks
- File: `apple/Apps/FondationMac/Sources/SettingsProviders.swift:380` (also 294)
- Evidence: `SText(text: "· \`\(binary...)\` was not found on the server's PATH ...")`; `SText` takes a `String`, so no Markdown.
- Impact: users see "`claude` was not found" with raw backticks; line 294 says "this Mac's PATH" while 380 says "the server's PATH" for the same state.
- Fix: use `Text(AttributedString(markdown:))` or plain quotes; one wording.
- Confidence: high for 380, medium for 294 (`Text` with a ternary may resolve to `LocalizedStringKey`)

#### [P2] Pairing sheet spins forever when pairing info cannot load
- File: `apple/Apps/FondationMac/Sources/SettingsPagesSystem.swift:1098-1101`
- Evidence: `if let pair = store.pairingInfo { QRCodeView(...) } else { ProgressView() }` with `.task { await store.refreshAdminData() }`
- Impact: daemon offline or request failing shows an endless spinner with only "Done".
- Fix: track load result, show an error and Retry.
- Confidence: medium

### UI malfunction

#### [P2] Environment scope menu has a single no-op item
- File: `apple/Apps/FondationMac/Sources/SettingsComponents.swift:1434-1436`
- Evidence: `Menu { Button { } label: { Label(environmentName, systemImage: "checkmark") } }`
- Impact: looks like a picker ("across [All environments ▾]") on ~14 pages, opens a menu whose only item does nothing.
- Fix: render it as static text until environment scoping exists.
- Confidence: high

#### [P2] Settings search misses many rows, and row jump fails when the keyword is not the exact row title
- File: `apple/Apps/FondationMac/Sources/SettingsRootView.swift:188-219` and `:484`
- Evidence: keywords are hand-written. Not listed: "Model picker", "Model label in composer", "Show skills in slash menu", "Panel animations", "Environment identification", "Composer context", "Separate fonts", "Text generation model", "Response streaming", "Permission ceiling", "Keep threads with a PR". Scroll targets use `SettingsAnchor.id(row)` and only match exact `SRow` titles, but keywords like "Boring sidebar" (row: "Boring sidebar (group by project)"), "Subagents", "Screen reader", "Auto-settle" match no row.
- Impact: searching for existing settings returns "No settings found", or opens the page without scrolling to the row.
- Fix: register row titles at render time (preference key collected from `SRow`) instead of a static list, or add a test that each keyword equals an `SRow` title.
- Confidence: high

#### [P2] "Restore device defaults" detection misses some pages
- File: `apple/Apps/FondationMac/Sources/SettingsRootView.swift:161` and `:173`
- Evidence: Voice uses prefix `"pref.voice."` but read-aloud keys are `"pref.readAloud.*"`; `.environments` returns `[]` although it owns `pref.access.*`, `pref.env.*`, `pref.localEnvironment`.
- Impact: Restore button does not appear after changing read-aloud speed or environment access settings, yet Restore would wipe them.
- Fix: derive `deviceKeys` from the same table as the page's `@AppStorage` keys.
- Confidence: high

### Layout

#### [P2] Two horizontal insets on every page: 12 pt rows vs 16 pt custom blocks
- File: `apple/Apps/FondationMac/Sources/SettingsComponents.swift:651` vs `:1381`, `:1445`; `SettingsRootView.swift:768`; `MacThemePicker.swift:16`; `ProviderEnvVarRow.swift:65`
- Evidence: `SRow`/`SSection` use `FMetrics.hPadding` (12). 72 hardcoded `.padding(.horizontal, 16)` in this slice (SAdvanced header, scope bar, group titles, theme headers, snooze block, provider rows, env var rows) against 7 uses of `FMetrics.hPadding`.
- Impact: left edges of text step by 4 pt between section headers, rows, "Advanced" disclosures and custom blocks on the same page; visible on Appearance, Threads and Providers.
- Fix: replace literal 16 with `FMetrics.hPadding` (or a second named token if the wider inset is intentional).
- Confidence: high

#### [P2] Mixed corner radii between grouped rows and cards on the same page
- File: `apple/Apps/FondationMac/Sources/SettingsProviders.swift:216`, `SettingsPagesGeneral.swift:417`, `MacThemePicker.swift:59`
- Evidence: `SSection` groups use `FMetrics.cornerRadius` (10) via `fGroupBackground`; Providers master-detail, placeholders, theme and scheme cards use 12; inner field chrome 8, 7, 6, 5.
- Impact: Appearance and Providers show 10 pt and 12 pt rounded containers stacked together.
- Fix: one card radius token; use it for both.
- Confidence: high

#### [P2] Three section-header styles, two of them on the Appearance page
- File: `apple/Apps/FondationMac/Sources/MacThemePicker.swift:14`, `SettingsPagesGeneral.swift:190`, `:205`; `SettingsProviders.swift:109`; `SettingsRootView.swift:763`
- Evidence: `SSection` headers are `FSectionHeader.titleFont` in `.secondary`; "Theme", "Color scheme", "Accent palettes", "Providers" are `SText(size: 15, .semibold)` in `strong`; grouped page titles are `SFont.ui(19, .semibold)`.
- Impact: on Appearance, "Theme / Color scheme / Accent palettes" are bold primary while "Text / Interface / Typography" right below are small secondary: hierarchy reads inverted.
- Fix: route all through `SSection` (with an accessory slot for the buttons) or add an `SSection` style for card grids.
- Confidence: high

#### [P2] Bezel and filled text fields mixed in the same row or sheet
- File: `apple/Apps/FondationMac/Sources/ProviderEnvVarRow.swift:35` vs `:52-57`; `SettingsW3ProviderSources.swift:124` vs `:129`
- Evidence: `STextField` (filled, no border) next to `TextField(...).textFieldStyle(.roundedBorder)` / `SecureField(...).textFieldStyle(.roundedBorder)` (9 uses). `SourceHostDetails.swift:151` and `SettingsW3Voice.swift:178` use yet a third style (`.plain` + `.sField()` with different heights).
- Impact: NAME field and value field in one env-var row have different heights, borders and backgrounds.
- Fix: add `SSecureField` matching `STextField`, ban `.roundedBorder` in Settings.
- Confidence: high

#### [P2] Selected-card ring uses two different colors
- File: `apple/Apps/FondationMac/Sources/MacThemePicker.swift:62` vs `SettingsPagesGeneral.swift:420`
- Evidence: theme cards `strokeBorder(FStyle.accent(scheme), lineWidth: 2)`; scheme cards `strokeBorder(SettingsColors.switchOn, lineWidth: 2)`; UseInAnotherApp uses `FStyle.accent` at 1 pt with radius 10.
- Impact: two adjacent card pickers on Appearance highlight selection in different colors when a palette accent differs from the settings blue.
- Fix: one `SettingsColors.selectionRing` token.
- Confidence: high

#### [P2] Fixed widths and heights that do not adapt
- File: `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift:405`; `SettingsProviders.swift:206`, `:213`
- Evidence: scheme preview `.frame(width: 255, height: 138)` inside three cards in an `HStack` (needs about 840 pt of column); provider list `.frame(width: 271)` and master-detail `.frame(height: 702)`; 250 fixed `frame(width:)` literals in the slice.
- Impact: in a narrower Settings window the scheme cards overflow/clip; the provider panel keeps 702 pt of height even with one provider, and long detail panes need an inner scroll inside the page scroll.
- Fix: make the preview scale (`aspectRatio`), size the provider panel to content with a max.
- Confidence: medium (not rendered)

#### [P2] "Advanced" disclosure draws different dividers than its section
- File: `apple/Apps/FondationMac/Sources/SettingsComponents.swift:1376-1390`
- Evidence: SAdvanced: `Rectangle()...frame(height: 1)` full width, label `.font(.system(size: 13, weight: .medium))`, `FStyle.textMuted`, padding 16. SSection: dividers 0.5 pt inset by `FMetrics.hPadding`, `SFont`.
- Impact: rows inside "Advanced" look like a different list (thicker edge-to-edge lines, different font) in every section that uses it.
- Fix: reuse the `SSection` divider logic and fonts in `SAdvanced`.
- Confidence: high

#### [P2] Hardcoded colors instead of theme tokens
- File: `apple/Apps/FondationMac/Sources/SidebarAccountBar.swift:466`, `:549`; `SettingsPagesSystem.swift:1214`; `SettingsProviders.swift:293`
- Evidence: 100 `FStyle.hex(0x...)` literals in the slice; `0xF87171` alone 23 times although `FStyle.removed` exists; status dots `0x00C950`/`0xFB2C36`; account menu surface `scheme == .dark ? FStyle.hex(0x161616) : FStyle.hex(0xFFFFFF)`.
- Impact: the account menu ignores the Claude/Codex theme canvas; error red differs between screens (`F87171` vs `E5646B`).
- Fix: semantic tokens (`danger`, `success`, `menuSurface`) in `SettingsColors`/`FStyle`.
- Confidence: high

### Accessibility

#### [P2] Chip remove button is an 8 pt glyph with no hit area
- File: `apple/Apps/FondationMac/Sources/SettingsComponents.swift:1476`
- Evidence: `Button(action: onRemove) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }` with no frame or contentShape.
- Impact: dictionary words, never-capture apps and other chips are very hard to remove with a pointer (target about 8x8 pt).
- Fix: `.frame(width: 16, height: 16).contentShape(Rectangle())`.
- Confidence: high

#### [P2] Sheets lack Return/Escape shortcuts
- File: `apple/Apps/FondationMac/Sources/ThemeEditorSheet.swift:104-105` (also `SettingsW3Voice.swift:190-204`, `SettingsW3ProviderSources.swift:137-138`)
- Evidence: 36 `.sheet(` in the slice, 3 `.keyboardShortcut(.defaultAction)`, 1 `.cancelAction`.
- Impact: keyboard users cannot confirm with Return or dismiss with Escape in most Settings sheets.
- Fix: add `.keyboardShortcut(.defaultAction)` / `.cancelAction` to the primary and Cancel buttons (could live in `SButton(prominent:)`).
- Confidence: high

#### [P3] Effort picker announces its value as its label
- File: `apple/Apps/FondationMac/Sources/SettingsPagesAgents.swift:200`
- Evidence: `SPicker(value: $textGenEffort, options: [("low", "low"), ...], width: 80, label: textGenEffort)`
- Impact: VoiceOver reads "low, low"; lowercase options differ from "Low/Medium/High" in the row above.
- Fix: `label: "Text generation effort"`, capitalized options.
- Confidence: high

### Bad practice

#### [P2] Restore-button check rebuilds the whole defaults dictionary on every defaults change
- File: `apple/Apps/FondationMac/Sources/SettingsRootView.swift:178` and `:555`
- Evidence: `hasDeviceOverrides` calls `UserDefaults.standard.dictionaryRepresentation()` for each member page, run on every `UserDefaults.didChangeNotification`.
- Impact: any write anywhere in the app (MacKV caches store whole dictionaries of Data in defaults) copies the full defaults domain several times on the main thread while Settings is open; slider drags write continuously.
- Fix: compute once per page open and on explicit changes, or check `object(forKey:)` for concrete keys.
- Confidence: high

#### [P3] Dead code in Voice and Providers pages
- File: `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift:755`, `:832-899`, `:564`; `SettingsProviders.swift:569`, `:586`
- Evidence: `@StateObject private var tester = MicTester()` plus `micRow`, `micTestDetail`, `orderedMics`, `move`, `mics`/`refreshMics` are unused since `VoiceMicrophoneList`/`VoiceMicTestRow` replaced them; `hexValue`, `listField`, `addProviderPopover` have no callers (the popover's trash button also lacks an accessibility label).
- Impact: an unused `AVAudioRecorder` owner is allocated per page view; about 150 lines to maintain.
- Fix: delete `MicTester` and the helpers.
- Confidence: high

#### [P3] Three reset-icon components, two on the same page
- File: `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift:473`
- Evidence: private `resetIcon(...)` (no `.help`) duplicates `SResetIcon`; `SResetTip` is a third variant (`SettingsPagesSystem.swift:71`). Appearance uses both `resetIcon` (lines 321, 378) and `SResetIcon` (270, 302, 335).
- Impact: inconsistent tooltip behavior; drift.
- Fix: keep `SResetIcon` (with optional tooltip) only.
- Confidence: high

#### [P3] Row component sprawl and bespoke row paddings
- File: `apple/Apps/FondationMac/Sources/SettingsComponents.swift:595-781`
- Evidence: `SRow`, `SStackRow`, `SCollapsibleRow`, `SDetailsRow`, `SDisclosureRow`, `SBlock`, plus hand-built rows with their own paddings: `ProviderAccountRow` (16/12), `ProviderEnvVarRow` (16/10), provider Status block (16/12), snooze block (16/12), `listField` (16/10).
- Impact: row heights and insets vary inside the same `SSection`.
- Fix: build bespoke rows on `SStackRow` so they inherit `FMetrics`.
- Confidence: high

#### [P3] Very large view bodies and `AnyView` in the base row
- File: `apple/Apps/FondationMac/Sources/SettingsPagesAgents.swift:916` (213-line body), `:30` (186), `:424` (173); `SettingsPagesGeneral.swift:184` (205); `SettingsProviders.swift:104` (153); `SettingsComponents.swift:614`
- Evidence: `c.titleExtra = AnyView(v())` on every row that has a reset icon; `SSection.icon: AnyView?`.
- Impact: slow type-checking, whole-page invalidation on any `@AppStorage` change (each page declares 15 to 25), harder diffing.
- Fix: split sections into subviews owning their own `@AppStorage`; make `titleExtra` generic.
- Confidence: high

#### [P3] Same setting rendered by two copy-pasted controls
- File: `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift:53` and `SettingsPagesSystem.swift:986`; `SettingsReadAloud.swift:36-45` and `SettingsW3Voice.swift:133-142`
- Evidence: "Project grouping" (General) and "Boring sidebar (group by project)" (Labs) bind the same `Pref.boringSidebar`; Speed and Skip-code rows are duplicated verbatim in the system and hosted read-aloud views.
- Impact: both visible in advanced mode with different titles; the speed formatting bug exists twice.
- Fix: one shared `ReadAloudCommonRows`; remove the Labs duplicate or link to General.
- Confidence: high

#### [P3] Scroll-to-search-result relies on a magic delay
- File: `apple/Apps/FondationMac/Sources/SettingsRootView.swift:481`
- Evidence: `DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { ... proxy.scrollTo(...) }`
- Impact: on a slow first render of a heavy page (Providers, Keybindings) the target row is not laid out yet and the jump misses.
- Fix: scroll in `.onAppear` of the target anchor, or `.scrollPosition(id:)`.
- Confidence: medium

#### [P3] Untyped daemon status and silent export failure
- File: `apple/Apps/FondationMac/Sources/AccountConnectSettingsPage.swift:15`; `SettingsPagesGeneral.swift:544`
- Evidence: `@State private var daemon: [String: Any] = [:]` read with string keys; `try? enc.encode(t).write(to: url)` after the save panel.
- Impact: typos in keys fail silently; a failed theme export gives no feedback.
- Fix: `Decodable` struct; toast on export failure.
- Confidence: high

### Cross-cutting patterns

- **Settings without consumers.** About 110 of the `pref.*` keys declared in `SettingsPrefs.swift` have no reader outside the settings UI (grep over Mac, Mobile and FondationKit sources). They cover Appearance (18), Chat (6), Diffs/PR (3), Threads (10), Browser (13), Source control (8), Worktrees (13), Maintenance (5), Labs (5). Where a consumer exists it often uses a different key (`threadDetails`, `suggestNextPrompt`, `mergeMethod`) or a different default (`hideWhitespace`, `fileState`, `wordWrap`). Root cause: defaults are repeated per `@AppStorage` site (e.g. `providerHealthInterval` declared in 3 places, `confirmDelete` in 3) and never registered centrally. A single defaults table plus a test asserting every key has a reader would catch all of these.
- **Scope bar on pages whose rows are not scope-aware** (14 pages list `hasScopeBar`; only a handful of rows include `scopeProject` in their key).
- **Spacing tokens bypassed:** 72 `.padding(.horizontal, 16)` vs 7 `FMetrics.hPadding`; 250 fixed `frame(width:)`; corner radii 2/4/5/6/7/8/9/10/12/16 all in use.
- **Typography bypassed:** 206 `.font(.system(size:))` vs 487 `SFont.ui`; sheet titles use `.system(size: 16, .semibold)` (22) or `SFont.ui(15, .semibold)` (12).
- **Hardcoded colors:** 100 `FStyle.hex(0x...)` literals, `0xF87171` repeated 23 times instead of a danger token.
- **Silent failures:** `try? await` in 20+ places and `Task { ... }` fire-and-forget (Account page alone has 32) with no error surfaced; toggles that call the server do not revert on failure.
- **Keyboard:** 36 sheets, 3 default-action and 1 cancel-action shortcuts.
- **`Timer.publish` in body** in 3 views.
- **Duplicate controls/components:** 3 reset-icon helpers, 2 read-aloud row copies, 2 controls for `boringSidebar`, 5 row primitives plus about 6 bespoke row layouts.

### Strengths

- Secrets are consistently entered through `SecureField` and never echoed back (provider env vars, OpenAI key, source host tokens, Simlock/Expo tokens); stored values show "Saved. Enter a new value to replace it."
- Icon-only buttons almost always carry `.accessibilityLabel` (one miss found, in dead code); `SIconButton`, `SResetIcon`, `SSwitch` and `SPicker` take a label parameter by design.
- Destructive daemon actions (deregister server, remove provider instance, delete archived thread, clear notification history) use confirmation dialogs with explicit consequences.
- Long-running page loops use cancellable `.task(id:)` (provider health loop, host request polling, limits refresh), and the scroll thumb was isolated in an `@Observable` box to avoid re-rendering the whole page on scroll.
- `MacKV` handles offline writes carefully (cache, pending queue, retry, no overwrite of a value touched during a read).
- Simple/advanced mode keeps hidden settings findable in search and routes them to the toggle that reveals them.

---

## Part 3: bots, pull requests, issues, automations

Scope: `apple/Apps/FondationMac/Sources/` Bot*.swift, Bots*.swift, NewBotSheet.swift, PullRequest*.swift, W4DiffPRSheets.swift, IssueDetailPage.swift, GitActions.swift, Automation*.swift, AddProjectSheet.swift, ProjectIconPicker.swift, ThreadGoalMergeWorkspace.swift, WorktreeLayoutApproval.swift, PreviousWorktreeChoice.swift, RemoteDesktopRequests.swift, KeybindingExtras.swift, QuitShortcutGuard.swift, HealthSnapshots.swift, WordmarkHeroSnapshots.swift. Static read only, nothing built or run.

### Bug

#### [P1] Approval panel buttons stay disabled forever after a failed answer
- File: `apple/Apps/FondationMac/Sources/BotPage.swift:376`
- Evidence: `responding.insert(reqId)` then `Task { await store.respondApproval(...) }`. The id only leaves `responding` through `.onChange(of: cards.compactMap(\.kind.requestId)) { responding.formIntersection(ids) }` (line 372). `respondApproval` (FondationKit `FondationAPI.swift:1252`) returns nothing and surfaces only a 401.
- Impact: on a 5xx, timeout or offline daemon the card stays open but Decline / Allow / "Allow for this session" stay greyed out (`.disabled(busy)`) with no error. The only way out is to answer elsewhere or restart. The bot stays blocked.
- Fix: have `respondApproval` return a success flag or an error. On failure, `responding.remove(reqId)` and show an inline error under the buttons.
- Confidence: high

#### [P1] Today tab approves and denies without the helper-input guard
- File: `apple/Apps/FondationMac/Sources/BotTodayTab.swift:258`
- Evidence: `TodayButton("Approve", primary: true) { run { await store.respondApproval(..., mode: "once"); return nil } }`. In this slice, only `MacBotApprovalPanel.respond` (BotPage.swift:378) checks `HelperEventGuard.ignoresCurrentEvent()` ("A bot cannot approve its own action, final review C2").
- Impact: a click posted by Fondation Computer Helper (the bot driving the Mac) on the Today page's Approve button goes through. The bot can approve its own pending action, which breaks the C2 rule.
- Fix: add `guard !HelperEventGuard.ignoresCurrentEvent() else { return }` to the Approve / Deny / Remember actions. Better: route every approval through one shared helper that checks the guard.
- Confidence: high

#### [P1] A failed Approve/Deny on Today hides the card permanently
- File: `apple/Apps/FondationMac/Sources/BotTodayTab.swift:258-261`
- Evidence: the closures always `return nil` (success). `BotProactiveStore.act` then keeps the id in `hidden`. `refresh` keeps hidden ids that are still in the feed: `hidden = hidden.filter { id in f.needsYou.contains { $0.id == id } }` (FondationAPI+BotsProactive.swift).
- Impact: if the answer did not reach the daemon, the card disappears from "Needs you" and from the sidebar badge count, but the request still waits. The user believes it was handled. It only comes back after an app restart.
- Fix: return an error string when `respondApproval` fails (see the previous finding) so that `act` unhides the card.
- Confidence: high

#### [P1] Commit & push reports success when the push failed
- File: `apple/Apps/FondationMac/Sources/GitActions.swift:361`
- Evidence: `if e == nil && push { await store.gitPush(projectId: pid) }`. `gitPush` returns `Void` and ignores every non-428 failure (FondationAPI.swift:1453). The menu's `.push` (line 211) also gives no feedback at all.
- Impact: a rejected push (auth, non-fast-forward, offline) closes the dialog as a success. With "Commit, push & create PR", PR creation then runs against a branch that was never pushed and fails with a confusing message ("Committed and pushed. The pull request was not created..."). When hooks need approval (428), PR creation runs before the push has happened.
- Fix: make `gitPush` return a result (`.ok`, `.needsHookApproval`, `.failed(msg)`). Stop the flow and show the error. Wait for hook approval before creating the PR.
- Confidence: high

#### [P1] Automation Settings: toggling "On" silently discards unsaved edits
- File: `apple/Apps/FondationMac/Sources/AutomationPage.swift:757`
- Evidence: `.onChange(of: a.updatedAt) { _, _ in load() }`, where `load()` overwrites `name`, `label`, `start`, `end`, `weekdays`, `budget`, `provider`, `tries`, `draft`, `chosen`. The "On" toggle saves immediately (line 664) and changes `updatedAt`. The page also re-polls the detail every 5-20 s.
- Impact: the user edits the name, window and budget, then flips "On" before pressing Save. Every edit reverts to the stored values without warning. Any server-side update during editing does the same.
- Fix: keep a `dirty` flag (or compare the drafts with the last loaded values) and only reload untouched fields. Alternatively, make "On" part of the Save batch.
- Confidence: high

#### [P1] Escape on the PR page navigates back even while editing the title or typing a comment
- File: `apple/Apps/FondationMac/Sources/PullRequestDetailPage.swift:338`
- Evidence: `.onExitCommand(perform: onBack)`. `IssueDetailPage.swift:61` handles this case: `.onExitCommand { if editingTitle { editingTitle = false } else { onBack() } }`. The PR page does not.
- Impact: pressing Escape to cancel the title edit leaves the PR. The page `@State` goes with it: composer text, pending line comments (`pendingLineComments`), and the review head. An in-progress review is lost.
- Fix: mirror the issue page. Cancel title or body editing first, and confirm before leaving when `composerText` or `pendingLineComments` is non-empty.
- Confidence: medium (depends on the focused field forwarding cancelOperation. The issue page's special case suggests it does.)

#### [P1] Worktree approval continuation can be leaked or resumed twice
- File: `apple/Apps/FondationMac/Sources/WorktreeLayoutApproval.swift:32-35`
- Evidence: `pending = Request(...) { c.resume(returning: $0) }`. `pending = nil` only runs after the awaiting task resumes. A second `ensure` call overwrites `pending` without resuming the first continuation. The overlay buttons (lines 89-90) call `r.resume` with no guard.
- Impact: (a) Two worktree thread creations in a row: the first `ensure` never returns, so that thread creation hangs forever (leaked continuation). (b) Approve or Cancel fired twice before the main actor runs the continuation (double click, Return plus click) resumes a `CheckedContinuation` twice, which is a fatal runtime error.
- Fix: keep the continuation in the model, nil it out on first resume (`guard let c = continuation else { return }; continuation = nil; c.resume(...)`), and queue or reject concurrent requests.
- Confidence: medium (the race window is small but real)

#### [P1] PR diff: commit scope switches race and can show the wrong diff
- File: `apple/Apps/FondationMac/Sources/PullRequestDetailPage.swift:1004` and `:2046`
- Evidence: `onScope: { c in scopeCommit = c; diff = nil; Task { await loadDiff() } }`. `loadDiff()` has no generation or cancellation check before `diff = ...`.
- Impact: picking commit A and then B (or "All commits") quickly starts two requests. Whichever finishes last wins, so the toolbar can say commit B while the files shown belong to A or to the full PR. A review comment can then be anchored on the wrong lines.
- Fix: capture `scopeCommit?.detail` before the await and drop the result if it changed (or store the Task and cancel it). `BotJournalTab.loadPage` already uses this generation pattern.
- Confidence: high

#### [P2] Edit page overwrites a remote persona change on leave
- File: `apple/Apps/FondationMac/Sources/BotProfile.swift:387-408`
- Evidence: the fields are seeded once in `.task(id: bot.id)`. `.onDisappear { ...; savePersona() }` runs `if persona != bot.persona { apply(.persona(persona)) }`.
- Impact: open Edit, and while it is open the persona (or name) changes from the iPhone or the API. Leaving the page writes the stale local value back over the newer one, even though the user typed nothing.
- Fix: track whether each field was actually edited (`personaDirty`) and only save dirty fields. Or follow `bot.persona` while the field is untouched, as `BotSettingsTab` does at line 61.
- Confidence: medium

#### [P2] Permissions sheet relaunches the helper every 2 seconds and stacks requests
- File: `apple/Apps/FondationMac/Sources/BotPermissionsSheet.swift:68,108,180`
- Evidence: `Timer.publish(every: 2...)`, then `.onReceive(poll) { _ in Task { await refresh() } }`, where `refresh()` runs `if s?.running != true { ComputerHelperLauncher.launchIfBundled() }`.
- Impact: when the helper is not running (crashing, or quarantined), a launch is attempted every 2 s for as long as the sheet is open. A slow `botHelperStatus()` (over 2 s) lets refreshes pile up and finish out of order (status flicker).
- Fix: launch once on appear (and on an explicit "Try again"). Use a single `.task { while !Task.isCancelled { await refresh(); try? await Task.sleep(...) } }` loop instead of Timer plus unstructured Tasks.
- Confidence: high

#### [P2] New bot: a failed proactive save after create is ignored
- File: `apple/Apps/FondationMac/Sources/NewBotSheet.swift:402`
- Evidence: `_ = await store.saveBotProactiveSettings(bot.id, proactiveSettings)`
- Impact: the user turned Proactive off (or on) in the sheet, the save fails, and the bot is created with the template's opposite setting and no message. A proactive bot can start messaging the user although they switched it off.
- Fix: on failure, toast "Bot created, but check-ins could not be changed" and open the bot's Proactive page.
- Confidence: high

#### [P2] Git state defaults to "main" before status loads, blocking Create PR with a wrong reason
- File: `apple/Apps/FondationMac/Sources/GitActions.swift:36`, `:48`
- Evidence: `branch = s?.branch ?? store.selectedThread?.branch ?? "main"` and `isDefaultBranch { ["main","master","trunk","develop"].contains(branch) }`
- Impact: until `gitStatus` arrives (or for a thread without a branch), the menu says "main is the default branch" and disables Create PR. Repos whose default branch is not in this list (for example `dev`, `release`) are never protected by the "Run action on default branch?" guard.
- Fix: treat an unknown status as "loading" (disable actions with a "Reading git status" reason). Read the default branch from the remote HEAD the daemon knows.
- Confidence: medium

#### [P2] Issue header shows "opened X ago" from updatedAt before the detail loads
- File: `apple/Apps/FondationMac/Sources/IssueDetailPage.swift:112`
- Evidence: `Text("opened \(activityRelative(detail?.createdAt ?? item.issue.updatedAt)) ago")`
- Impact: the header first shows the last-update age as the opening age, then jumps to the real value. It stays wrong if the detail fetch fails.
- Fix: use `item.issue.createdAt` if the summary has it. Otherwise show "updated X ago" until the detail arrives.
- Confidence: high

#### [P2] PR actions can be submitted twice
- File: `apple/Apps/FondationMac/Sources/PullRequestDetailPage.swift:1811-1814`
- Evidence: `private func run(...) { Task { busy = true; defer { busy = false } ... } }`. `busy` is only set once the Task body starts.
- Impact: a double ⌘↩ on "Comment" or "Submit review", or a double click, can enqueue two `performForgeAction` calls before the buttons disable. The user gets a duplicate GitHub comment or review.
- Fix: set `busy = true` synchronously before creating the Task and `guard !busy` at the top. The same pattern appears in `BotThreadIssueBar` (BotPage.swift:294) and `BotProfile` (BotProfile.swift:28).
- Confidence: medium

#### [P2] Workspace folder browser: unordered responses on each keystroke
- File: `apple/Apps/FondationMac/Sources/ThreadGoalMergeWorkspace.swift:290` (`.task(id: path) { await browse() }`)
- Evidence: every keystroke starts a browse request with no debounce. `browse()` also sets `path = l.path` when the path is empty, which retriggers the task.
- Impact: typing a path sends one request per character. A slow earlier response can overwrite the listing of the current path. `.task(id:)` cancels the Task, but `URLSession.shared.data` results that already arrived still assign `listing`.
- Fix: debounce (`try await Task.sleep(for: .milliseconds(250))` at the top of the task) and check `Task.isCancelled` before assigning.
- Confidence: medium

### UI malfunction

#### [P1] Add project palette advertises ↑↓ Navigate and Backspace Back, but neither works
- File: `apple/Apps/FondationMac/Sources/AddProjectSheet.swift:360-368`, state at `:116`
- Evidence: the footer shows `PaletteKbd(symbol: "arrow.up") PaletteKbd(symbol: "arrow.down") footLabel("Navigate")` and `PaletteKbd(text: "Backspace"); footLabel("Back")`. A grep finds no `onKeyPress`, `onMoveCommand` or delete handling in the file. `highlighted` is only ever set to `nil` (line 194).
- Impact: arrow keys do nothing (rows never highlight) and Backspace never goes back. Keyboard users cannot pick a source, repo or folder without the mouse, despite the on-screen hints.
- Fix: add `.onKeyPress(.upArrow/.downArrow)` that moves `highlighted` over the current list, and `.onKeyPress(.delete)` that calls `back()` when the query is empty. Or remove the hints.
- Confidence: high

#### [P1] Publish dialog: the Protocol (SSH/HTTPS) picker is never sent
- File: `apple/Apps/FondationMac/Sources/GitActions.swift:389,435,449-458`
- Evidence: `@State private var proto = "ssh"` is bound to a segmented picker, but `store.gitPublish(projectId:repository:remote:provider:name:isPublic:)` has no protocol parameter and `proto` is never read.
- Impact: a user who picks HTTPS (for example, without SSH keys) still gets whatever the daemon defaults to, and the push may fail.
- Fix: pass `protocol` through `gitPublish` to the daemon, or remove the control.
- Confidence: high

#### [P2] Publish dialog: final button says "Next", and the success text mis-cases the host
- File: `apple/Apps/FondationMac/Sources/GitActions.swift:446`, `:462`
- Evidence: `Button("Next") { publish() }` on the last step. `publishedURL = looksLikeURL ? repository : provider.capitalized` produces "is now live on Github" / "Gitlab" / "Other".
- Impact: the user does not know that "Next" will create a remote repo (possibly public). The success copy is wrong and shows no link.
- Fix: label the button "Publish" (or "Create & push"). Show the real repo URL returned by the daemon.
- Confidence: high

#### [P1] Bot approval panel: Return approves and Escape declines with no focus requirement
- File: `apple/Apps/FondationMac/Sources/BotPage.swift:351-358`
- Evidence: `Button("Decline") ... .keyboardShortcut(.cancelAction)` and `Button("Allow") ... .keyboardShortcut(.defaultAction)`. The panel replaces the composer as soon as a card arrives (FondationMacApp.swift:2135).
- Impact: a user typing in the composer and pressing Return to send can hit Allow on a card that just replaced the composer (the panel only fades in over 0.35 s). Escape, pressed to close a popover or the find bar, declines the bot's action. For a "wants to" action on the user's Mac, an accidental Allow is a safety issue.
- Fix: keep Return/Escape but ignore key events for ~0.5-1 s after the panel appears (or after `cards.first` changes), or require ⌘↩ for Allow. Never use `.defaultAction` for a security approval.
- Confidence: medium

#### [P2] Guide tab J/K shortcuts without modifiers can steal typing
- File: `apple/Apps/FondationMac/Sources/PullRequestGuideTab.swift:519-520` (installed at `:141`), text field at `:422`
- Evidence: `Button("") { onStep(1) }.keyboardShortcut("j", modifiers: [])` lives in the same tour as `TextField("Ask the agent about these lines…")`.
- Impact: on macOS, modifier-less SwiftUI key equivalents can fire before the text field gets the keystroke. Typing "j" or "k" in the question can step the tour instead (and the field may lose the letter).
- Fix: install KeyStepper only when no text field is focused (track `@FocusState`), or use `.onKeyPress` on the tour container, which runs after the focused field.
- Confidence: medium

#### [P2] ⌘↩ bound to several visible buttons on the PR page
- File: `apple/Apps/FondationMac/Sources/PullRequestDetailPage.swift:947,955`, `PullRequestLineComments.swift:53`, `PullRequestReviewThreads.swift:123`, `PullRequestCodeExtras.swift:326`
- Evidence: Comment / Submit review, Add to review, Reply and Save all use `.keyboardShortcut(.return, modifiers: .command)`, and several can be on screen at once (a line draft plus an open reply in the Code tab).
- Impact: SwiftUI picks one button arbitrarily, so ⌘↩ in a line draft can post a thread reply or the reverse.
- Fix: scope the shortcut to the focused editor (`.onKeyPress` on each TextEditor, or attach the shortcut only when that editor is focused).
- Confidence: medium

#### [P2] Team section load failure has no retry
- File: `apple/Apps/FondationMac/Sources/BotTeamSettingsSection.swift:42`
- Evidence: `if loadFailed { errorText("Could not read the team settings.") }` with no button. Sibling sections (Proactive line 30, Memory line 334, USER.md) all offer "Try again".
- Impact: a transient failure leaves the section dead until the user navigates away and back.
- Fix: add `SSmallButton("Try again") { Task { await load() } }`.
- Confidence: high

#### [P2] Automation page spins forever when the detail cannot load
- File: `apple/Apps/FondationMac/Sources/AutomationPage.swift:51-55,59-66`
- Evidence: `detail == nil` shows only `ProgressView()`. The loop closes the page only if `automations.available` is true and the id is missing. Otherwise it retries silently every 20 s.
- Impact: with the daemon down or erroring, the page is an endless spinner with no message or retry.
- Fix: track the last load error and show an `ActivityEmptyState`-style error with "Try again".
- Confidence: high

#### [P2] New bot sheet has no scroll container
- File: `apple/Apps/FondationMac/Sources/NewBotSheet.swift:185-248`
- Evidence: a fixed `.frame(width: 560)` VStack holding the template grid, name/avatar, `BotEngineSection` (native mode adds vendor, model and key fields plus errors), mode, persona (84 pt), the proactive card, allowed apps, the error and the buttons. No ScrollView.
- Impact: on a 13" display, or with the native engine plus a refusal message, the sheet can exceed the screen height and clip the Create / Cancel row.
- Fix: wrap the fields in a `ScrollView` with a pinned footer, and cap the height (for example `.frame(maxHeight: 720)`).
- Confidence: medium

### Layout

#### [P1] PR diff truncates long lines with no horizontal scrolling
- File: `apple/Apps/FondationMac/Sources/PullRequestDetailPage.swift:1084` (`ScrollView([.vertical])`) and `:2251-2268`
- Evidence: each line is `.lineLimit(wrap ? nil : 1)` inside `.frame(maxWidth: .infinity)`, and the enclosing ScrollView is vertical only.
- Impact: with Wrap off (the default), any line wider than the column is cut with an ellipsis. Reviewers cannot read the end of long lines, which is where changes often are. The split view halves the width and makes it worse.
- Fix: when `!wrap`, put each file's hunks in `ScrollView(.horizontal)` with `.fixedSize(horizontal: true, vertical: false)` on the line text, and keep the gutter pinned.
- Confidence: high

#### [P2] Diff gutter fixed at 38 pt
- File: `apple/Apps/FondationMac/Sources/PullRequestDetailPage.swift:2223,2254-2255`
- Evidence: `Text(...).frame(width: 38, alignment: .trailing)` at 11.5 pt monospaced (about 7 pt per digit).
- Impact: line numbers with 6 or more digits (large generated files) overflow or truncate, and columns misalign between files.
- Fix: size the gutter from the max line number in the file (`digits * charWidth + padding`).
- Confidence: medium

#### [P2] Error text colors use three different tokens
- File: across the slice, for example `NewBotSheet.swift:235` (`FStyle.removed`), `BotsRoomSheet.swift:51` (`FondationPalette.diffRed`), `GitActions.swift:339` (`FStyle.stop`)
- Evidence: grep for `foregroundStyle(...)` on error text gives 16 `FondationPalette.diffRed`, 10 `FStyle.removed`, 10 `FStyle.stop`.
- Impact: error messages are different reds from one sheet to the next, and "removed" is a diff token, not an error token.
- Fix: add one `FStyle.error(scheme)` (or `FondationPalette.error`) token and use it for all error copy.
- Confidence: high

#### [P2] Hardcoded hex colors instead of theme tokens
- File: `apple/Apps/FondationMac/Sources/BotProfile.swift:225-232` (`BotRowTint`), `BotEngineSection.swift:293` (`FStyle.hex(0x10B981)`), `PullRequestDetailPage.swift:1087,1095` and `GitActions.swift:141-143` (`FStyle.hex(0xD97706)`), `IssueDetailPage.swift:137` (`FStyle.hex(0xA371F7)`), `AddProjectSheet.swift` `PaletteColor` (about 10 hex values)
- Evidence: 52 `FStyle.hex(0x...)` literals in this slice. `0xD97706` duplicates `FondationPalette.amber` and `0x10B981` duplicates `FondationPalette.doneGreen`.
- Impact: the same semantic color (warning amber, success green) renders as different shades. The palette cannot be themed or tuned in one place.
- Fix: map these to `FondationPalette` / `FStyle` tokens, and add tokens (for example `FStyle.mergedPurple`, `FStyle.rowTint.*`) where none exist.
- Confidence: high

#### [P3] Font size and corner radius scales are not standardized
- File: whole slice
- Evidence: 22 distinct `.system(size:)` values (106 × 12, 85 × 11, 60 × 12.5, 52 × 13, 43 × 11.5, plus 9, 9.5, 10, 10.5, 13.5, 17 and others). Corner radii are 4, 5, 6, 7, 8, 9, 10, 12, 16 and 18 (39 × 8, 22 × 10, 14 × 12). Some use `.continuous` and some do not. 46 `SFont.ui` calls sit next to raw `.system`.
- Impact: cards in neighbouring sheets look subtly different. The redesigned bot pages use 12 pt groups and 18 pt panels while the PR page uses 8 pt without `.continuous`.
- Fix: define a type scale (caption / footnote / body / title) and a radius scale (small 6, card 10, panel 14) in FondationKit `FStyle`, and migrate gradually.
- Confidence: high

### Bad practice

#### [P2] Per-line annotation work in the diff body, wrapped in AnyView
- File: `apple/Apps/FondationMac/Sources/PullRequestDetailPage.swift:1185-1205`, `:1209-1214`, `:2129-2131`
- Evidence: `lineAnnotations(f, l)` runs for every rendered line and filters every `reviewThreads` and `pendingLineComments` entry, then returns `AnyView`. `fileFooter` scans every line of the file for every thread. Each `PrDiffFileView` is an eager `VStack`, so a 3,000-line file evaluates all of this on every state change, including each keystroke in the composer (same view).
- Impact: typing in the PR composer, or hovering, gets sluggish on large PRs.
- Fix: precompute `[path: [lineKey: [thread]]]` once when `reviewThreads` changes, pass typed data instead of `AnyView`, and use `LazyVStack` for lines.
- Confidence: high

#### [P2] Diff transformations in body, built through a `try!` JSON round-trip
- File: `apple/Apps/FondationMac/Sources/PullRequestDetailPage.swift:2141` (`hunks` property), `PullRequestCodeExtras.swift:101-113`
- Evidence: `private var hunks: [DiffHunk] { hideWhitespace ? prHideWhitespace(file) : file.hunks }` is recomputed on every body pass. `prHideWhitespace` builds lines with `DiffLine(kind:...)`, which runs `try! JSONSerialization` plus `try! JSONDecoder().decode` per line.
- Impact: CPU cost on every render, and a crash if `DiffLine` ever gains a non-optional field (the `try!` would trap).
- Fix: add a public memberwise init to `DiffLine` / `DiffHunk` in FondationKit, and cache the whitespace-filtered hunks in state keyed by file and toggle.
- Confidence: high

#### [P2] Synchronous filesystem work in AddProjectSheet and ProjectIconGlyph bodies
- File: `apple/Apps/FondationMac/Sources/AddProjectSheet.swift:272` (`PaletteDirectories.list(query)` inside `localFolderBody`), `:154,163` (`pathExists` in `actionChip`); `ProjectIconPicker.swift:81` (`NSImage(contentsOfFile: p)` in `ProjectIconGlyph.body`)
- Evidence: a directory listing and `fileExists` run on every render and keystroke. A custom project icon is decoded from disk on every render of every sidebar or palette row that shows it.
- Impact: typing a path on a slow or network volume stalls the main thread. Sidebar scroll and hover re-read icon files.
- Fix: list directories in a debounced `.task(id: query)` into state, and cache decoded icons (`NSCache` keyed by path and mtime).
- Confidence: high

#### [P2] AddProjectSheet browses the Mac's disk even when connected to a remote environment
- File: `apple/Apps/FondationMac/Sources/AddProjectSheet.swift:458-468`, `:271-298`
- Evidence: `FileManager.default.contentsOfDirectory(atPath: dir)` and `fileExists` are local. `MacWorkspaceFolderSheet` (ThreadGoalMergeWorkspace.swift:300) uses the daemon's `api/sources/browse` for the same purpose.
- Impact: with a remote daemon, the palette shows the Mac's folders and "Add" / "Create & Add" decisions based on local paths, and the daemon gets paths that do not exist on its machine.
- Fix: use the daemon browse API when `store.baseURL` is not the local daemon (as `MacWorkspaceFolderSheet` does).
- Confidence: medium

#### [P3] Dead code in BotSettingsTab after the profile redesign
- File: `apple/Apps/FondationMac/Sources/BotSettingsTab.swift:36-38,85-111,155-256,69-74`
- Evidence: `BotSettingsTab` is only built with `parts: [.engine]` or `advancedParts` (BotProfile.swift:192,196). `.identity`, `.mode`, `.access`, `.channels` and `.proactive` are never passed. `identitySection`, `accessSection`, `addApp`, `addFolder`, `chooseFolder`, `newApp` / `newFolder` / `openApps` state and the two `NSWorkspace` observers stay alive. The observers recompute `runningApps()` on every app launch and quit, even on the Engine page.
- Impact: about 150 lines duplicated with `BotAccessPage` (BotProfile.swift:499-654: same `addApp`, `addFolder`, `chooseFolder`, toasts) that will drift apart, plus wasted work.
- Fix: delete the unused parts and move `addApp` / `addFolder` / folder validation into one `BotAccessActions` helper used by `BotAccessPage`.
- Confidence: high

#### [P3] Bot formatting logic copied verbatim between Mac and iPhone
- File: `apple/Apps/FondationMac/Sources/BotJournalTab.swift:233,242,110` vs `apple/Apps/FondationMobile/Sources/MobileBotJournalTab.swift:264,273,130`; `BotSettingsTab.swift:259,427` vs `MobileBotSettingsTab.swift:338,504`; `BotProactiveSettings.swift:19` vs `MobileBotProactiveSettings.swift:17`
- Evidence: `targetSummary`, `timeLabel`, `firstLine`, `scheduleSummary`, `folderKey` and the proactive `intervals` table are identical on both platforms. `BotStatusLine`, `BotIssue` and `BotApprovalQueue` already live in FondationKit.
- Impact: a copy change or bug fix (for example a new journal target key) must be made twice and will drift.
- Fix: move these pure functions to FondationKit (`BotJournalText`, `BotScheduleText`, `BotFolderPolicy`, `BotProactiveText.intervals`).
- Confidence: high

#### [P3] PullRequestDetailPage is a 2,291-line view with about 60 @State properties
- File: `apple/Apps/FondationMac/Sources/PullRequestDetailPage.swift:217-305`
- Evidence: a single struct owns header, tabs, composer, labels, reviewers, stack, checks, diff paging, line comments, threads, guide and polling. It uses tuple fields (`pr.0` ... `pr.6`, line 344) and stringly-typed modes (`"comment"`, `"review"`, `"summary"`).
- Impact: any state change invalidates the whole page (see the diff performance findings). Hard to test and easy to regress.
- Fix: split into `PrHeader`, `PrSummaryTab`, `PrCodeTab` (own diff state), `PrComposer` and an `@Observable PrDetailModel`. Replace the string modes with enums.
- Confidence: high

#### [P3] Expensive polling loops with no shared scheduler
- File: `PullRequestDetailPage.swift:328-333` (reload every 60 s, which also re-runs `loadStack` and fetches up to 100 open PRs across all projects, line 1901); `ThreadGoalMergeWorkspace.swift:72-77` (goal GET every 4 s per open thread, even with no goal); `RemoteDesktopRequests.swift:29` (2 s); `BotsStopHotkey.swift:58` (60 s); `BotPermissionsSheet.swift:68` (2 s); `BotTodayTab.swift:52-56` (20 s) plus `BotProactiveStore.startPolling` (60 s); `AutomationsSidebarSection.swift:58-62` (30 s); `AutomationPage.swift:59-66` (5-20 s)
- Evidence: independent `while !Task.isCancelled { ...; sleep }` loops.
- Impact: constant network chatter and wakeups (battery). The PR header spinner (`busy || loading`) flickers every minute, and the stack popover flips to "Checking the stack…" every minute.
- Fix: back off when the window is not key, skip `loadStack` on polls (only on open and after merges), and drive the goal banner from shell events instead of a 4 s poll.
- Confidence: high

#### [P3] Raw `URLSession.shared` calls bypass the store transport
- File: `ThreadGoalMergeWorkspace.swift` (8 calls), `PullRequestCodeExtras.swift` (4), `PullRequestReviewThreads.swift` (2), `W4DiffPRSheets.swift:44`, `BotJournalTab.swift:295`
- Evidence: the store sends requests through `daemonData(for:)` (LocalDaemonAuth plus its session configuration). These helpers build URLRequests by hand, with no token, no shared timeout and no 401 handling. Errors are shown as raw response bodies (for example `ToastCenter.shared.show(.error, "Couldn't merge back", description: String(data: body))`).
- Impact: if the daemon starts requiring the API token on these routes (it already does for bot writes), these features break silently. Users also see JSON blobs in toasts.
- Fix: add `store.request(_:)` and `store.post(_:body:)` helpers in FondationKit and decode `{ "error": ... }` into a readable message.
- Confidence: medium

#### [P3] QuitShortcutGuard keyUp branch is dead
- File: `apple/Apps/FondationMac/Sources/QuitShortcutGuard.swift:67-68`
- Evidence: `cancelHold()` sets `holdTimer = nil`, then `return holdTimer == nil ? e : nil` always returns `e`.
- Impact: none today, but the condition suggests an intent (swallow the keyUp while holding) that is not implemented.
- Fix: capture `let wasHolding = holdTimer != nil` before `cancelHold()`, or simplify to `return e`.
- Confidence: high

#### [P3] Static app-name and icon caches never invalidate
- File: `apple/Apps/FondationMac/Sources/BotPage.swift:428-458` (`MacBotApps.missing`), `BotSettingsTab.swift:283` (`appNames`)
- Evidence: `if url == nil { missing.insert(bundleId) }` is kept for the life of the process.
- Impact: in Apps & folders, an app installed after the first lookup keeps "Not installed on this Mac" and a generic tile until the app restarts.
- Fix: clear `missing` on `NSWorkspace.didLaunchApplicationNotification` (already observed in `BotAccessPage`), or on page appear.
- Confidence: high

#### [P3] Linked-PR storage key duplicated
- File: `apple/Apps/FondationMac/Sources/W4DiffPRSheets.swift:11-19` and `PullRequestDetailPage.swift:1613-1617`
- Evidence: both build `"fondation.linkedPRs.\(threadId)"` and read or write UserDefaults separately (and FondationKit `PullRequestsView` uses the same key, per the comment).
- Impact: three writers of one key with slightly different encodings risk divergence. The links are also local to this Mac only.
- Fix: use `ThreadLinkedPullRequests` everywhere (moved into FondationKit).
- Confidence: high

#### [P3] Release builds keep test launch hooks outside `#if DEBUG`
- File: `GitActions.swift:41-45,90-93` (`FONDATION_GIT_TEST`, `FONDATION_OPEN_MENU`, `FONDATION_GIT_DIALOG`), `PullRequestDetailPage.swift:229` (`FONDATION_PR_TAB`), `BotPage.swift:105` (`FONDATION_BOT_PAGE`), `NewBotSheet.swift:101` (`FONDATION_BOTS_SHEET`), `WorktreeLayoutApproval.swift:22` (`FONDATION_EPHEMERAL_APPROVALS`)
- Evidence: `ProcessInfo.processInfo.environment[...]` reads in production code paths. `BotEngineSection.swift` and the snapshot files wrap theirs in `#if DEBUG`.
- Impact: `FONDATION_GIT_TEST=norepo` or `FONDATION_EPHEMERAL_APPROVALS=1` changes real behavior in shipped builds (approvals not persisted, fake git state).
- Fix: wrap them in `#if DEBUG`, like `BotEngineSection`.
- Confidence: high

#### [P3] Em dash characters in UI strings (project writing rule)
- File: `apple/Apps/FondationMac/Sources/BotTodayTab.swift:174`, `AutomationPage.swift:357`
- Evidence: `?? "—"` used as the empty value.
- Impact: breaks the repo's "never em dash" rule. It reads as a missing value rather than "Not scheduled".
- Fix: use "Not set" / "None", or an en-dash-free placeholder such as "Off".
- Confidence: high

#### [P3] Today off card hardcodes "every 30 minutes"
- File: `apple/Apps/FondationMac/Sources/BotTodayTab.swift:69`
- Evidence: `"A proactive bot checks in on its own every 30 minutes, outside quiet hours..."`, while the interval is configurable (15 min to 4 h) and templates set their own value.
- Impact: the copy can contradict what turning it on will actually do.
- Fix: use `BotProactiveText.interval(settings.heartbeatMinutes)` from the feed or template.
- Confidence: medium

#### [P3] Stop hotkey fires without debounce
- File: `apple/Apps/FondationMac/Sources/BotsStopHotkey.swift:209-212`
- Evidence: `fire()` runs `Task { await stopAll() }` per hot-key event.
- Impact: a double press sends `stop-all` twice and plays two sounds and two toasts. This is harmless but noisy during an emergency stop.
- Fix: ignore presses while a stop is in flight.
- Confidence: high

#### [P3] BotsSheetHost route can be taken by a non-key window
- File: `apple/Apps/FondationMac/Sources/NewBotSheet.swift:88-95`
- Evidence: every main window's host observes `router.pending`, and the first to run `take()` wins. `request()` brings the key window forward, but which host consumes the route is not tied to that window.
- Impact: with two main windows, "New bot…" from the menu bar can open the sheet on the background window.
- Fix: include the target window identity in the route, or only take routes when `NSApp.keyWindow` is this host's window.
- Confidence: medium

### Accessibility

#### [P2] Diff lines expose only their text to VoiceOver
- File: `apple/Apps/FondationMac/Sources/PullRequestDetailPage.swift:2264-2265`, `:2231-2232`
- Evidence: `.accessibilityElement(children: .combine).accessibilityLabel(l.content)`
- Impact: VoiceOver users cannot tell added, removed or context lines apart, or hear line numbers. A diff review is not possible without sight.
- Fix: use a label like "Added, line 42: <content>" (and "Removed, old line 40"), with `.accessibilityValue` for the side.
- Confidence: high

#### [P2] Automation weekday buttons read "S", "T" with no day names
- File: `apple/Apps/FondationMac/Sources/AutomationPage.swift:708-716`
- Evidence: `ForEach(["S","M","T","W","T","F","S"]) { Button { ... } label: { Text(d) } }` with no `accessibilityLabel` or selected trait.
- Impact: VoiceOver reads "S, button" twice and "T, button" twice, with no on or off state.
- Fix: `.accessibilityLabel(Calendar.current.weekdaySymbols[i])` and `.accessibilityAddTraits(weekdays.contains(i) ? .isSelected : [])`.
- Confidence: high

#### [P2] Apps & folders rows fold the Remove button into the row element
- File: `apple/Apps/FondationMac/Sources/BotProfile.swift:691`
- Evidence: `BotAccessRow` has `.accessibilityElement(children: .combine)` around a row that contains `Button("Remove \(title)")`.
- Impact: VoiceOver presents one element, and the Remove action is only reachable through the context menu (if the user knows about it). The "Not installed" warning is merged into one long label.
- Fix: use `.contain`, or keep `.combine` and add `.accessibilityAction(named: "Remove") { remove() }`.
- Confidence: medium

#### [P3] Today and Automation tab bars expose plain buttons, not tabs
- File: `apple/Apps/FondationMac/Sources/AutomationPage.swift:122-139`
- Evidence: the custom underline tab buttons only add `.isSelected`. There is no tab-group container or keyboard switching (⌘1…⌘5).
- Impact: keyboard and VoiceOver users have to tab through each button, and there is no shortcut parity with the PR page tabs.
- Fix: wrap them in an accessibility container labelled "Automation sections" and add `.keyboardShortcut("1"...)`.
- Confidence: medium

### Cross-cutting patterns

- **Fire-and-forget `Task {}` with no error path.** 134 `Task {` sites in this slice. Several APIs return `Void` and swallow failures (`respondApproval`, `gitPush`, `resumeAllBots` in the menu bar, automation `stopNight` / `setAllStopped`), so the UI cannot report failures. This causes the stuck approval panel, the false Commit & push success and the permanently hidden Today card.
- **`busy` set inside the Task.** `PullRequestDetailPage.run`, `BotProfile` / `BotThreadIssueBar` "Resume all" and `BotTodayTab.enable` set `busy = true` inside the Task, which leaves a one-runloop double-submit window. `MacBotApprovalPanel`, `BotsRoomSheet.save` and `BotTeamSettingsContent.set` do it correctly (synchronous guard).
- **Inconsistent helper-input guard.** `HelperEventGuard.ignoresCurrentEvent()` is checked once in this slice (`BotPage.swift:378`), but approval-like actions exist in the Today tab, the menu bar ("Resume") and Settings. It should be part of one shared "answer approval" function in FondationKit.
- **Uncoordinated polling.** At least 10 independent sleep loops or timers in this slice (2 s, 4 s, 5-20 s, 20 s, 30 s, 60 s), with no app-active or window-key throttling.
- **Theme drift.** 52 `FStyle.hex(0x…)` literals, 3 different error-red tokens (16 / 10 / 10 uses), 22 font sizes, 11 corner radius values, and a mix of `SFont.ui` (46) with `.system(size:)`. The new Bots pages add their own palette (`BotRowTint`, `BotProactiveStyle.pink`, `BotPanelButtonStyle`) rather than extending `FStyle`.
- **Duplicated sidebar row chrome.** `BotSidebarRow`, `TeamRoomSidebarRow` and `AutomationSidebarRow` repeat the same 30 pt height, 8 pt radius, `0.08/0.07/0.04` fill, hover state and padding. They should share one `SidebarNavRowStyle`.
- **Mac and iOS logic duplication.** About 6 pure bot formatting and policy functions are copied byte for byte between `FondationMac` and `FondationMobile`. FondationKit already hosts the sibling helpers.
- **Body-time computation.** Filesystem listing, image decoding, diff filtering and JSON round-trips all run inside view bodies (AddProjectSheet, ProjectIconGlyph, PrDiffFileView, `lineAnnotations`).
- **Test hooks in production.** 11 `environment["FONDATION_…"]` reads in this slice. Only some are behind `#if DEBUG`.

### Strengths

- The redesigned Bots pages are carefully built: one shared `BotPageNav` drives the back button, Escape and header title consistently. Missing-bot, loading and permission-issue states all exist. `BotSettingsWriter` serializes PATCHes against a fresh copy so quick edits never undo each other.
- Good accessibility baseline: 155 `accessibilityLabel`s in this slice, `.isSelected` traits on rows, tiles and templates, header traits on section titles, and combined labels on status lines.
- Concurrency hygiene is better than average in places: `BotJournalTab` uses a generation counter to drop stale pages, `BotTeamSettingsSection` scopes state with `.id(bot.id)` to avoid cross-bot writes, and `BotsStopHotkey` handles hot-key conflicts with SnapShots and reports them.
- Memory and USER.md editors use ETag / If-Match with a clear conflict UI (Copy my text / Reload / Overwrite). That is a solid pattern for user-editable files the bot also writes.
- Destructive actions (Delete bot, Full access, Remove checkout, Delete automation, merge stack) consistently go through confirmations with explicit copy.
