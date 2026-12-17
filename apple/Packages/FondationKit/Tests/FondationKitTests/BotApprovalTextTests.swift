import Testing
@testable import FondationKit

@Suite struct BotApprovalTextTests {
    @Test func bundleIdBecomesAppName() {
        #expect(BotApprovalText.humanize("Open com.apple.TextEdit") == "Open TextEdit")
        #expect(BotApprovalText.humanize("Quit com.google.Chrome now") == "Quit Chrome now")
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
        #expect(BotApprovalText.decisionLabel(.approveOnce) == "Approved")
        #expect(BotApprovalText.decisionLabel(.deny(feedback: nil)) == "Declined")
    }
}
