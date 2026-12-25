import CoreGraphics
import Testing
@testable import FondationKit

/// Earlier turns come by themselves, one step at a time.
@Suite struct TimelineEarlierRuleTests {
    private func g(_ offset: CGFloat, _ height: CGFloat, container: CGFloat = 800) -> TimelineFollowRule.Geometry {
        .init(offset: offset, height: height, container: container)
    }

    @Test func aChatOfShortTurnsGetsItsEarlierTurnsWhenTheReaderScrollsUp() {
        // 1,026 pt of scroll in all: the view is near its top from the start.
        var rule = TimelineEarlierRule()
        let atTheEnd = rule.wantsMore(g(1026, 1826), following: true)
        let scrolledUp = rule.wantsMore(g(900, 1826), following: false)
        #expect(!atTheEnd, "a chat that opens at its end keeps its few rows")
        #expect(scrolledUp)
    }

    @Test func oneStepAtATimeAndNotTheWholeChat() {
        var rule = TimelineEarlierRule()
        var steps = 0
        // 100 wheel events before the rows of the step are laid out.
        for i in 0..<100 where rule.wantsMore(g(900 - CGFloat(i) * 8, 1826), following: false) { steps += 1 }
        #expect(steps == 1)
        // The rows are there and the text under the reader stayed in place: far from the top again.
        let far = rule.wantsMore(g(1700, 3426), following: false)
        let nearAgain = rule.wantsMore(g(1190, 3426), following: false)
        #expect(!far)
        #expect(nearAgain)
    }

    @Test func aLongChatStillGetsMoreNearItsTop() {
        var rule = TimelineEarlierRule()
        let far = rule.wantsMore(g(5000, 9000), following: false)
        let near = rule.wantsMore(g(1100, 9000), following: false)
        #expect(!far)
        #expect(near)
    }

    @Test func rowsThatDoNotFillTheViewGetMore() {
        var rule = TimelineEarlierRule()
        // The same height twice, then the rows of the step, then a full window.
        let asked = [g(0, 500), g(0, 500), g(0, 790), g(700, 1500)].map { rule.wantsMore($0, following: true) }
        #expect(asked == [true, false, true, false])
    }
}
