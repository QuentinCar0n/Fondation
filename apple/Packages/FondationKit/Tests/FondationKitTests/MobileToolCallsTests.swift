import Foundation
import Testing
@testable import FondationKit

/// iOS "Tool calls in chat" (MobileToolCalls.swift), on the fixtures of the shared filter's tests.
struct MobileToolCallsTests {
    private var items: [TurnItem] { TimelineDisplayPrefsTests.items }

    @Test func showAllIsTheDefault() {
        #expect(MobileToolCalls.visible(items, stored: nil, workingRunId: nil).map(\.id) == items.map(\.id))
        #expect(MobileToolCalls.visible(items, stored: "unknown", workingRunId: nil).count == items.count)
    }

    @Test func hideSuccessfulKeepsFailures() {
        #expect(MobileToolCalls.visible(items, stored: "hide-successful", workingRunId: nil).map(\.id)
            == ["u", "think", "ko", "note", "ask", "final"])
    }

    @Test func hideAllDropsEveryToolCallButKeepsMessagesAndRequests() {
        #expect(MobileToolCalls.visible(items, stored: "hide-all", workingRunId: nil).map(\.id)
            == ["u", "think", "note", "ask", "final"])
    }

    @Test func zenKeepsFinalAnswers() {
        let ids = MobileToolCalls.visible(items, stored: "zen", workingRunId: nil).map(\.id)
        #expect(!ids.contains("ok") && !ids.contains("ko") && !ids.contains("think") && !ids.contains("note"))
        #expect(ids.contains("final") && ids.contains("ask") && ids.contains("u"))
    }
}
