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

    /// The new chat's composer stands on the keyboard or on the window's own bottom inset, never on both together.
    func testNewChatKeepsRoomForTheKeyboardOrTheWindowEdge() {
        let page = CGRect(x: 0, y: 0, width: 402, height: 874)
        func room(_ keyboard: CGRect, window: CGFloat = 34) -> CGFloat { MobileHomeInset.bottom(page: page, keyboard: keyboard, window: window) }
        XCTAssertEqual(room(.zero), 34)
        XCTAssertEqual(room(.zero, window: 0), 0) // iPhone with a Home button
        XCTAssertEqual(room(CGRect(x: 0, y: 546, width: 402, height: 328)), 328)
        XCTAssertEqual(room(CGRect(x: 0, y: 805, width: 402, height: 69)), 69) // a hardware keyboard's bar
        XCTAssertEqual(room(CGRect(x: 0, y: 874, width: 402, height: 328)), 34) // the keyboard below the screen
        XCTAssertEqual(room(CGRect(x: 40, y: 200, width: 300, height: 200)), 34) // a floating keyboard
    }

    /// The page never changes inside UIKit's own animation of the keyboard, and a keyboard that leaves is gone in one change.
    func testTheKeyboardMovesThePageOneTurnLater() async {
        let keyboard = MobileKeyboard.shared, screen = UIScreen.main.bounds
        func post(_ y: CGFloat) async {
            let before = keyboard.frame
            NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: UIScreen.main, userInfo: [
                UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: y, width: screen.width, height: 328),
                UIResponder.keyboardAnimationDurationUserInfoKey: 0.38])
            XCTAssertEqual(keyboard.frame, before)
            await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
        }
        await post(screen.maxY - 328)
        XCTAssertEqual(keyboard.frame.height, 328)
        await post(screen.maxY)
        XCTAssertEqual(keyboard.frame, .zero)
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
