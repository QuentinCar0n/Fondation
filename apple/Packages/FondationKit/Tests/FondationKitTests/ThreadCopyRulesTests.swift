import XCTest
@testable import FondationKit

/// Parité : formatDuration, ThreadErrorBanner/ExpandableText, SidebarDraftBlock.
final class ThreadCopyRulesTests: XCTestCase {
    func testDurationFormat() {
        XCTAssertEqual(FStyle.duration(-5), "0ms")
        XCTAssertEqual(FStyle.duration(0), "1ms")
        XCTAssertEqual(FStyle.duration(640), "640ms")
        XCTAssertEqual(FStyle.duration(4_200), "4.2s")
        XCTAssertEqual(FStyle.duration(5_000), "5s")
        XCTAssertEqual(FStyle.duration(42_000), "42s")
        XCTAssertEqual(FStyle.duration(59_600), "1m 0s")
        XCTAssertEqual(FStyle.duration(185_000), "3m 5s")
        XCTAssertEqual(FStyle.duration(3_723_000), "1h 2m 3s")
        XCTAssertEqual(FStyle.duration(3_603_000), "1h 3s")
        XCTAssertEqual(FStyle.duration(3_600_000), "1h")
    }

    func testErrorBannerCollapsesNestedJSONMessage() {
        let raw = #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#
        XCTAssertEqual(ThreadErrorMessage.collapsed(raw), "Overloaded")
        XCTAssertEqual(ThreadErrorMessage.collapsed("plain failure"), "plain failure")
        XCTAssertEqual(ThreadErrorMessage.collapsed(#"{"error":{"message":"  "}}"#), #"{"error":{"message":"  "}}"#)
        XCTAssertEqual(ThreadErrorMessage.collapsed(#"{"error":"flat"}"#), #"{"error":"flat"}"#)
    }

    func testShowFullErrorOnlyWhenThereIsMoreToShow() {
        XCTAssertFalse(ThreadErrorMessage.canExpand(text: "short", collapsed: "short"))
        XCTAssertTrue(ThreadErrorMessage.canExpand(text: "a\nb", collapsed: "a\nb"))
        XCTAssertTrue(ThreadErrorMessage.canExpand(text: String(repeating: "x", count: 181), collapsed: String(repeating: "x", count: 181)))
        XCTAssertFalse(ThreadErrorMessage.canExpand(text: String(repeating: "x", count: 180), collapsed: String(repeating: "x", count: 180)))
        XCTAssertTrue(ThreadErrorMessage.canExpand(text: "{json}", collapsed: "message"))
    }

    func testDraftPreviewAndAccessibilityLabel() {
        XCTAssertEqual(DraftPreview.text(prompt: "  First line\nsecond", attachmentCount: 2), "First line")
        XCTAssertEqual(DraftPreview.text(prompt: " ", attachmentCount: 1), "1 attachment")
        XCTAssertEqual(DraftPreview.text(prompt: "", attachmentCount: 3), "3 attachments")
        XCTAssertEqual(DraftPreview.text(prompt: "", attachmentCount: 0), "New thread")
        XCTAssertEqual(DraftPreview.accessibilityLabel(preview: "Next draft preview"), "Next draft preview, Unsent draft")
    }
}
