import UIKit
import XCTest
@testable import FondationMobile

/// The composer shows the last words of a dictation, the final text included (#20).
@MainActor
final class DictationAutoScrollTests: XCTestCase {
    /// A field that says it is under a finger, or still bouncing.
    private final class HeldField: UITextView {
        enum Gesture { case none, finger, bounce }
        var gesture = Gesture.none
        override var isTracking: Bool { gesture == .finger }
        override var isDragging: Bool { gesture == .finger }
        override var isDecelerating: Bool { gesture == .bounce }
    }

    private var window: UIWindow!
    private var field: HeldField!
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
        field = HeldField(frame: box.bounds)
        field.font = .systemFont(ofSize: 17)
        box.addSubview(probe)
        box.addSubview(field)
    }

    override func tearDown() async throws { window.isHidden = true }

    private func write(lines: Int, active: Bool) {
        field.text = (1...lines).map { "Line \($0)" }.joined(separator: "\n")
        if probe.follows(active: active) { probe.followEnd() }
    }

    private var end: CGFloat { MobileDictationAutoScroll.ProbeView.bottomOffset(field) }
    private var hidden: CGFloat { end - field.contentOffset.y }

    /// The field goes through `offsets`; `during` runs after the first one, the gesture still on.
    private func scroll(_ gesture: HeldField.Gesture, through offsets: [CGFloat], during: () -> Void = {}) {
        field.gesture = gesture
        for (i, y) in offsets.enumerated() {
            field.contentOffset.y = y
            if i == 0 { during(); field.layoutIfNeeded() }
        }
        field.gesture = .none
    }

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

    /// Back to the bottom, the field goes past the end and bounces. A line that comes during the bounce puts the end lower.
    func testALineDuringTheBounceKeepsTheFollow() {
        write(lines: 12, active: true)
        scroll(.finger, through: [0])
        XCTAssertTrue(probe.paused)
        let old = end
        scroll(.finger, through: [old + 30])
        scroll(.bounce, through: [old + 20, old + 10, old]) { write(lines: 13, active: true) }
        XCTAssertGreaterThan(hidden, 10, "the new line is under the edge when the bounce ends")
        XCTAssertFalse(probe.paused)
        write(lines: 14, active: true)
        XCTAssertEqual(hidden, 0, accuracy: 1)
    }

    /// The last words of the take can be the ones that come during the bounce: nothing else brings them into view.
    func testTheLineOfTheBounceComesIntoViewByItself() async throws {
        write(lines: 12, active: true)
        let old = end
        scroll(.bounce, through: [old + 30, old]) { write(lines: 13, active: true) }
        XCTAssertGreaterThan(hidden, 10)
        for _ in 0..<100 where hidden > 1 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(hidden, 0, accuracy: 1)
    }

    func testAScrollUpPausesAndTheBottomResumes() async throws {
        write(lines: 12, active: true)
        let old = end
        scroll(.finger, through: [old - 5, old - 40]) { write(lines: 13, active: true) }
        write(lines: 14, active: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(field.contentOffset.y, old - 40, accuracy: 1, "someone who reads back is not moved")
        scroll(.finger, through: [old]) // the end of before: the words that came since are still below
        write(lines: 15, active: true)
        XCTAssertGreaterThan(hidden, 20)
        scroll(.finger, through: [end])
        write(lines: 16, active: true)
        XCTAssertEqual(hidden, 0, accuracy: 1)
    }

    /// A quick flick: the field leaves the end after the finger did.
    func testAFlickUpPauses() {
        write(lines: 16, active: true)
        let old = end
        scroll(.bounce, through: [old - 10, old - 60])
        write(lines: 17, active: true)
        XCTAssertEqual(field.contentOffset.y, old - 60, accuracy: 1)
    }
}
