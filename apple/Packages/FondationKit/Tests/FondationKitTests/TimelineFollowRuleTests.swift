import CoreGraphics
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
}
