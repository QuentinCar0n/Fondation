import FondationKit
import XCTest
@testable import FondationMobile

/// Titles of the chat lists (issue #21): the size of a message, and room for a long title at the
/// accessibility text sizes.
@MainActor
final class ChatRowSizeTests: XCTestCase {
    func testListTitlesHaveTheSizeOfAMessage() {
        XCTAssertEqual(ReadingMetrics.mobileListTitle, 17)
        XCTAssertEqual(MobileChatRowMetrics.titleSize, ReadingMetrics.mobileListTitle)
        XCTAssertGreaterThanOrEqual(ReadingMetrics.mobileListTitle, ReadingMetrics.mobileMessage)
    }

    func testTheUsualSizesKeepOneLineUnlessSettingsAskForTwo() {
        XCTAssertEqual(MobileChatRowMetrics.titleLimit(large: false, wraps: false), 1)
        XCTAssertEqual(MobileChatRowMetrics.titleLimit(large: false, wraps: true), 2)
    }

    func testTheAccessibilitySizesDoNotCutATitleAfterTwoLines() {
        XCTAssertEqual(MobileChatRowMetrics.titleLimit(large: true, wraps: false), 6)
        XCTAssertEqual(MobileChatRowMetrics.titleLimit(large: true, wraps: true), 6)
    }

    /// The composer's menu (@, / and $) counted 36 pt a row at every text size, so its last row was cut.
    func testTheSuggestionMenuIsAsHighAsItsRows() {
        XCTAssertEqual(MobileTriggerMenuHeight.of(rows: 3, line: 15, large: false), 3 * 36 + 16)
        XCTAssertEqual(MobileTriggerMenuHeight.of(rows: 20, line: 15, large: false), 288)
        XCTAssertEqual(MobileTriggerMenuHeight.of(rows: 3, line: 46, large: true), 3 * 46 + 16)
        XCTAssertEqual(MobileTriggerMenuHeight.of(rows: 20, line: 46, large: true), 360)
    }
}
