import Testing
@testable import FondationKit

@MainActor
struct MarkdownNestedListTests {
    /// A `-` bullet under a numbered item keeps its bullet: no invented number, no "•" in the text.
    @Test func bulletUnderNumberedItemStaysABullet() {
        let md = """
        1. First step
        2. Second step
           - Default stays at 30.
           - Values above 300 are clamped.
        3. Third step
        """
        guard case let .numbered(items) = MarkdownView.parse(md).first else {
            Issue.record("no numbered list"); return
        }
        #expect(items.map(\.text) == ["First step", "Second step", "Default stays at 30.",
                                      "Values above 300 are clamped.", "Third step"])
        #expect(items.map(\.bullet) == [false, false, true, true, false])
        #expect(items.filter { !$0.bullet }.map(\.n) == [1, 2, 3])
        #expect(items[2].nested && items[3].nested)
    }

    /// Nested numbers after nested bullets still count from 1.
    @Test func nestedNumbersIgnoreNestedBullets() {
        let md = """
        1. Parent
           - note
           1. child one
           2. child two
        """
        guard case let .numbered(items) = MarkdownView.parse(md).first else {
            Issue.record("no numbered list"); return
        }
        #expect(items.filter { $0.nested && !$0.bullet }.map(\.n) == [1, 2])
    }
}
