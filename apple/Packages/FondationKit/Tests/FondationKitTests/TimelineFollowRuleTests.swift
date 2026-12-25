import SwiftUI
import Testing
@testable import FondationKit

@Suite struct TimelineFollowRuleTests {
    private func g(_ offset: CGFloat, _ height: CGFloat, container: CGFloat = 1000) -> TimelineFollowRule.Geometry {
        .init(offset: offset, height: height, container: container)
    }

    @Test func growthWhileFollowingPutsTheViewBackAtTheEnd() {
        let step = TimelineFollowRule.next(following: true, old: g(9000, 10000), new: g(9000, 10040))
        #expect(step.follow && step.repin)
    }

    @Test func atTheEndNothingMoves() {
        let step = TimelineFollowRule.next(following: true, old: g(8960, 10000), new: g(9000, 10000))
        #expect(step.follow && !step.repin)
    }

    @Test func scrollingUpLetsGo() {
        let step = TimelineFollowRule.next(following: true, old: g(9000, 10000), new: g(8000, 10000))
        #expect(!step.follow && !step.repin)
    }

    @Test func scrollingUpWhileAReplyGrowsLetsGo() {
        let step = TimelineFollowRule.next(following: true, old: g(9000, 10000), new: g(8500, 10030))
        #expect(!step.follow && !step.repin)
    }

    @Test func aSmallMoveUpNearTheEndKeepsFollowing() {
        let step = TimelineFollowRule.next(following: true, old: g(9000, 10000), new: g(8970, 10000))
        #expect(step.follow && !step.repin)
    }

    @Test func rowsSettlingSmallerAreNotTheReaderScrolling() {
        // `scrollTo` the end with estimated heights, then the rows measure smaller: offset clamped down.
        let step = TimelineFollowRule.next(following: true, old: g(19462, 22602), new: g(19342, 20524))
        #expect(step.follow && step.repin)
    }

    @Test func aReaderWhoScrolledUpIsNeverPulledBack() {
        let step = TimelineFollowRule.next(following: false, old: g(4000, 10000), new: g(4000, 12000))
        #expect(!step.follow && !step.repin)
    }

    @Test func scrollingBackToTheEndFollowsAgain() {
        let step = TimelineFollowRule.next(following: false, old: g(8000, 10000), new: g(8990, 10000))
        #expect(step.follow && !step.repin)
    }

    @Test func aMoveUpTheReaderDidNotMakeKeepsFollowing() {
        // Rows above measured taller while the reply streams: the offset moves up, nobody scrolled.
        let step = TimelineFollowRule.next(following: true, old: g(9000, 10000), new: g(8500, 10030), userScrolling: false)
        #expect(step.follow && step.repin)
    }

    @Test func theReaderScrollingUpStillLetsGo() {
        let step = TimelineFollowRule.next(following: true, old: g(9000, 10000), new: g(8000, 10000), userScrolling: true)
        #expect(!step.follow && !step.repin)
    }

    // MARK: "Scroll to end"

    @Test func aChatShorterThanItsWindowIsAtItsEndWhileItGrows() {
        // The first answer makes the content 110 pt taller. The offset still belongs to the old height.
        #expect(TimelineFollowRule.isAtEnd(offset: 300 - 1000, height: 300, container: 1000))
        #expect(TimelineFollowRule.isAtEnd(offset: 300 - 1000, height: 410, container: 1000))
    }

    @Test func aChatTallerThanItsWindowIsAtItsEndWithinTheThreshold() {
        #expect(TimelineFollowRule.isAtEnd(offset: 9000, height: 10000, container: 1000))
        #expect(TimelineFollowRule.isAtEnd(offset: 8940, height: 10000, container: 1000))
        #expect(!TimelineFollowRule.isAtEnd(offset: 8939, height: 10000, container: 1000))
    }

    #if os(macOS)
    private struct Chat: View {
        final class Rows: ObservableObject { @Published var count = 1 }
        @ObservedObject var rows: Rows
        let seen: (Bool, TimelineFollowRule.Geometry) -> Void

        var body: some View {
            ScrollView {
                LazyVStack { ForEach(0..<rows.count, id: \.self) { _ in Color.clear.frame(height: 100) } }
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .defaultScrollAnchor(.top, for: .sizeChanges)
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, g in
                seen(TimelineFollowRule.isAtEnd(g), .init(offset: g.contentOffset.y, height: g.contentSize.height, container: g.containerSize.height))
            }
        }
    }

    /// With the figures of a real scroll view, which counts the empty space above a short chat as an inset.
    @MainActor @Test func aRealShortChatNeverLeavesItsEndWhileItGrows() async throws {
        let rows = Chat.Rows()
        var seen: [(atEnd: Bool, geometry: TimelineFollowRule.Geometry)] = []
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 400, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Chat(rows: rows) { seen.append(($0, $1)) })
        window.orderBack(nil)
        defer { window.close() }
        for count in 1...5 {
            rows.count = count
            for _ in 0..<100 where (seen.last?.geometry.height ?? 0) < CGFloat(count) * 100 { try await Task.sleep(for: .milliseconds(16)) }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(seen.contains { $0.geometry.offset < 0 } && (seen.last?.geometry.height ?? 0) >= 500, "the chat never grew: \(seen)")
        #expect(seen.allSatisfy { $0.atEnd && $0.geometry.distance == 0 }, "\(seen)")
    }
    #endif
}
