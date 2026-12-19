import Foundation
import Testing
@testable import FondationKit

/// With the Mac unreachable, the status line no longer claims the agent is working.
struct ThreadStatusStaleTests {
    @Test func workingBecomesLastSeenWhenDisconnected() {
        let line = ThreadStatusLine(kind: .working, title: "Working", detail: "Writing the reply",
                                    startedAt: Date(timeIntervalSinceNow: -48 * 3600))
        let shown = line.whenDisconnected(false)
        #expect(shown.stale)
        #expect(shown.title == "Last seen working")
        #expect(shown.startedAt == nil)
        #expect(shown.detail == nil)
    }

    @Test func connectedAndOtherKindsAreUnchanged() {
        let working = ThreadStatusLine(kind: .working, title: "Working", startedAt: .now)
        #expect(working.whenDisconnected(true) == working)
        let ask = ThreadStatusLine(kind: .needsApproval, title: "Needs your OK")
        #expect(ask.whenDisconnected(false) == ask)
    }
}
