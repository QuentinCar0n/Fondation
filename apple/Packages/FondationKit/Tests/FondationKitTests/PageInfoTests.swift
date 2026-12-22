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

    @Test func aSectionPutsItsOwnNoteFirstAndNamesItsRows() {
        let rows = [PageInfoNote(title: "Dock badge", text: "Unread count."),
                    PageInfoNote(title: "Inner", text: "Nested.", section: "Nested section")]
        let notes = PageInfo.section("Alerts", "What alerts you.", rows: rows)
        #expect(notes == [
            PageInfoNote(title: "Alerts", text: "What alerts you.", section: "Alerts"),
            PageInfoNote(title: "Dock badge", text: "Unread count.", section: "Alerts"),
            PageInfoNote(title: "Inner", text: "Nested.", section: "Nested section"),
        ])
    }

    @Test func aSectionWithoutTextHandsOnlyItsRows() {
        #expect(PageInfo.section("Alerts", nil, rows: []).isEmpty)
        #expect(PageInfo.section("Alerts", "", rows: [PageInfoNote(title: "A", text: "a")]).count == 1)
    }

    @Test func notesAreGatheredBySectionInPageOrder() {
        let a = PageInfoNote(title: "A", text: "a", section: "One")
        let b = PageInfoNote(title: "B", text: "b", section: "One")
        let c = PageInfoNote(title: "C", text: "c", section: "Two")
        let groups = PageInfo.groups([a, b, a, c])
        #expect(groups.map(\.section) == ["One", "Two"])
        #expect(groups.map(\.notes) == [[a, b], [c]])
    }
}
