import CoreGraphics
import Testing
@testable import FondationKit

/// Earlier turns come by themselves, one step at a time, and only for a move of the reader.
@Suite struct TimelineEarlierRuleTests {
    private typealias Geometry = TimelineFollowRule.Geometry

    private func g(_ offset: CGFloat, _ height: CGFloat, container: CGFloat = 800) -> Geometry {
        .init(offset: offset, height: height, container: container)
    }

    /// The number of steps asked for along these places, and the place at which each was asked for.
    private func asked(_ rule: inout TimelineEarlierRule, _ places: [Geometry], following: Bool = false) -> [Int] {
        zip(places, places.dropFirst()).enumerated().compactMap { i, pair in
            rule.wantsMore(from: pair.0, to: pair.1, following: following) ? i + 1 : nil
        }
    }

    @Test func aChatOfShortTurnsGetsItsEarlierTurnsWhenTheReaderScrollsUp() {
        // 1,026 pt of scroll in all: the view is near its top from the start.
        var rule = TimelineEarlierRule()
        let atTheEnd = rule.wantsMore(from: g(1010, 1826), to: g(1026, 1826), following: true)
        let scrolledUp = rule.wantsMore(from: g(1026, 1826), to: g(900, 1826), following: false)
        #expect(!atTheEnd, "a chat that opens at its end keeps its few rows")
        #expect(scrolledUp)
    }

    @Test func oneStepAtATimeAndNotTheWholeChat() {
        var rule = TimelineEarlierRule()
        // 100 wheel events before the rows of the step are laid out.
        #expect(asked(&rule, (0...100).map { g(900 - CGFloat($0) * 8, 1826) }).count == 1)
    }

    @Test func theHeightAloneDoesNotAskForTheNextStep() {
        var rule = TimelineEarlierRule()
        // The rows are laid out at place 3, the place follows at 5, the reader moves on at 6.
        let places = [g(200, 1000), g(185, 1000), g(185, 1000), g(185, 1700), g(170, 1700), g(870, 1700), g(855, 1700)]
        #expect(asked(&rule, places) == [1, 6])
    }

    @Test func rowsThatJoinWithoutAMoveOfTheReaderAskForNothing() {
        var rule = TimelineEarlierRule()
        let places = [g(200, 1000), g(185, 1000), g(885, 1700), g(885, 1700), g(885, 1712), g(860, 1690), g(890, 1690)]
        #expect(asked(&rule, places) == [1])
    }

    @Test func aPlaceThatDoesNotFollowEndsTheChain() {
        var rule = TimelineEarlierRule()
        #expect(asked(&rule, [g(200, 1000), g(185, 1000), g(185, 1700), g(170, 1700), g(100, 1700), g(0, 1700)]) == [1])
    }

    @Test func aLongChatStillGetsMoreNearItsTop() {
        var rule = TimelineEarlierRule()
        #expect(asked(&rule, [g(5015, 9000), g(5000, 9000), g(1210, 9000), g(1100, 9000), g(1085, 9000)]) == [3])
    }

    @Test func rowsThatDoNotFillTheViewGetMoreUntilItIsFull() {
        var rule = TimelineEarlierRule()
        // Opened, the same again, the rows of the step (still not full), then a full view at its end.
        let places = [g(0, 0), g(-300, 500), g(-300, 500), g(-10, 790), g(700, 1500), g(700, 1540)]
        #expect(asked(&rule, places, following: true) == [1, 3])
    }
}
