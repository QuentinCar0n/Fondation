import Testing
@testable import FondationKit

@Suite struct BotApprovalTextTests {
    @Test func bundleIdBecomesAppName() {
        #expect(BotApprovalText.humanize("Open com.apple.TextEdit") == "Open TextEdit")
        #expect(BotApprovalText.humanize("Quit com.apple.Safari now") == "Quit Safari now")
    }

    @Test func otherBundleIdsStayWhole() {
        #expect(BotApprovalText.humanize("Open com.evil.TextEdit") == "Open com.evil.TextEdit")
        #expect(BotApprovalText.humanize("Quit com.google.Chrome") == "Quit com.google.Chrome")
    }

    @Test func ordinaryTextIsKept() {
        #expect(BotApprovalText.humanize("Type hello.world") == "Type hello.world")
        #expect(BotApprovalText.humanize("Click Save") == "Click Save")
        #expect(BotApprovalText.humanize("Open v1.2.3") == "Open v1.2.3")
        #expect(BotApprovalText.humanize("Read Docs/a.b.c") == "Read Docs/a.b.c")
    }

    @Test func botCardAndDecision() {
        #expect(BotApprovalText.isBotCard(previewPath: "/api/bots/bot_a/cards/r/preview"))
        #expect(!BotApprovalText.isBotCard(previewPath: nil))
        #expect(BotApprovalText.decisionLabel(.approveOnce) == "Allowed")
        #expect(BotApprovalText.decisionLabel(.approveSession) == "Allowed for this session")
        #expect(BotApprovalText.decisionLabel(nil) == "Expired")
        #expect(BotApprovalText.decisionLabel(.deny(feedback: nil)) == "Declined")
        // A bot card nobody answered in time closes as a decline with "timeout": it reads Expired.
        #expect(BotApprovalText.decisionLabel(.deny(feedback: "timeout")) == "Expired")
        // A card closed because the run stopped first reads Stopped.
        #expect(BotApprovalText.decisionLabel(.deny(feedback: "stopped")) == "Stopped")
    }
}
