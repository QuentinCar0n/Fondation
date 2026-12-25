import SwiftUI
import XCTest
@testable import FondationMobile

/// The conversation follows the composer when it grows for its files (issue #25).
@MainActor
final class ComposerInsetFollowTests: XCTestCase {
    func testOnlyTheStripOfFilesMovesTheConversation() {
        let closed = MobileFloatingInset(height: 100), open = MobileFloatingInset(height: 190, files: true)
        XCTAssertNotNil(open.motion(after: closed, reduceMotion: false))
        XCTAssertNotNil(closed.motion(after: open, reduceMotion: false))
        XCTAssertNil(open.motion(after: closed, reduceMotion: true))
        XCTAssertNil(MobileFloatingInset(height: 122).motion(after: closed, reduceMotion: false), "a line typed")
        XCTAssertNil(MobileFloatingInset(height: 212, files: true).motion(after: open, reduceMotion: false), "a line typed under the files")
        XCTAssertNil(open.motion(after: MobileFloatingInset(), reduceMotion: false), "the first layout")
    }

    func testTheEndOfTheChatMovesWithTheComposerNotInOneFrame() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let scroll = MobileTimelineScrollView(frame: window.bounds)
        let coordinator = MobileTimelineCollection.Coordinator()
        scroll.delegate = coordinator
        coordinator.attach(scroll)
        window.addSubview(scroll)
        window.isHidden = false
        defer { coordinator.teardown(); window.isHidden = true }

        coordinator.setBottomInset(60)
        coordinator.apply(MobileTimelineRows(rows: (0..<4).map { .block("row\($0)", index: $0) },
                                             content: { _ in AnyView(Color.gray.frame(height: 400)) }))
        for _ in 0..<10 {
            scroll.setNeedsLayout()
            scroll.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let end = scroll.contentOffset.y
        XCTAssertGreaterThan(end, 0)

        coordinator.setBottomInset(82) // a line typed
        XCTAssertEqual(scroll.contentOffset.y, end + 22, accuracy: 0.5)
        XCTAssertEqual(scroll.layer.animationKeys() ?? [], [])

        coordinator.setBottomInset(172, animated: true) // the strip of files
        XCTAssertEqual(scroll.contentOffset.y, end + 112, accuracy: 0.5)
        XCTAssertNotEqual(scroll.layer.animationKeys() ?? [], [])
    }
}
