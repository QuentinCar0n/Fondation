import UIKit
import XCTest
@testable import FondationMobile

/// The chats home gives the keyboard back on a tap outside the composer or a drag down (issue #24).
@MainActor
final class KeyboardDismissTests: XCTestCase {
    private func composer(keyboardUp: Bool) -> MobileKeyboardDismissView {
        let v = MobileKeyboardDismissView()
        v.frame = CGRect(x: 12, y: 500, width: 370, height: 100)
        v.keyboardUp = { keyboardUp }
        return v
    }

    func testOnlyTouchesOutsideTheComposerCount() {
        let v = composer(keyboardUp: true)
        XCTAssertTrue(v.watches(CGPoint(x: 100, y: -200)))
        XCTAssertFalse(v.watches(CGPoint(x: 100, y: 50)))
    }

    func testNothingIsWatchedWhileTheKeyboardIsDown() {
        XCTAssertFalse(composer(keyboardUp: false).watches(CGPoint(x: 100, y: -200)))
    }

    /// The full chats list: its search field is in the header, so every tap on the page counts, and drags
    /// stay with the list.
    func testATapAnywhereOnTheListPageCounts() {
        let page = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = page
        window.isHidden = false
        defer { window.isHidden = true }
        let before = page.view.gestureRecognizers?.count ?? 0
        let v = MobileKeyboardDismissView(wholePage: true)
        v.frame = page.view.bounds
        v.keyboardUp = { true }
        page.view.addSubview(v)
        let added = (page.view.gestureRecognizers ?? []).suffix(from: before)
        XCTAssertEqual(added.count, 1)
        XCTAssertTrue(added.first is UITapGestureRecognizer && added.first?.cancelsTouchesInView == false)
        XCTAssertTrue(v.watches(CGPoint(x: 200, y: 400)))
        v.keyboardUp = { false }
        XCTAssertFalse(v.watches(CGPoint(x: 200, y: 400)))
    }

    func testOnlyADragDownDismisses() {
        XCTAssertTrue(MobileKeyboardDismissView.isDownward(CGPoint(x: 4, y: 40)))
        XCTAssertFalse(MobileKeyboardDismissView.isDownward(CGPoint(x: 0, y: 8)))
        XCTAssertFalse(MobileKeyboardDismissView.isDownward(CGPoint(x: 0, y: -60)))
        XCTAssertFalse(MobileKeyboardDismissView.isDownward(CGPoint(x: 60, y: 40)))
    }

    /// The recognizers sit on the page's view and never take a touch from what is under the finger.
    func testThePageKeepsItsTouches() {
        let page = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = page
        window.isHidden = false
        let before = page.view.gestureRecognizers?.count ?? 0
        let v = composer(keyboardUp: true)
        page.view.addSubview(v)
        let added = (page.view.gestureRecognizers ?? []).suffix(from: before)
        XCTAssertEqual(added.count, 2)
        XCTAssertTrue(added.allSatisfy { !$0.cancelsTouchesInView && !$0.delaysTouchesEnded })
        v.removeFromSuperview()
        XCTAssertEqual(page.view.gestureRecognizers?.count ?? 0, before)
        window.isHidden = true
    }
}
