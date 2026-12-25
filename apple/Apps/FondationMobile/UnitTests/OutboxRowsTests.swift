import SwiftUI
import XCTest
import FondationKit
@testable import FondationMobile

/// Issue #16: a message the host does not answer is on screen while it is on its way, not only once it waits.
@MainActor
final class OutboxRowsTests: XCTestCase {
    private var window: UIWindow!
    private var message: OutboxMessage!

    override func setUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
        window = UIWindow(windowScene: scene)
        message = OutboxMessage(threadId: MessageOutbox.newThreadId(), text: "Slow words")
    }

    override func tearDown() async throws {
        MessageOutbox.shared.take(message.id)
        window.isHidden = true
    }

    private func height(_ host: UIViewController) -> CGFloat { host.view.sizeThatFits(CGSize(width: 360, height: 800)).height }

    func testAMessageThatGetsNoAnswerShowsAfterAMoment() async throws {
        MessageOutbox.shared.add(message) // connected: it is on its way
        let host = UIHostingController(rootView: MobileThreadOutboxRows(threadId: message.threadId) { _ in }.frame(width: 360))
        host.safeAreaRegions = [] // the height of the view alone, without the bar of the clock
        window.frame = CGRect(x: 0, y: 0, width: 360, height: 800)
        window.rootViewController = host
        window.isHidden = false
        XCTAssertLessThan(height(host), 30, "a fast send shows nothing")
        let end = Date().addingTimeInterval(5)
        while height(host) < 40, Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(height(host), 40, "the message is nowhere on screen")
    }
}
