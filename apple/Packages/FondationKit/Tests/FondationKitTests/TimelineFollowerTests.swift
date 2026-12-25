#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import FondationKit

/// The reader and the end of the chat (#30), with wheel events in a real scroll view.
@MainActor @Suite(.serialized) struct TimelineFollowerTests {
    enum Wheel: String, CaseIterable, Sendable {
        /// A mouse wheel with notches, a trackpad with its phases, events in points without a phase.
        case notches, trackpad, points
    }

    @MainActor @Observable final class Chat {
        var rows = 60
        var words = 1
        var thread = "a"
        var target: Int?
        @ObservationIgnored let follower = TimelineFollower()
        @ObservationIgnored var asked = 0
    }

    struct Page: View {
        let chat: Chat
        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach((100 - chat.rows)..<100, id: \.self) { i in
                            Text(verbatim: "row \(i) " + String(repeating: "The build passed and the notes are in the folder. ", count: 3 + i % 5))
                        }
                        Text(verbatim: String(repeating: "More words of the reply. ", count: chat.words))
                        Color.clear.frame(height: 110).id("bottom")
                    }
                    .scrollTargetLayout()
                    .padding(.vertical, 16)
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .alignment)
                .defaultScrollAnchor(.top, for: .sizeChanges)
                .id(chat.thread)
                .followsTimelineEnd(chat.follower, threadId: chat.thread, scrollToEnd: { proxy.scrollTo("bottom", anchor: .bottom) },
                                    earlier: { chat.asked += 1 })
                .keepsReaderPosition(threadId: chat.thread)
                .onChange(of: chat.target) { _, row in
                    guard let row else { return }
                    chat.follower.jump()
                    withAnimation { proxy.scrollTo(row, anchor: .center) }
                }
            }
            .frame(width: 700, height: 600)
        }
    }

    /// The page in a window behind the wallpaper: a scroll view takes wheel events only on a screen.
    @MainActor private struct Shown {
        let chat: Chat
        let window: NSWindow
        let scroll: NSScrollView
        var offset: CGFloat { scroll.contentView.bounds.minY }
        var distance: CGFloat { (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.maxY }
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    private static func pause(_ ms: Int) async throws { try await Task.sleep(for: .milliseconds(ms)) }

    private static func show(rows: Int = 60) async throws -> Shown {
        let chat = Chat()
        chat.rows = rows
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        let host = NSHostingView(rootView: Page(chat: chat))
        window.contentView = host
        window.orderBack(nil)
        try await pause(600)
        return Shown(chat: chat, window: window, scroll: try #require(scrollView(in: host)))
    }

    private static func event(_ wheel: Wheel, _ dy: Int32, phase: Int64 = 0) throws -> NSEvent {
        let e = try #require(CGEvent(scrollWheelEvent2Source: nil, units: wheel == .notches ? .line : .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0))
        if wheel == .trackpad { e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase) }
        return try #require(NSEvent(cgEvent: e))
    }

    /// One gesture. `up` over 0 goes to older messages. Returns the longest way back against the gesture.
    @discardableResult
    private static func scroll(_ page: Shown, _ wheel: Wheel, _ gesture: [(up: Bool, events: Int)]) async throws -> CGFloat {
        var worst: CGFloat = 0
        if wheel == .trackpad { page.scroll.scrollWheel(with: try event(wheel, 0, phase: 1)) }
        for part in gesture {
            var top = page.offset
            for _ in 0..<part.events {
                let dy: Int32 = wheel == .notches ? 1 : 15
                page.scroll.scrollWheel(with: try event(wheel, part.up ? dy : -dy, phase: 2))
                try await pause(wheel == .notches ? 40 : 8)
                if part.up { worst = max(worst, page.offset - top); top = min(top, page.offset) }
            }
        }
        if wheel == .trackpad { page.scroll.scrollWheel(with: try event(wheel, 0, phase: 4)) }
        try await pause(500)
        return worst
    }

    @Test(.enabled(if: NSScreen.main != nil), arguments: Wheel.allCases)
    func aReaderWhoCameBackToTheEndScrollsUpAgain(_ wheel: Wheel) async throws {
        let page = try await Self.show()
        defer { page.window.orderOut(nil) }
        for round in 1...2 {
            let start = page.offset
            let back = try await Self.scroll(page, wheel, [(true, 40)])
            #expect(start - page.offset > 350, "round \(round): \(Int(start - page.offset)) pt up")
            #expect(back < 2, "round \(round): the list went \(Int(back)) pt back to the end")
            #expect(!page.chat.follower.following)
            try await Self.scroll(page, wheel, [(false, 70)])
            #expect(page.distance <= 17, "round \(round): \(Int(page.distance)) pt from the end")
            #expect(page.chat.follower.following)
        }
    }

    @Test(.enabled(if: NSScreen.main != nil), arguments: Wheel.allCases)
    func aReplyThatGrowsDoesNotHoldTheReader(_ wheel: Wheel) async throws {
        let page = try await Self.show()
        defer { page.window.orderOut(nil) }
        let words = Task { @MainActor in
            while !Task.isCancelled { page.chat.words += 1; try await Self.pause(50) }
        }
        defer { words.cancel() }
        for round in 1...2 {
            // Down to the end and up again, the second time in one gesture.
            let start = page.offset
            let back = try await Self.scroll(page, wheel, round == 1 ? [(true, 40)] : [(false, 10), (true, 40)])
            #expect(start - page.offset > 150, "round \(round): \(Int(start - page.offset)) pt up")
            #expect(back < 2, "round \(round): the list went \(Int(back)) pt back to the end")
            page.chat.follower.follow()
            try await Self.scroll(page, wheel, [(false, 120)])
        }
        // Nobody scrolls: the list stays at its end.
        try await Self.pause(400)
        #expect(page.chat.follower.following)
        #expect(page.distance <= 17, "\(Int(page.distance)) pt from the end")
    }

    @Test func aJumpToARowLeavesTheEndAndStaysThere() async throws {
        let page = try await Self.show()
        defer { page.window.orderOut(nil) }
        page.chat.target = 60
        try await Self.pause(900)
        #expect(page.distance > 1000, "\(Int(page.distance)) pt from the end")
        #expect(!page.chat.follower.following)
        let place = page.offset
        page.chat.words += 40
        try await Self.pause(400)
        #expect(abs(page.offset - place) < 1, "a reply that grows moved the reader")
    }

    @Test func growthIsFollowedAlsoWhenTheChatPassesTheHeightOfItsWindow() async throws {
        let page = try await Self.show(rows: 2)
        defer { page.window.orderOut(nil) }
        for step in 1...8 {
            page.chat.words += 40
            try await Self.pause(120)
            // A chat shorter than its window stands at the bottom of it.
            #expect(abs(page.distance) <= 17, "step \(step): \(Int(page.distance)) pt from the end, offset \(Int(page.offset))")
        }
        #expect(page.offset > 0)
    }

    @Test func aChatThatDoesNotFillItsWindowAsksForEarlierTurnsOnce() async throws {
        let page = try await Self.show(rows: 2)
        defer { page.window.orderOut(nil) }
        #expect(page.chat.asked == 1)
        page.chat.rows = 14
        try await Self.pause(400)
        #expect(page.chat.asked == 1, "the window is full, the reader is at the end")
        #expect(abs(page.distance) <= 17)
    }

    @Test(.enabled(if: NSScreen.main != nil))
    func theFirstRowsOfAChatOfShortTurnsAreFollowedByEarlierOnes() async throws {
        let page = try await Self.show(rows: 14)
        defer { page.window.orderOut(nil) }
        #expect(page.chat.asked == 0, "a chat that opens at its end keeps its few rows")
        try await Self.scroll(page, .trackpad, [(true, 6)])
        #expect(page.chat.asked == 1, "one step, not one for each event")
    }
}

/// The steps of the follower without a view.
@MainActor @Suite struct TimelineFollowerStepTests {
    private func g(_ offset: CGFloat, _ height: CGFloat, container: CGFloat = 1000) -> TimelineFollowRule.Geometry {
        .init(offset: offset, height: height, container: container)
    }

    @Test func aMoveOfTheReaderNearTheEndAsksForNothing() {
        let follower = TimelineFollower()
        follower.phaseScrolls = true
        #expect(follower.changed(from: g(8900, 10000), to: g(8955, 10000)) == .none)
        #expect(follower.changed(from: g(8955, 10000), to: g(8970, 10000)) == .none)
        #expect(follower.following)
    }

    @Test func growthWaitsForAReaderWhoMovesUpALittle() {
        let follower = TimelineFollower()
        follower.phaseScrolls = true
        #expect(follower.changed(from: g(9000, 10000), to: g(8970, 10000)) == .none)
        #expect(follower.changed(from: g(8970, 10000), to: g(8970, 10040)) == .none)
        follower.phaseScrolls = false
        #expect(follower.gestureEnded())
        #expect(!follower.gestureEnded())
    }

    @Test func aRestingFingerAtTheEndStillGetsTheGrowth() {
        let follower = TimelineFollower()
        follower.phaseScrolls = true
        #expect(follower.changed(from: g(8970, 10000), to: g(9000, 10000)) == .none)
        #expect(follower.changed(from: g(9000, 10000), to: g(9000, 10040)) == .move)
        follower.phaseScrolls = false
        #expect(!follower.gestureEnded())
        #expect(follower.changed(from: g(9040, 10040), to: g(9040, 10080)) == .scrollTo)
    }

    @Test func anotherChatFollowsItsEnd() {
        let follower = TimelineFollower()
        follower.phaseScrolls = true
        _ = follower.changed(from: g(9000, 10000), to: g(5000, 10000))
        #expect(!follower.following)
        follower.reset()
        #expect(follower.following)
    }
}
#endif
