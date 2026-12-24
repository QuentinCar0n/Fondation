import FondationKit
import UIKit
import XCTest

/// A pull down on the request above the composer, or on the composer, never closes the chat (#28).
@MainActor
final class PullDownHoldTests: XCTestCase {
    func testItTakesAPullDownOnly() {
        XCTAssertTrue(PullDownView.takes(velocity: CGPoint(x: 20, y: 400), scrolledDown: false))
        XCTAssertFalse(PullDownView.takes(velocity: CGPoint(x: 0, y: -400), scrolledDown: false), "up scrolls the card")
        XCTAssertFalse(PullDownView.takes(velocity: CGPoint(x: 500, y: 200), scrolledDown: false), "sideways is Back or the pager")
        XCTAssertFalse(PullDownView.takes(velocity: CGPoint(x: 0, y: 400), scrolledDown: true), "a card scrolled down scrolls back first")
    }

    func testAShakingFingerFoldsNothing() {
        XCTAssertFalse(PullDownView.isPull(12, velocity: 900))
        XCTAssertFalse(PullDownView.isPull(30, velocity: 100))
        XCTAssertTrue(PullDownView.isPull(60, velocity: 0))
        XCTAssertTrue(PullDownView.isPull(20, velocity: 900))
    }

    /// The close of the page and the card's own scroll wait. Buttons, and what only watches, do not.
    func testTheCloseWaits() {
        let around = UIView(), page = UIView(), scroll = UIScrollView(), button = UIView()
        around.addSubview(page)
        page.addSubview(scroll)
        page.addSubview(button)
        func on(_ view: UIView, _ g: UIGestureRecognizer) -> UIGestureRecognizer { view.addGestureRecognizer(g); return g }
        XCTAssertTrue(PullDownView.waits(on(around, UIPanGestureRecognizer()), page: page))
        XCTAssertTrue(PullDownView.waits(on(around, UIGestureRecognizer()), page: page))
        XCTAssertTrue(PullDownView.waits(scroll.panGestureRecognizer, page: page))
        XCTAssertFalse(PullDownView.waits(on(button, UIGestureRecognizer()), page: page))
        XCTAssertFalse(PullDownView.waits(on(around, UITapGestureRecognizer()), page: page))
        let watcher = on(page, UIPanGestureRecognizer())
        watcher.cancelsTouchesInView = false
        XCTAssertFalse(PullDownView.waits(watcher, page: page))
    }

    /// The recognizer is on the page of the view, and leaves with it.
    func testItLeavesThePageWithItsView() {
        let page = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = page
        window.isHidden = false
        defer { window.isHidden = true }
        let before = page.view.gestureRecognizers?.count ?? 0
        let view = PullDownView()
        page.view.addSubview(view)
        XCTAssertEqual(page.view.gestureRecognizers?.count ?? 0, before + 1)
        view.removeFromSuperview()
        XCTAssertEqual(page.view.gestureRecognizers?.count ?? 0, before)
    }
}
