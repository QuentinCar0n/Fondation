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

    /// The new chat's composer sits on the window's own bottom inset, not above the tab bar it does not show.
    func testNewChatTakesBackTheTabBarSpace() {
        XCTAssertEqual(MobileHomeInset.tabBar(inset: 83, window: 34, keyboard: 0), 49)
        XCTAssertEqual(MobileHomeInset.tabBar(inset: 34, window: 34, keyboard: 0), 0)   // bar hidden, or iPhone Duo's side rail
        XCTAssertEqual(MobileHomeInset.tabBar(inset: 49, window: 0, keyboard: 0), 49)   // iPhone with a Home button
        XCTAssertEqual(MobileHomeInset.tabBar(inset: 328, window: 34, keyboard: 328), 0) // keyboard up
        XCTAssertEqual(MobileHomeInset.tabBar(inset: 83, window: 34, keyboard: 69), 14)  // hardware keyboard's bar
        XCTAssertEqual(MobileHomeInset.tabBar(inset: 83, window: nil, keyboard: 0), 0)   // not known yet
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
