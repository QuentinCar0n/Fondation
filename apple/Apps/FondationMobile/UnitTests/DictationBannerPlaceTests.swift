import FondationKit
import SwiftUI
import XCTest
@testable import FondationMobile

/// The banners of a dictation and the requests leave the navigation bar free: Back, the menu and New chat stay in reach (#18).
@MainActor
final class DictationBannerPlaceTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
        window = UIWindow(windowScene: scene)
    }

    override func tearDown() async throws {
        MSDictationLive.shared.dismissIssues()
        window.isHidden = true
        window.rootViewController = nil
    }

    private struct Chat: View {
        let row: UIView
        var body: some View {
            NavigationStack {
                ScrollView { Row(view: row).frame(height: 40) }
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { Button("Back") {} }
                        ToolbarItem(placement: .topBarTrailing) { Button("New chat") {} }
                    }
            }
        }
    }

    private struct Row: UIViewRepresentable {
        let view: UIView
        func makeUIView(context: Context) -> UIView { view }
        func updateUIView(_ view: UIView, context: Context) {}
    }

    private func bar(under view: UIView) -> UINavigationBar? {
        (view as? UINavigationBar) ?? view.subviews.lazy.compactMap { self.bar(under: $0) }.first
    }

    /// Back and New chat answer while a banner shows, and no row of the chat moves when it comes and goes.
    private func check<App: View>(at size: DynamicTypeSize = .large, _ app: (Chat) -> App, comes: () -> Void, goes: () -> Void) async throws {
        let row = UIView()
        window.rootViewController = UIHostingController(rootView: app(Chat(row: row)).environment(\.dynamicTypeSize, size))
        window.makeKeyAndVisible()
        func answers() -> Bool {
            guard let bar = bar(under: window), bar.bounds.height > 0 else { return false }
            return [38, bar.bounds.maxX - 38].allSatisfy { x in
                window.hitTest(bar.convert(CGPoint(x: x, y: 22), to: window), with: nil)?.isDescendant(of: bar) == true
            }
        }
        func place() -> CGFloat { row.convert(row.bounds, to: window).minY }
        for _ in 0..<200 where !answers() || row.window == nil || place() < 1 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(answers(), "before the banner, \(size)")
        let rest = place()

        comes()
        for look in 0..<80 { // it comes, stays, and goes
            if look == 50 { goes() }
            try await Task.sleep(for: .milliseconds(20))
            guard answers() else { return XCTFail("the banner takes the taps of the navigation bar, \(size)") }
            guard abs(place() - rest) < 0.5 else { return XCTFail("a row moved from \(rest) to \(place()), \(size)") }
        }
    }

    private func offer(at size: DynamicTypeSize) async throws {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!) // nobody answers there
        try await check(at: size) { $0.msDictationLive(store: store) } comes: {
            MSDictationLive.shared.offerIssues(marked: "[00:00] It crashes.", key: "thread-1", label: "Bug bash")
        } goes: { MSDictationLive.shared.dismissIssues() }
    }

    func testBackAnswersWhileARequestWaits() async throws {
        let suite = "DictationBannerPlaceTests"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let center = NoticeCenter(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let request = AppNotice(id: "pair:1", kind: .pairingRequest, title: "Mac wants to connect")
        try await check { $0.mobileNotices(center) } comes: { center.post(request) } goes: { center.withdraw(notice: request.id) }
        XCTAssertEqual(center.recentNotices.map(\.id), [request.id])
    }

    func testBackAnswersWhileTheOfferShows() async throws { try await offer(at: .large) }

    func testBackAnswersAtTheLargestText() async throws { try await offer(at: .accessibility5) }

    func testTheBannerStandsUnderTheChipOfTheHeader() {
        XCTAssertEqual(MobileHeaderRoom.height([], top: 62), 52, "a page without the chip has a plain bar")
        XCTAssertEqual(MobileHeaderRoom.height([116], top: 62), 54, "the end of the bar")
        XCTAssertEqual(MobileHeaderRoom.height([116, 154], top: 62), 92, "under the chip")
        XCTAssertEqual(MobileHeaderRoom.height([40], top: 62), 52, "a header that left the screen")
    }
}
