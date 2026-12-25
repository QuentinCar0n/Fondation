import SwiftUI
import XCTest
@testable import FondationKit
@testable import FondationMobile

/// A cut of the link to the Mac keeps what is on screen and the machine in use (issue #8).
@MainActor
final class ReconnectKeepsContentTests: XCTestCase {
    func testLoadedContentStaysDuringACut() {
        XCTAssertFalse(MobileReconnectRules.replacesPage(connected: false, loaded: true))
        XCTAssertTrue(MobileReconnectRules.replacesPage(connected: false, loaded: false))
        XCTAssertFalse(MobileReconnectRules.replacesPage(connected: true, loaded: false))
    }

    func testALoadedTerminalStaysWhenItsAccessCannotBeReadAgain() {
        let had = MobileTerminalAccess.granted(read: true, operate: true), cut = MobileTerminalAccess.failed("cut")
        XCTAssertEqual(MobileReconnectRules.access(cut, was: had, loaded: true), had)
        XCTAssertEqual(MobileReconnectRules.access(cut, was: had, loaded: false), cut, "nothing on screen: the page says it")
        XCTAssertEqual(MobileReconnectRules.access(cut, was: .checking, loaded: true), cut)
        let removed = MobileTerminalAccess.granted(read: false, operate: false)
        XCTAssertEqual(MobileReconnectRules.access(removed, was: had, loaded: true), removed, "the Mac took the right away")
    }

    func testAMacPairedDirectlyIsNotSwappedForAMachineOfTheAccount() {
        let saved = ["http://192.168.1.20:7433", "http://127.0.0.1:52001"]
        func keeps(_ url: String) -> Bool { MobileReconnectRules.keepsMachineInUse(url: URL(string: url)!, saved: saved) }
        XCTAssertTrue(keeps("http://192.168.1.20:7433"))
        XCTAssertFalse(keeps("http://127.0.0.1:52001"), "a machine reached through the account")
        XCTAssertFalse(keeps("http://127.0.0.1:4317"), "the address of a new install: no machine in use yet")
        XCTAssertFalse(keeps("http://192.168.1.99:7433"), "a machine the person removed")
    }

    /// The chip opens above the messages: a short chat, at rest at its top, moves down with it.
    func testAShortChatStartsBelowTheConnectionChip() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        defer { coordinator.teardown(); window.isHidden = true }

        coordinator.apply(MobileTimelineRows(rows: [.block("question", index: 0), .block("reply", index: 1)],
                                             content: { _ in AnyView(Color.gray.frame(height: 40)) }))
        settle(scroll)
        let before = scroll.adjustedContentInset.top
        XCTAssertEqual(scroll.contentOffset.y, -before, accuracy: 0.5)

        for height in [CGFloat(40), 0] {
            scroll.contentInset.top = height
            settle(scroll)
            XCTAssertEqual(scroll.adjustedContentInset.top, before + height, accuracy: 0.5)
            XCTAssertEqual(scroll.contentOffset.y, -(before + height), accuracy: 0.5)
        }
    }

    private func settle(_ scroll: UIScrollView) {
        for _ in 0..<10 {
            scroll.setNeedsLayout()
            scroll.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }
}
