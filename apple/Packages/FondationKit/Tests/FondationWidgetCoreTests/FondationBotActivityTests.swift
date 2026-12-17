import Foundation
import Testing
@testable import FondationWidgetCore

@Suite struct FondationBotActivityTests {
    @Test func headlineForStatuses() {
        #expect(FondationBotText.headline("working") == "Working")
        #expect(FondationBotText.headline("waiting_approval") == "Needs your OK")
        #expect(FondationBotText.headline("paused") == "Paused")
        #expect(FondationBotText.headline("idle") == "Idle")
        #expect(FondationBotText.headline("blocked") == "Needs attention")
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

    // MARK: Fix round 1

    @Test func untrustedNamesFallBackToGenericLabels() {
        #expect(FondationBotText.actionLine(tool: "type", app: "Final Cut Pro") == "type \u{00B7} Final Cut Pro")
        #expect(FondationBotText.actionLine(tool: "type", app: "type: hunter2!") == "type \u{00B7} an app")
        #expect(FondationBotText.actionLine(tool: "type", app: String(repeating: "a", count: 41)) == "type \u{00B7} an app")
        #expect(FondationBotText.actionLine(tool: "do it now!", app: nil) == "a tool")
        // Control and bidi characters are stripped before the check.
        #expect(FondationBotText.actionLine(tool: "ty\u{202E}pe", app: "com.apple.Text\u{0007}Edit") == "type \u{00B7} TextEdit")
        #expect(FondationBotText.approvalBody(cardTitle: "type in Approve: to finish the deploy!") == "type in an app")
        #expect(FondationBotText.approvalBody(cardTitle: "click in an unknown app") == "click in an unknown app")
        #expect(FondationBotText.approvalBody(cardTitle: "no separator here") == "Waiting for your approval")
        #expect(FondationBotText.approvalBody(cardTitle: "run!! in com.apple.Terminal") == "a tool in Terminal")
    }

    @Test func finishedTurnBodyIsGenericWithoutATrustedReport() {
        #expect(FondationBotText.finishedBody(botName: "Scout", report: nil) == "Scout finished a turn")
        #expect(FondationBotText.finishedBody(botName: " ", report: nil) == "Your bot finished a turn")
        #expect(FondationBotText.finishedBody(botName: "Scout", report: "All green\nDetails") == "All green")
        #expect(FondationBotText.reportBody("Done\u{202E} now") == "Done now")
    }

    @Test func cardRequestIdTravelsInTheOccurrence() {
        let occ = FondationBotNotice.cardOccurrence("botreq_abc")
        #expect(FondationBotNotice.cardRequestId(occurrence: occ) == "botreq_abc")
        #expect(FondationBotNotice.cardRequestId(occurrence: "awaiting_approval:run_1:1") == nil)
        // A provider card in a bot's home thread is bound to its notification too.
        #expect(FondationBotNotice.cardRequestId(occurrence: "card:req_other") == "req_other")
        #expect(FondationBotNotice.cardRequestId(occurrence: "card:") == nil)
        #expect(FondationBotNotice.cardRequestId(occurrence: nil) == nil)
    }

    @Test func onlyTheNotifiedCardIsAnswered() {
        // Two cards open: tapping the older notification answers the older card only.
        #expect(FondationBotNotice.cardToAnswer(notified: "botreq_a", open: ["botreq_a", "botreq_b"]) == "botreq_a")
        #expect(FondationBotNotice.cardToAnswer(notified: "botreq_b", open: ["botreq_a", "botreq_b"]) == "botreq_b")
        // Already answered: nothing, never the latest open card.
        #expect(FondationBotNotice.cardToAnswer(notified: "botreq_a", open: ["botreq_b"]) == nil)
        #expect(FondationBotNotice.cardToAnswer(notified: nil, open: ["botreq_b"]) == nil)
    }

    @Test func reportLineOnlyForATurnTypedByTheUser() {
        typealias I = FondationBotTimelineItem
        let items = [
            I(runId: "r1", type: "user_message", text: "check the build", fromUser: true),
            I(runId: "r1", type: "assistant_message", text: "Build is green", fromUser: false),
            I(runId: "r2", type: "user_message", text: "webhook payload", fromUser: false),
            I(runId: "r2", type: "assistant_message", text: "Payload says hi", fromUser: false),
            I(runId: "r3", type: "user_message", text: "stop", fromUser: true),
        ]
        #expect(FondationBotNotice.reportLine(items, runId: "r1") == "Build is green")
        #expect(FondationBotNotice.reportLine(items, runId: "r2") == nil) // schedule or webhook turn
        #expect(FondationBotNotice.reportLine(items, runId: "r3") == nil) // no report: not the previous one
        #expect(FondationBotNotice.reportLine(items, runId: nil) == nil)
        #expect(FondationBotNotice.reportLine(items, runId: "r9") == nil)
    }
}
