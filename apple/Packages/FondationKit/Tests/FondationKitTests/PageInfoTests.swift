import Testing
@testable import FondationKit

/// Long section explanations move behind the page's info button (PageInfo, issue #14).
@Suite struct PageInfoTests {
    @Test func shortTextStaysWhole() {
        let parts = PageInfo.split("Number of unread notifications on the Dock icon.")
        #expect(parts.inline == "Number of unread notifications on the Dock icon.")
        #expect(parts.more == nil)
    }

    @Test func longTextKeepsItsFirstSentenceAndHandsTheWholeTextOn() {
        let text = "Repeats of the same event are grouped into one notice with a count. Reading a thread on one device clears its notifications on the others."
        let parts = PageInfo.split(text)
        #expect(parts.inline == "Repeats of the same event are grouped into one notice with a count.")
        #expect(parts.more == text)
    }

    @Test func longFirstSentenceMovesEntirely() {
        let text = "Values live in this Mac's Keychain and never in a chat, and an agent asks for a secret by name and gets it only after you approve that use."
        let parts = PageInfo.split(text)
        #expect(parts.inline == nil)
        #expect(parts.more == text)
    }

    @Test func emptyTextGivesNothing() {
        let parts = PageInfo.split("   ")
        #expect(parts.inline == nil)
        #expect(parts.more == nil)
    }
}
