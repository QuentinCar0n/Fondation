import UIKit
import XCTest
@testable import FondationMobile

/// The composer shows the last words of a dictation, the final text included (#20).
@MainActor
final class DictationAutoScrollTests: XCTestCase {
    private var window: UIWindow!
    private var field: UITextView!
    private var probe: MobileDictationAutoScroll.ProbeView!

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let page = UIViewController()
        window.rootViewController = page
        window.isHidden = false
        let box = UIView(frame: CGRect(x: 20, y: 300, width: 360, height: 120))
        page.view.addSubview(box)
        probe = MobileDictationAutoScroll.ProbeView(frame: box.bounds)
        probe.animated = false
        field = UITextView(frame: box.bounds)
        field.font = .systemFont(ofSize: 17)
        box.addSubview(probe)
        box.addSubview(field)
    }

    override func tearDown() async throws { window.isHidden = true }

    private func write(lines: Int, active: Bool) {
        field.text = (1...lines).map { "Line \($0)" }.joined(separator: "\n")
        if probe.follows(active: active) { probe.followEnd() }
    }

    private var hidden: CGFloat { MobileDictationAutoScroll.ProbeView.bottomOffset(field) - field.contentOffset.y }

    func testTheFinalTextIsFollowed() {
        write(lines: 12, active: true)
        XCTAssertEqual(hidden, 0, accuracy: 1)
        write(lines: 14, active: false) // the take ends and its final text is longer
        XCTAssertEqual(hidden, 0, accuracy: 1)
    }

    func testSomeoneReadingBackIsNotMoved() {
        write(lines: 12, active: true)
        probe.paused = true
        field.contentOffset.y = 0
        write(lines: 14, active: false)
        XCTAssertGreaterThan(hidden, 20)
        write(lines: 15, active: true) // the next take follows again
        XCTAssertEqual(hidden, 0, accuracy: 1)
    }

    func testATextTypedWithNoTakeMovesNothing() {
        write(lines: 12, active: false)
        XCTAssertGreaterThan(hidden, 20)
    }
}
