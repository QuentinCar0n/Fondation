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

    /// The home and the full list of chats, both alive all the time, with a chat above each of them. The list has a taller header.
    private struct Pages: View {
        final class Place: ObservableObject { @Published var path: [MobileRoute] = [] }
        @ObservedObject var place: Place
        let store: FondationStoreViewModel

        var body: some View {
            MobileChatsPager(enabled: true, path: $place.path) { stack($0, extra: 0) } list: { stack($0, extra: 120) }
        }

        private func stack(_ path: Binding<[MobileRoute]>, extra: CGFloat) -> some View {
            NavigationStack(path: path) {
                page.safeAreaInset(edge: .top, spacing: 0) { Color.clear.frame(height: extra) }
                    .navigationDestination(for: MobileRoute.self) { _ in page }
            }
        }

        private var page: some View {
            ScrollView { Text("Row") }.navigationBarTitleDisplayMode(.inline).navigationTitle("Page").mobileConnectionStatus(store)
        }
    }

    /// The banner stands right under the header on screen, whatever header the pages beside and under it have.
    func testOnlyTheHeaderOnScreenCounts() async throws {
        let place = Pages.Place(), store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        window.rootViewController = UIHostingController(rootView: Pages(place: place, store: store))
        window.makeKeyAndVisible()
        let steps: [(name: String, path: [MobileRoute], tall: Bool)] = [
            ("home", [], false), ("chat over the home", [.thread("a")], false), ("home again", [], false), ("list", [.chatsList], true),
            ("chat over the list", [.chatsList, .thread("a")], false), ("list again", [.chatsList], true), ("home at the end", [], false)]
        for step in steps {
            place.path = step.path
            try await Task.sleep(for: .milliseconds(1200))
            let ends = Array(MobileHeaderRoom.shared.ends.values), height = MobileHeaderRoom.height(ends, top: window.safeAreaInsets.top)
            // A bar has about 54 points, the chip of the connection 40 more, the header of the list 120 more.
            XCTAssertEqual(height > 130, step.tall, "\(step.name): \(height), headers end at \(ends)")
        }
    }

    /// Both have the same place: the banner of a dictation waits until the request is answered or closed.
    func testABannerOfADictationWaitsForARequest() async throws {
        let suite = "DictationBannerPlaceTests"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let center = NoticeCenter(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertFalse(MSDictationLiveBanners.waits(for: center))
        for id in ["pair:1", "pair:2"] { center.post(AppNotice(id: id, kind: .pairingRequest, title: "Mac wants to connect")) }
        XCTAssertTrue(MSDictationLiveBanners.waits(for: center))
        center.withdraw(notice: "pair:1")
        XCTAssertTrue(MSDictationLiveBanners.waits(for: center), "the second request comes next")
        center.hideNoticeBanner("pair:2")
        XCTAssertFalse(MSDictationLiveBanners.waits(for: center), "closed: it stays in the inbox only")
    }

    /// At the largest text the words of a request scroll in the space they have, and its buttons stay on the screen.
    func testARequestIsNeverTallerThanItsPlace() {
        let request = AppNotice(id: "device:1", kind: .deviceApproval, title: "iPad wants to join your Fondation account",
                                body: "Approve only if it shows this code.", code: "783A-MRRV-TGP8-1")
        func height(_ size: DynamicTypeSize, in space: CGFloat) -> CGFloat {
            let card = AppNoticeCard(notice: request, banner: true, more: 1).environment(\.dynamicTypeSize, size)
            return UIHostingController(rootView: card).sizeThatFits(in: CGSize(width: 296, height: space)).height // a screen of 320 points
        }
        XCTAssertGreaterThan(height(.accessibility5, in: 5000), 420, "the card must be too tall for this test to say anything")
        XCTAssertLessThanOrEqual(height(.accessibility5, in: 420), 420)
        XCTAssertEqual(height(.large, in: 420), height(.large, in: 5000), "the usual sizes keep their card")
        let code = ApprovalCodeText("783A-MRRV-TGP8-1").textFont(17, weight: .semibold, design: .monospaced).environment(\.dynamicTypeSize, .accessibility5)
        XCTAssertLessThanOrEqual(UIHostingController(rootView: code).sizeThatFits(in: CGSize(width: 268, height: 5000)).width, 268, "a group is cut")
    }

    func testTheBannerStandsUnderTheChipOfTheHeader() {
        XCTAssertEqual(MobileHeaderRoom.height([], top: 62), 52, "a page without the chip has a plain bar")
        XCTAssertEqual(MobileHeaderRoom.height([116], top: 62), 54, "the end of the bar")
        XCTAssertEqual(MobileHeaderRoom.height([116, 154], top: 62), 92, "under the chip")
        XCTAssertEqual(MobileHeaderRoom.height([40], top: 62), 52, "a header that left the screen")
    }
}
