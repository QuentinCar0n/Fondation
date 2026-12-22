import XCTest
import UIKit
@testable import FondationMobile

final class SmokeTests: XCTestCase {
    func test_appModuleLoads() {
        XCTAssertEqual(MobileSurface.allCases.count, 7)
    }
}

@MainActor
final class ComposerAccessibilityTests: XCTestCase {
    func testReturningFromHistoryOnlyReservesMissingKeyboardSpace() {
        // Home ends at 840 before iOS applies the keyboard safe area, then at 546.
        let keyboard = CGRect(x: 0, y: 546, width: 402, height: 328)
        for (bottom, expected): (CGFloat, CGFloat) in [(840, 294), (546, 0), (500, 0)] {
            let frame = CGRect(x: 0, y: 116, width: 402, height: bottom - 116)
            XCTAssertEqual(MobileKeyboard.overlap(frame, keyboard: keyboard), expected)
        }
        let floating = CGRect(x: 40, y: 200, width: 300, height: 200)
        XCTAssertEqual(MobileKeyboard.overlap(CGRect(x: 0, y: 116, width: 402, height: 724), keyboard: floating), 0)
    }

    func testAnswerFieldAndPlaceholderGrowTogether() throws {
        let input = MobilePasteTextField.PasteTextView()
        input.placeholder = "Enter an answer"
        let prompt = try XCTUnwrap(input.subviews.compactMap { $0 as? UILabel }.first { $0.text == "Enter an answer" })
        XCTAssertTrue(input.adjustsFontForContentSizeCategory)
        XCTAssertTrue(prompt.adjustsFontForContentSizeCategory)
        XCTAssertEqual(input.font?.pointSize, prompt.font.pointSize)
        XCTAssertEqual(prompt.numberOfLines, 0, "A narrow answer field must wrap the hint.")
    }
}
