import SwiftUI
import Testing
@testable import FondationKit

/// Every place that shows a request says the same thing: the status line and the Live Activity, Shortcuts,
/// the main chat, the card.
@MainActor @Suite struct ApprovalRequestPlacesTests {
    private func item(_ title: String, _ command: String? = nil, id: String = "r1") -> TurnItem {
        var kind: [String: Any] = ["type": "approval_request", "request_id": id, "title": title]
        if let command { kind["command"] = command }
        return ThreadStatusLineTests.item("a", ordinal: 1, kind)
    }

    @Test func theShortLineNamesTheTool() {
        #expect(ThreadStatusLine.approvalTarget(item("Use mcp__notes__add", #"{"a":1}"#)) == #"Use mcp__notes__add: {"a":1}"#)
        #expect(ThreadStatusLine.approvalTarget(item("Run command", "make test\nmake all")) == "make test…")
        #expect(ThreadStatusLine.approvalTarget(item("Click", "Click Save", id: "botreq_1")) == "Click Save")
    }

    @Test func shortcutsGetTheWholeRequest() throws {
        let long = String(repeating: "word ", count: 30) + "end"
        let open = { (i: TurnItem) in try #require(ShortcutRequest.open(in: [i], threadId: "t", chatTitle: "").first) }
        #expect(try open(item("Run command", "echo " + long)).spokenSummary == "Run a command: echo " + long)
        #expect(try open(item("Use mcp__mail__mark_all_read")).spokenSummary == "Use mcp__mail__mark_all_read")
        #expect(try open(item(long)).spokenSummary == "Allow an action: " + long)
        #expect(try open(item("Edit files")).spokenSummary == "Edit files: The request gives no detail.")
        #expect(try open(item("Run command", String(repeating: "x", count: 700))).target?.hasSuffix("…") == true)
    }

    /// Exactly what a place holds can be allowed there; one character more opens the chat.
    @Test func aPlaceAllowsOnlyAWholeRequest() throws {
        let command = { (n: Int) in self.item("Run command", String(repeating: "x", count: n)) }
        #expect(ThreadStatusLine.approvalExcerpt(command(60))?.isWhole == true)
        #expect(ThreadStatusLine.approvalExcerpt(command(61))?.isWhole == false)
        #expect(ThreadStatusLine.approvalExcerpt(command(150), room: .notification)?.isWhole == true)
        #expect(ThreadStatusLine.approvalExcerpt(command(151), room: .notification)?.isWhole == false)
        let open = { (i: TurnItem) in try #require(ShortcutRequest.open(in: [i], threadId: "t", chatTitle: "").first) }
        #expect(try open(command(600)).isWhole && open(command(600)).target?.count == 600)
        #expect(try !open(command(601)).isWhole)
        #expect(try open(item("Use mcp__mail__mark_all_read")).isWhole)
        #expect(try !open(item("Edit files")).isWhole)
        #expect(ThreadStatusLine.approvalExcerpt(item("Click", String(repeating: "x", count: 61), id: "botreq_1"))?.isWhole == false)
    }

    @Test func aBotCardShowsItsActionUnderItsWords() {
        let card = item("click", "Click Save in com.apple.TextEdit", id: "botreq_1")
        #expect(BotApprovalCardText.action(card, message: "I will save the note") == "Click Save in TextEdit")
        #expect(BotApprovalCardText.action(card, message: BotApprovalCardText.fallback(card)) == nil)
    }

    @Test func theMainChatNamesTheTool() throws {
        let ask = { (json: String) in MainChatWords.ask(try JSONDecoder().decode(ChatDecisionDTO.self, from: Data(json.utf8))) }
        #expect(try ask(#"{"kind":"approval","request_id":"a","question":"Use mcp__notes__add","command":"x y"}"#) == "Use mcp__notes__add: x y")
        #expect(try ask(#"{"kind":"approval","request_id":"a","question":"Run command","command":"git push"}"#) == "git push")
        #expect(try ask(#"{"kind":"user_input","request_id":"a","question":"Which database?"}"#) == "Which database?")
    }

    #if os(macOS)
    private func height(_ view: some View) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: 420))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    /// Drawn: a command that is also the title has its box in the chat, as tall as with another title.
    @Test func aCommandHasItsBoxWhateverTheTitle() {
        let row = { (title: String) in TimelineApprovalRow(item: self.item(title, "make test"), callbacks: .init()) }
        #expect(abs(height(row("make test")) - height(row("Allow the call"))) < 1)
    }

    @Test func aRequestWithNoDetailHasALineForIt() {
        let card = { (title: String) in ApprovalCard(subject: .command, message: title, disabled: false) { _ in } }
        #expect(height(card("bash")) > height(card("Use mcp__notes__list")) + 10)
        let long = String(repeating: "word ", count: 60)
        #expect(height(card(long)) > height(card("Use mcp__notes__list")) + 60, "the box of a long title")
    }
    #endif
}
