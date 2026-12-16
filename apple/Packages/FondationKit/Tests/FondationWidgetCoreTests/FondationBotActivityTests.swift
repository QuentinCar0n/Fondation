import Foundation
import Testing
@testable import FondationWidgetCore

@Suite struct FondationBotActivityTests {
    @Test func headlineForStatuses() {
        #expect(FondationBotText.headline("working") == "Working")
        #expect(FondationBotText.headline("waiting_approval") == "Needs your OK")
        #expect(FondationBotText.headline("paused") == "Paused")
        #expect(FondationBotText.headline("idle") == "Idle")
        #expect(FondationBotText.headline("blocked") == "Blocked")
        #expect(FondationBotText.headline("stopped") == "Stopped")
    }

    @Test func headlineFallsBackForUnknownStatuses() {
        #expect(FondationBotText.headline("screen_busy") == "Screen busy")
        #expect(FondationBotText.headline("") == "Unknown")
    }

    @Test func actionLineNeverContainsTypedText() {
        #expect(FondationBotText.actionLine(tool: "type", app: "com.apple.TextEdit") == "type · TextEdit")
        #expect(FondationBotText.actionLine(tool: "click", app: "Safari") == "click · Safari")
        #expect(FondationBotText.actionLine(tool: "screenshot", app: nil) == "screenshot")
        #expect(FondationBotText.actionLine(tool: "key", app: "  ") == "key")
    }

    @Test func liveStatusesKeepTheActivity() {
        #expect(FondationBotText.isLive("working"))
        #expect(FondationBotText.isLive("waiting_approval"))
        #expect(FondationBotText.isLive("paused"))
        for s in ["idle", "stopped", "blocked", "", "something_new"] { #expect(!FondationBotText.isLive(s)) }
    }

    @Test func approvalNotificationText() {
        #expect(FondationBotText.approvalTitle(botName: "Scout") == "Scout needs your OK")
        #expect(FondationBotText.approvalTitle(botName: " ") == "Your bot needs your OK")
        // The daemon titles a card "<tool> in <bundle id>": only the short app name is kept.
        #expect(FondationBotText.approvalBody(cardTitle: "type in com.apple.TextEdit") == "type in TextEdit")
        #expect(FondationBotText.approvalBody(cardTitle: "click in an unknown app") == "click in an unknown app")
        #expect(FondationBotText.approvalBody(cardTitle: nil) == "Waiting for your approval")
        #expect(FondationBotText.approvalBody(cardTitle: "") == "Waiting for your approval")
    }

    @Test func reportBodyIsTheFirstLineClipped() {
        #expect(FondationBotText.reportBody("\n\n# Done\nAll builds passed.") == "Done")
        #expect(FondationBotText.reportBody(nil) == "Finished")
        #expect(FondationBotText.reportBody("   ") == "Finished")
        let long = String(repeating: "a", count: 300)
        let clipped = FondationBotText.reportBody(long)
        #expect(clipped.count == FondationBotText.reportLimit)
        #expect(clipped.hasSuffix("\u{2026}"))
    }

    @Test func throttleKeepsUpdatesFewSecondsApart() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var gate = FondationBotThrottle(interval: 3)
        func step(_ s: TimeInterval) -> Bool { gate.allow(t0.addingTimeInterval(s)) }
        #expect([0, 1, 2.9, 3, 4].map(step) == [true, false, false, true, false])
        gate.reset()
        #expect(step(4))
    }
}
