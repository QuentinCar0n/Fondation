import SwiftUI
import XCTest
import FondationKit
@testable import FondationMobile

/// A view that shows nothing until it has read its data must still read it. SwiftUI never runs the `.task` of a
/// `Group` with nothing in it, so these views asked the host for nothing and stayed hidden for good.
@MainActor
final class EmptyViewsLoadTests: XCTestCase {
    private var window: UIWindow!
    private var host: LoopbackHost?

    override func setUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 360, height: 800)
    }

    override func tearDown() async throws {
        window.isHidden = true
        window.rootViewController = nil
        host?.stop()
    }

    private func store(answer: String) async throws -> FondationStoreViewModel {
        let host = try LoopbackHost(answer: answer)
        self.host = host
        return FondationStoreViewModel(baseURL: try await host.start())
    }

    private func wait(_ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(8)
        while !done(), Date() < end { try await Task.sleep(for: .milliseconds(50)) }
    }

    /// Between two lines of a page, as in the app: alone in its window, even an empty Group runs its .task.
    /// Hidden, it takes no room; once the host answered, it is there.
    private func assertAppears(_ view: some View, file: StaticString = #filePath, line: UInt = #line) async throws {
        func page(_ middle: some View) -> UIHostingController<some View> {
            let page = UIHostingController(rootView: VStack(spacing: 0) { Text("Above"); middle; Text("Below") }.frame(width: 360))
            page.safeAreaRegions = [] // the height of the page alone, without the bar of the clock
            return page
        }
        func height(_ page: UIViewController) -> CGFloat { page.view.sizeThatFits(CGSize(width: 360, height: 800)).height }
        let without = height(page(EmptyView())), with = page(view)
        window.rootViewController = with
        window.isHidden = false
        XCTAssertLessThan(height(with), without + 1, "room taken before there is anything to show", file: file, line: line)
        try await wait { height(with) > without + 20 }
        XCTAssertGreaterThan(height(with), without + 20, "nothing on screen after the answer of the host", file: file, line: line)
    }

    func testAMergeInProgressShowsItsBanner() async throws {
        let store = try await store(answer: #"{"operation":"merge","files":[],"unresolved":0,"can_continue":true}"#)
        store.selectedThreadId = "thr-empty-views"
        try await assertAppears(MergeConflictBanner(store: store))
    }

    func testTheWorkflowRunsOfAnIssueShow() async throws {
        let run = #"{"id":"r1","workflow":"Nightly","file":"n.yaml","status":"completed","step":0,"started_ms":1,"updated_ms":2,"transcript":[],"questions":[]}"#
        let store = try await store(answer: "[\(run)]")
        try await assertAppears(MobileWorkflowRunsAbout(store: store, subject: "issue:1"))
    }

    func testARepositoryTheAppDoesNotReachSaysSo() async throws {
        let answer = #"""
        {"configured":true,"appName":"Fondation","slug":"f","clientId":"c","host":"github.com","installUrl":"https://github.com/apps/f",
         "revokeUrl":"https://github.com/r","verificationUri":"https://github.com/v","signedIn":true,"reach":"not-covered"}
        """#
        let store = try await store(answer: answer)
        try await assertAppears(MobilePRAppAccessNotice(store: store, host: "github.com", repository: "owner/name"))
    }

    func testTheAutomationsRowOfTheChatListLoads() async throws {
        let store = try await store(answer: #"{"automations":[],"stopped":false}"#)
        let automations = AutomationsStore()
        window.rootViewController = UIHostingController(rootView: List {
            MobileAutomationsEntry(store: store, sidebar: false, automations: automations)
        })
        window.isHidden = false
        try await wait { automations.available }
        XCTAssertTrue(automations.available, "the row never asked the host")
    }

    /// Why ThreadStatusStrip and MobileConnectionStatusBar keep their Group: its `.onChange` runs, empty or not.
    func testAnEmptyGroupStillHearsAChange() async throws {
        let model = Heard()
        window.rootViewController = UIHostingController(rootView: HearingGroup(model: model))
        window.isHidden = false
        try await Task.sleep(for: .milliseconds(300))
        model.value = 1
        try await wait { model.heard }
        XCTAssertTrue(model.heard)
    }
}

@MainActor @Observable private final class Heard { var value = 0; var heard = false }

private struct HearingGroup: View {
    let model: Heard
    var body: some View {
        VStack {
            Text("Page")
            Group { if model.value == 2 { Text("Later") } }
                .onChange(of: model.value) { _, _ in model.heard = true }
        }
    }
}
