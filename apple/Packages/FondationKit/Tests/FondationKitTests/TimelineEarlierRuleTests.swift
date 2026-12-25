import CoreGraphics
import Testing
@testable import FondationKit

/// Earlier turns come by themselves near the top of a long chat, one step each time.
@Suite struct TimelineEarlierRuleTests {
    @Test func oneStepEachTimeTheViewComesNearItsTop() {
        let places = [5000, 1300, 1100, 900, 400, 2000, 1190, 0].map { TimelineFollowRule.Geometry(offset: $0, height: 9000, container: 800) }
        let asked = zip(places, places.dropFirst()).map { TimelineEarlierRule.wantsMore(from: $0, to: $1) }
        #expect(asked == [false, true, false, false, false, true, false])
    }
}
