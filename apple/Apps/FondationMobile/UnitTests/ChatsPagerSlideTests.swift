import SwiftUI
import XCTest
@testable import FondationMobile

/// The slide between the new chat and the full list moves the two pages, it never evaluates them: the
/// list of several hundred chats was built again at every frame of a drag.
@MainActor
final class ChatsPagerSlideTests: XCTestCase {
    @Observable @MainActor final class Route { var path: [MobileRoute] = [] }

    /// Plain counters: a page body that writes here never invalidates a view.
    @MainActor final class Count { var home = 0, list = 0 }

    private struct Page: View {
        let count: () -> Void
        var body: some View {
            let _ = count()
            Color.gray
        }
    }

    private struct Host: View {
        @Bindable var route: Route
        let count: Count
        var body: some View {
            MobileChatsPager(enabled: true, path: $route.path) { stack in
                MobilePagerPage(key: stack.wrappedValue, stack: stack) { _ in Page { count.home += 1 } }
            } list: { stack in
                MobilePagerPage(key: stack.wrappedValue, stack: stack) { _ in Page { count.list += 1 } }
            }
        }
    }

    private var window: UIWindow!
    private let route = Route()
    private let count = Count()

    override func setUp() async throws {
        // In the app's scene: without one SwiftUI builds no navigation controller, and nothing slides.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        window.rootViewController = UIHostingController(rootView: Host(route: route, count: count))
        window.isHidden = false
        run(0.3)
        XCTAssertEqual([count.home, count.list], [1, 1])
    }

    override func tearDown() async throws { window.isHidden = true }

    func testAFingerThatPullsTheListInMovesThePagesOnly() throws {
        let finger = try XCTUnwrap(MobilePagerWalk.shared.finger)
        for x in stride(from: CGFloat(10), through: 300, by: 10) {
            finger(.move(open: true, x: x))
            run(0.01)
        }
        finger(.lift(open: true, x: 300, predicted: 300))
        run(0.8)
        XCTAssertEqual(route.path, [.chatsList])
        XCTAssertEqual(try listX(), 0, accuracy: 2)
        XCTAssertEqual([count.home, count.list], [1, 1])
    }

    func testAShortPullGoesBack() throws {
        let finger = try XCTUnwrap(MobilePagerWalk.shared.finger)
        finger(.move(open: true, x: 60))
        finger(.lift(open: true, x: 60, predicted: 80))
        run(0.8)
        XCTAssertEqual(route.path, [])
    }

    func testATapMovesThePagesOnly() {
        route.path = [.chatsList]
        run(0.8)
        route.path = []
        run(0.8)
        XCTAssertEqual([count.home, count.list], [1, 1])
    }

    /// A second tap in the middle of a slide turns it back from where the list is drawn, without a jump.
    func testASlideTurnsBackFromWhereItIs() throws {
        XCTAssertEqual(try listX(), -window.bounds.width, accuracy: 2)
        route.path = [.chatsList]
        let limit = Date().addingTimeInterval(2)
        while try listX() < -300, Date() < limit { run(0.004) }
        let caught = try listX()
        XCTAssertGreaterThan(caught, -300)
        XCTAssertLessThan(caught, 0)
        route.path = []
        run(0.004)
        XCTAssertLessThan(try listX(), 0)
        run(0.8)
        XCTAssertEqual(try listX(), -window.bounds.width, accuracy: 2)
        XCTAssertEqual([count.home, count.list], [1, 1])
    }

    /// A chat opened from the list is a change of the list's own stack: that page follows, not the other.
    func testAChatOpenedFromTheListReachesItsPage() {
        route.path = [.chatsList]
        run(0.8)
        route.path = [.chatsList, .thread("a")]
        run(0.3)
        XCTAssertEqual([count.home, count.list], [1, 2])
    }

    /// Left edge of the list in the window, as drawn now.
    private func listX() throws -> CGFloat {
        let list = try XCTUnwrap(MobilePagerWalk.shared.page?())
        let layer = list.layer.presentation() ?? list.layer
        return layer.convert(CGPoint.zero, to: window.layer.presentation() ?? window.layer).x
    }

    private func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
}
