import Testing
@testable import FondationKit

struct TimelineMinimapPreviewTests {
    @Test func collapsedJoinsLinesAndStripsMarkdown() {
        let text = "## fix the privacy policy\n\n  and **then**   ship `it`\n"
        #expect(TimelineMinimapEntry.collapsed(text) == "fix the privacy policy and then ship it")
    }

    @Test func collapsedRespectsLimit() {
        let text = String(repeating: "word ", count: 200)
        #expect(TimelineMinimapEntry.collapsed(text, limit: 20).count == 20)
        #expect(TimelineMinimapEntry.collapsed(nil).isEmpty)
    }

    @Test func accessibilityTextNamesTheKind() {
        #expect(TimelineMinimapEntry(id: "a", kind: .user, preview: "fix the privacy policy").accessibilityText
            == "Your message: fix the privacy policy")
        #expect(TimelineMinimapEntry(id: "b", kind: .assistant, preview: "Done.", driverKind: "claude").accessibilityText
            == "Reply: Done.")
        #expect(TimelineMinimapEntry(id: "c", kind: .work, preview: "").accessibilityText == "Untitled")
    }

    @Test func driverKindDefaultsToNil() {
        #expect(TimelineMinimapEntry(id: "a", kind: .user, preview: "x").driverKind == nil)
    }
}
