import Foundation
import Testing
@testable import FondationKit

/// "Tool calls in chat" and "Response streaming" (TimelineDisplayPrefs.swift).
struct TimelineDisplayPrefsTests {
    static func item(_ id: String, run: String = "r1", _ kind: [String: Any]) -> TurnItem {
        let o: [String: Any] = ["id": id, "thread_id": "t1", "run_id": run, "ordinal": 1,
                                "created_at_ms": 0, "updated_at_ms": 0, "kind": kind]
        return try! JSONDecoder().decode(TurnItem.self, from: try! JSONSerialization.data(withJSONObject: o))
    }

    static let items: [TurnItem] = [
        item("u", ["type": "user_message", "text": "Go"]),
        item("think", ["type": "reasoning", "text": "Hmm"]),
        item("ok", ["type": "command_execution", "command_id": "c1", "command": "ls", "exit_code": 0]),
        item("ko", ["type": "command_execution", "command_id": "c2", "command": "make", "exit_code": 2]),
        item("note", ["type": "assistant_message", "text": "Looking"]),
        item("edit", ["type": "file_change", "path": "a.swift", "added": 1, "removed": 0, "status": "modified"]),
        item("ask", ["type": "approval_request", "request_id": "q"]),
        item("final", ["type": "assistant_message", "text": "Done"]),
    ]

    @Test func showAllKeepsEverything() {
        #expect(TimelineToolCallFilter.visible(Self.items, mode: .showAll, workingRunId: nil).map(\.id) == Self.items.map(\.id))
    }

    @Test func hideSuccessfulKeepsFailuresAndMessages() {
        let ids = TimelineToolCallFilter.visible(Self.items, mode: .hideSuccessful, workingRunId: nil).map(\.id)
        #expect(ids == ["u", "think", "ko", "note", "ask", "final"])
    }

    @Test func hideSuccessfulKeepsTheCommandStillRunning() {
        let running = Self.item("run", ["type": "command_execution", "command_id": "c3", "command": "sleep 9"])
        #expect(TimelineToolCallFilter.visible([running], mode: .hideSuccessful, workingRunId: "r1").count == 1)
        #expect(TimelineToolCallFilter.visible([running], mode: .hideSuccessful, workingRunId: nil).isEmpty)
    }

    @Test func zenShowsOnlyFinalAnswersAndWhatNeedsTheUser() {
        let ids = TimelineToolCallFilter.visible(Self.items, mode: .zen, workingRunId: nil).map(\.id)
        #expect(ids == ["u", "ask", "final"])
    }

    @Test func storedValuesFallBackToDefaults() {
        #expect(ToolCallsInChat(stored: nil) == .showAll)
        #expect(ToolCallsInChat(stored: "zen") == .zen)
        #expect(ResponseStreaming(stored: nil) == .live)
        #expect(ResponseStreaming(stored: "bogus") == .live)
        #expect(ResponseStreaming(stored: "paragraph") == .paragraph)
        #expect(ResponseStreaming(stored: "turn") == .turn)
    }

    /// The Mac shows a streaming reply as it arrives by default, like the iPhone: a reply that is one long
    /// paragraph ("Step 1 done. Step 2 done.") showed nothing under the old `paragraph` default.
    @Test func liveModeShowsStreamedTextAsItArrives() {
        let oneParagraph = "Step 1 done. Step 2 done. Step 3 do"
        #expect(ResponseStreaming(stored: nil).visibleText(oneParagraph) == oneParagraph)
        #expect(ResponseStreaming.paragraph.visibleText(oneParagraph) == "", "paragraph mode still waits for a finished paragraph")
    }

    @Test func turnModeShowsNothingWhileStreaming() {
        #expect(ResponseStreaming.turn.visibleText("Hello\n\nWorld") == "")
    }

    @Test func paragraphModeShowsFinishedParagraphs() {
        #expect(ResponseStreaming.finishedBlocks("Hello wor") == "")
        #expect(ResponseStreaming.finishedBlocks("First one.\n\nSecond") == "First one.")
        #expect(ResponseStreaming.finishedBlocks("A\n\nB\n\nC") == "A\n\nB")
    }

    @Test func paragraphModeWaitsForTheClosingFence() {
        let open = "Intro.\n\n```swift\nlet a = 1\n\nlet b = 2\n"
        #expect(ResponseStreaming.finishedBlocks(open) == "Intro.")
        let closed = open + "```\nAfter"
        #expect(ResponseStreaming.finishedBlocks(closed) == "Intro.\n\n```swift\nlet a = 1\n\nlet b = 2\n```")
    }
}

/// "Diff colors" (DiffColors.swift).
struct DiffColorChoiceTests {
    @Test func storedChoiceSelectsTheColors() {
        #expect(DiffColorChoice(stored: nil) == .redGreen)
        #expect(DiffColorChoice(stored: "bogus") == .redGreen)
        let blue = DiffColorChoice(stored: "blue-orange")
        #expect(blue == .blueOrange)
        #expect(blue.addedHex == 0x3B82F6 && blue.removedHex == 0xF97316)
        #expect(DiffColorChoice.redGreen.addedHex == 0x7DCA96 && DiffColorChoice.redGreen.removedHex == 0xE5646B)
    }
}

/// Pull request links and proactive panels (PullRequestLinks.swift).
struct PullRequestLinksTests {
    @Test func findsThePullRequestNumberOfHostLinks() {
        #expect(PullRequestLinks.number(in: URL(string: "https://github.com/o/r/pull/42")!) == 42)
        #expect(PullRequestLinks.number(in: URL(string: "https://github.com/o/r/pull/42/files#diff")!) == 42)
        #expect(PullRequestLinks.number(in: URL(string: "https://gitlab.com/g/r/-/merge_requests/7")!) == 7)
        #expect(PullRequestLinks.number(in: URL(string: "https://github.com/o/r/issues/42")!) == nil)
        #expect(PullRequestLinks.number(in: URL(string: "https://github.com/pull/42")!) == nil)
        #expect(PullRequestLinks.number(in: URL(string: "file:///o/r/pull/42")!) == nil)
    }

    @Test func linkedPullRequestComesFirstThenLargeEdits() {
        #expect(ProactivePanels.panel(hasLinkedPullRequest: true, files: 0, lines: 0) == .pullRequest)
        #expect(ProactivePanels.panel(hasLinkedPullRequest: false, files: 3, lines: 4) == .changes)
        #expect(ProactivePanels.panel(hasLinkedPullRequest: false, files: 1, lines: 50) == .changes)
        #expect(ProactivePanels.panel(hasLinkedPullRequest: false, files: 2, lines: 49) == nil)
    }

    @Test func theFirstEditOfTheRunningTurnCounts() {
        let edit = TimelineDisplayPrefsTests.item("a", ["type": "file_change", "path": "a", "added": 1, "removed": 0, "status": "modified"])
        let reply = TimelineDisplayPrefsTests.item("b", run: "r2", ["type": "assistant_message", "text": "Hi"])
        #expect(ProactivePanels.edits([edit], runId: "r1"))
        #expect(!ProactivePanels.edits([edit, reply], runId: "r2")) // an earlier turn's edit
        #expect(!ProactivePanels.edits([], runId: "r1"))
        // A media names its tool as its run (#29): it does not end the turn.
        let sent = TimelineDisplayPrefsTests.item("m", run: "media_send", ["type": "media", "media": [[String: Any]]()])
        #expect(ProactivePanels.edits([edit, sent], runId: "r1"))
    }

    @Test func countsTheRunsFileChanges() {
        let items = [
            TimelineDisplayPrefsTests.item("a", ["type": "file_change", "path": "a", "added": 10, "removed": 2, "status": "modified"]),
            TimelineDisplayPrefsTests.item("b", ["type": "file_change", "path": "a", "added": 1, "removed": 0, "status": "modified"]),
            TimelineDisplayPrefsTests.item("c", run: "r2", ["type": "file_change", "path": "b", "added": 99, "removed": 0, "status": "added"]),
        ]
        let c = ProactivePanels.changes(of: items, runId: "r1")
        #expect(c.files == 1 && c.lines == 13)
    }
}

/// "Open subagents and side chats in" (ChildThreadPlacement).
struct ChildThreadPlacementTests {
    @Test func panelIsTheDefaultForChildren() {
        #expect(ChildThreadPlacement.placement(stored: nil, isChild: true, isSideChat: false, commandHeld: false) == .subagentsPanel)
        #expect(ChildThreadPlacement.placement(stored: "panel", isChild: true, isSideChat: true, commandHeld: false) == .sideChatPanel)
    }

    @Test func mainViewForOtherThreadsCommandClickOrTheMainChoice() {
        #expect(ChildThreadPlacement.placement(stored: "panel", isChild: false, isSideChat: false, commandHeld: false) == .mainView)
        #expect(ChildThreadPlacement.placement(stored: "panel", isChild: true, isSideChat: false, commandHeld: true) == .mainView)
        #expect(ChildThreadPlacement.placement(stored: "main", isChild: true, isSideChat: true, commandHeld: false) == .mainView)
    }
}

/// "Time format" (TimestampFormat.swift).
struct TimestampFormatTests {
    static let us = Locale(identifier: "en_US")
    static let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-14 14:05:09 UTC, a Monday.
    static let date = Date(timeIntervalSince1970: 1_797_257_109)

    @Test func forcedClocksIgnoreTheLocale() {
        #expect(TimestampFormat.twelveHour.time(Self.date, locale: Self.us, timeZone: Self.utc) == "2:05\u{202F}PM")
        #expect(TimestampFormat.twentyFourHour.time(Self.date, locale: Self.us, timeZone: Self.utc) == "14:05")
        #expect(TimestampFormat.twentyFourHour.weekdayTime(Self.date, locale: Self.us, timeZone: Self.utc) == "Mon 14:05")
        #expect(TimestampFormat.twelveHour.time(Self.date, locale: Locale(identifier: "fr_FR"), timeZone: Self.utc).contains("2:05"))
    }

    @Test func localeFollowsTheLocaleClock() {
        #expect(TimestampFormat.locale.time(Self.date, locale: Self.us, timeZone: Self.utc) == "2:05\u{202F}PM")
        #expect(TimestampFormat.locale.time(Self.date, locale: Locale(identifier: "fr_FR"), timeZone: Self.utc) == "14:05")
        #expect(TimestampFormat(stored: nil) == .locale)
        #expect(TimestampFormat(stored: "24h") == .twentyFourHour)
    }
}

/// Screen reader announcements and window title (ScreenReaderStatus.swift).
struct ScreenReaderStatusTests {
    typealias I = TimelineDisplayPrefsTests

    @Test func statusAndTitle() {
        #expect(ScreenReaderStatus.status(runKind: "running", pendingApprovals: 1, pendingRequestKind: nil) == "Needs approval")
        #expect(ScreenReaderStatus.status(runKind: "awaiting_input", pendingApprovals: 0, pendingRequestKind: nil) == "Needs input")
        #expect(ScreenReaderStatus.status(runKind: "completed", pendingApprovals: 0, pendingRequestKind: nil) == nil)
        #expect(ScreenReaderStatus.windowTitle(status: "Needs approval", threadTitle: "Fix login") == "Needs approval - Fix login")
        #expect(ScreenReaderStatus.windowTitle(status: nil, threadTitle: "Fix login") == "Fix login")
    }

    @Test func statusModeSaysOnlyTransitions() {
        let s = ScreenReaderStatus.announcements(oldStatus: nil, newStatus: "Working", oldItems: [], newItems: [], mode: .status)
        #expect(s == ["Agent started"])
        let end = ScreenReaderStatus.announcements(oldStatus: "Working", newStatus: nil, oldItems: [], newItems: I.items, mode: .status)
        #expect(end == ["Agent finished"])
        #expect(ScreenReaderStatus.announcements(oldStatus: nil, newStatus: "Working", oldItems: [], newItems: [], mode: .off).isEmpty)
    }

    @Test func messagesAndStepsFollowTheMode() {
        let old = Array(I.items.prefix(1))
        let messages = ScreenReaderStatus.announcements(oldStatus: "Working", newStatus: "Working", oldItems: old, newItems: I.items, mode: .statusAndMessages)
        #expect(messages == ["Looking", "Done"])
        let all = ScreenReaderStatus.announcements(oldStatus: "Working", newStatus: "Working", oldItems: old, newItems: I.items, mode: .everything)
        #expect(all == ["Ran ls", "Ran make", "Looking", "Edited a.swift", "Done"])
    }
}

/// Mac text size and fonts (AppFonts.swift).
struct AppFontsTests {
    static func defaults(_ values: [String: Any]) -> UserDefaults {
        let d = UserDefaults(suiteName: "AppFontsTests.\(UUID().uuidString)")!
        for (k, v) in values { d.set(v, forKey: k) }
        return d
    }

    @Test func unsetKeysKeepEachViewsDefault() {
        let f = AppFonts.load(Self.defaults([:]))
        #expect(f.textScale == 1)
        #expect(f.codeSize(11.5) == 11.5)
        #expect(f.terminal.family.isEmpty && f.terminal.size == 12)
    }

    @Test func textAndCodeSizesScale() {
        let f = AppFonts.load(Self.defaults([AppFonts.textSizeKey: 20, AppFonts.codeSizeKey: 15, AppFonts.monoFamilyKey: "Menlo"]))
        #expect(f.textScale == 1.25)
        #expect(f.codeSize(13) == 15)
        #expect(f.terminal.family == "Menlo" && f.terminal.size == 14)
    }

    @Test func separateFontsGiveTheTerminalItsOwnFont() {
        let f = AppFonts.load(Self.defaults([AppFonts.separateKey: true, AppFonts.monoFamilyKey: "Menlo",
                                             AppFonts.terminalSizeKey: 16]))
        #expect(f.terminal.family == "Menlo" && f.terminal.size == 16)
        let g = AppFonts.load(Self.defaults([AppFonts.separateKey: true, AppFonts.terminalFamilyKey: "Courier"]))
        #expect(g.terminal.family == "Courier" && g.terminal.size == 12)
    }
}

@Suite struct GlassOpacityTests {
    @Test func defaultKeepsSystemGlass() {
        #expect(GlassOpacity.style(GlassOpacity.standard) == .regular)
        #expect(GlassOpacity.style(60) == .regular)
    }

    @Test func lowValuesUseClearGlass() {
        #expect(GlassOpacity.style(40) == .clear)
        #expect(GlassOpacity.style(59) == .clear)
    }

    @Test func highValuesAddABacking() {
        #expect(GlassOpacity.style(90) == .backed(0.45))
        #expect(GlassOpacity.style(100) == .backed(0.9))
        #expect(GlassOpacity.style(150) == .backed(0.9))
    }
}

@Suite struct BrowserDefaultsTests {
    static func defaults(_ name: String, _ values: [String: Any]) -> UserDefaults {
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        for (k, v) in values { d.set(v, forKey: k) }
        return d
    }

    @Test func unsetKeysKeepTheBuiltInTab() {
        let d = Self.defaults("BrowserDefaultsTests.empty", [:])
        #expect(BrowserDefaults.viewport(d) == nil)
        #expect(BrowserDefaults.zoom(d) == 1)
        #expect(BrowserDefaults.dark(app: true, d))
        #expect(!BrowserDefaults.dark(app: false, d))
        #expect(BrowserDefaults.recordingFps(d) == 30)
    }

    @Test func savedValuesApply() {
        let d = Self.defaults("BrowserDefaultsTests.set", [
            BrowserDefaults.viewportKey: "iphone-se", BrowserDefaults.viewportWKey: 375, BrowserDefaults.viewportHKey: 667,
            BrowserDefaults.zoomKey: "1.25", BrowserDefaults.appearanceKey: "light", BrowserDefaults.recordingFpsKey: "60",
        ])
        #expect(BrowserDefaults.viewport(d) == CGSize(width: 375, height: 667))
        #expect(BrowserDefaults.zoom(d) == 1.25)
        #expect(!BrowserDefaults.dark(app: true, d))
        #expect(BrowserDefaults.recordingFps(d) == 60)
    }

    @Test func zoomStaysInTheBrowserRange() {
        #expect(BrowserDefaults.zoom(Self.defaults("BrowserDefaultsTests.z1", [BrowserDefaults.zoomKey: "5"])) == 3)
        #expect(BrowserDefaults.zoom(Self.defaults("BrowserDefaultsTests.z2", [BrowserDefaults.zoomKey: ".25"])) == 0.3)
    }
}

@Suite struct AppFontsMarkdownStyleTests {
    @Test func mathIsOnUntilTurnedOff() {
        let d = UserDefaults(suiteName: "AppFontsMarkdownStyleTests")!
        d.removePersistentDomain(forName: "AppFontsMarkdownStyleTests")
        #expect(AppFonts.load(d).markdownStyle == MarkdownTextStyle(renderMath: true))
        d.set(false, forKey: AppFonts.renderMathKey)
        d.set("Menlo", forKey: AppFonts.monoFamilyKey)
        d.set(15, forKey: AppFonts.codeSizeKey)
        #expect(AppFonts.load(d).markdownStyle == MarkdownTextStyle(monoName: "Menlo", codeSize: 15, renderMath: false))
    }
}
