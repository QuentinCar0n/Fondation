#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import FondationKit

/// Earlier turns that join a chat of short turns while the reader scrolls (#30): in a real scroll view, with rows
/// that really join and the place of each row on screen.
@MainActor @Suite(.serialized) struct TimelineEarlierTurnsTests {
    /// 41 short turns, a question and an answer each. The list starts with the newest 8 rows and gets 12 more a step.
    @MainActor @Observable final class Chat {
        static let all = 82
        var first = Chat.all - 8
        var target: String?
        @ObservationIgnored let follower = TimelineFollower()
        @ObservationIgnored var places: [Int: CGFloat] = [:]
        /// The wheel event at which each step was asked for.
        @ObservationIgnored var asked: [Int] = []
        @ObservationIgnored var event = 0
    }

    struct Page: View {
        let chat: Chat
        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if chat.first > 0 { Button("Show earlier turns") {}.buttonStyle(.plain).frame(maxWidth: .infinity) }
                        Text(verbatim: "Name of the project").frame(height: 24)
                        ForEach((chat.first..<Chat.all).map { "row \($0)" }, id: \.self) { row in
                            let i = Int(row.dropFirst(4)) ?? 0
                            Text(verbatim: row).frame(height: i.isMultiple(of: 2) ? 36 : 52 + CGFloat(i % 5) * 4)
                                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { chat.places[i] = $0 }
                                .onDisappear { chat.places[i] = nil }
                                .id(row)
                        }
                        Color.clear.frame(height: 110).id("bottom")
                    }
                    .scrollTargetLayout()
                    .padding(.vertical, 16)
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .alignment)
                .defaultScrollAnchor(.top, for: .sizeChanges)
                .followsTimelineEnd(chat.follower, threadId: "a", scrollToEnd: { proxy.scrollTo("bottom", anchor: .bottom) }, earlier: {
                    guard chat.first > 0 else { return false }
                    chat.asked.append(chat.event)
                    chat.first = max(0, chat.first - 12)
                    return true
                })
                .keepsReaderPosition(threadId: "a")
                .onChange(of: chat.target) { _, row in
                    guard let row else { return }
                    proxy.scrollTo(row, anchor: .bottom)
                }
            }
            .frame(width: 700, height: 600)
        }
    }

    private typealias Wheel = TimelineFollowerTests.Wheel

    @MainActor private struct Shown {
        let chat: Chat
        let window: NSWindow
        let scroll: NSScrollView
        var distance: CGFloat { (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.maxY }
        /// The rows on screen with their places.
        var seen: [Int: CGFloat] { chat.places.filter { $0.value > -30 && $0.value < 600 } }
    }

    private static func show() async throws -> Shown {
        let chat = Chat()
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        let host = NSHostingView(rootView: Page(chat: chat))
        window.contentView = host
        window.orderBack(nil)
        try await TimelineFollowerTests.pause(600)
        return Shown(chat: chat, window: window, scroll: try #require(TimelineFollowerTests.scrollView(in: host)))
    }

    /// One gesture up. After each event, each row that stays on screen has moved down by the wheel only.
    /// Returns the longest move of a row in one event, and the longest move against the gesture.
    private static func up(_ page: Shown, _ wheel: Wheel, events: Int, lines: Int32 = 1) async throws -> (most: CGFloat, back: CGFloat) {
        var most: CGFloat = 0, back: CGFloat = 0
        if wheel == .trackpad { page.scroll.scrollWheel(with: try TimelineFollowerTests.event(wheel, 0, phase: 1)) }
        var before = page.seen
        func look() {
            let now = page.seen
            let moves = now.compactMap { row, y in before[row].map { y - $0 } }
            if moves.isEmpty { most = .infinity } // no row of the last look is left on screen
            most = max(most, moves.max() ?? 0)
            back = max(back, -(moves.min() ?? 0))
            if let m = moves.min(), m < -1 { print("LOG BACK event \(page.chat.event) first \(page.chat.first) by \(m) rows \(now.keys.min() ?? -1) \(before.keys.min() ?? -1)") }
            before = now
        }
        // Not past the first turn: there the list springs back.
        for _ in 0..<events where page.chat.first > 0 || page.seen[0] == nil {
            page.chat.event += 1
            page.scroll.scrollWheel(with: try TimelineFollowerTests.event(wheel, wheel == .notches ? lines : 15, phase: 2))
            try await TimelineFollowerTests.pause(wheel == .notches ? 40 : 12)
            look()
        }
        if wheel == .trackpad { page.scroll.scrollWheel(with: try TimelineFollowerTests.event(wheel, 0, phase: 4)) }
        for _ in 0..<12 { try await TimelineFollowerTests.pause(40); look() }
        return (most, back)
    }

    @Test(.enabled(if: NSScreen.main != nil), arguments: TimelineFollowerTests.Wheel.allCases)
    func aFewStepsOfTheWheelAddAFewTurnsAndMoveNothingElse(_ wheel: TimelineFollowerTests.Wheel) async throws {
        let page = try await Self.show()
        defer { page.window.orderOut(nil) }
        #expect(page.chat.asked.isEmpty, "a chat that opens at its end keeps its few rows")
        let moved = try await Self.up(page, wheel, events: 8)
        // Each step needs its own move of the reader, and it ends 1,200 pt above: not the whole chat.
        #expect((1...2).contains(page.chat.asked.count), "asked at the events \(page.chat.asked)")
        #expect(Set(page.chat.asked).count == page.chat.asked.count, "asked at the events \(page.chat.asked)")
        #expect(moved.most < 100, "a row went \(moved.most) pt down in one event")
        #expect(moved.back < 2, "a row went \(moved.back) pt back")
    }

    @Test(.enabled(if: NSScreen.main != nil), arguments: TimelineFollowerTests.Wheel.allCases)
    func aHeldWheelReachesTheFirstTurnStepByStep(_ wheel: TimelineFollowerTests.Wheel) async throws {
        let page = try await Self.show()
        defer { page.window.orderOut(nil) }
        let moved = try await Self.up(page, wheel, events: 460, lines: 3)
        #expect(page.chat.first == 0)
        #expect(page.seen[0] != nil, "the first turn is on screen: \(page.seen.keys.sorted())")
        #expect(moved.most < 100, "a row went \(moved.most) pt down in one event")
        // The button (34 pt with its space) leaves with the last step.
        #expect(moved.back < 36, "a row went \(moved.back) pt back")
        // 7 steps, and the reader scrolled between all of them.
        #expect(page.chat.asked.count == 7)
        #expect(zip(page.chat.asked, page.chat.asked.dropFirst()).allSatisfy { $1 > $0 }, "asked at the events \(page.chat.asked)")
    }

    @Test(.enabled(if: NSScreen.main != nil))
    func aJumpToTheEndWhileTurnsJoinStaysAtTheEnd() async throws {
        let page = try await Self.show()
        defer { page.window.orderOut(nil) }
        for _ in 0..<40 where page.chat.asked.isEmpty {
            page.chat.event += 1
            page.scroll.scrollWheel(with: try TimelineFollowerTests.event(.points, 15))
            try await TimelineFollowerTests.pause(12)
        }
        #expect(page.chat.asked.count == 1)
        page.chat.follower.follow()
        page.chat.target = "bottom"
        try await TimelineFollowerTests.pause(800)
        #expect(page.chat.follower.following)
        #expect(page.distance <= 17, "\(Int(page.distance)) pt from the end")
        #expect(page.chat.asked.count <= 1, "asked at the events \(page.chat.asked)")
    }
}
#endif
