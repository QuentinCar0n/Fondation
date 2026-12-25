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

    func testACloneInProgressShowsItsBanner() async throws {
        let store = try await store(answer: #"{"phase":"cloning","message":"Receiving objects"}"#)
        try await assertAppears(MobileThreadB2CloneBanner(store: store, projectId: "p1", projectName: "Soma"))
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

    /// Opened while the Mac does not answer (a tap on a notification, a cut), then the Mac is back.
    private func assertLoadsWhenTheMacIsBack<Page: View>(answer: String, _ page: (FondationStoreViewModel, AutomationsStore) -> Page,
                                                         loaded: (AutomationsStore) -> Bool, line: UInt = #line) async throws {
        let store = FondationStoreViewModel(baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:9")))
        let automations = AutomationsStore()
        window.rootViewController = UIHostingController(rootView: NavigationStack { page(store, automations) })
        window.isHidden = false
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(loaded(automations), line: line)
        let host = try LoopbackHost(answer: answer)
        self.host = host
        store.baseURL = try await host.start()
        store.isConnected = true
        try await wait { loaded(automations) }
        XCTAssertTrue(loaded(automations), "the page did not ask again", line: line)
    }

    func testTheAutomationsPageLoadsWhenTheMacIsBack() async throws {
        try await assertLoadsWhenTheMacIsBack(answer: #"{"automations":[],"stopped":false}"#,
                                              { MobileAutomationsList(store: $0, automations: $1) }, loaded: { $0.available })
    }

    func testThePageOfAnAutomationLoadsWhenTheMacIsBack() async throws {
        let answer = #"""
        {"automation":{"active_run_id":null,"created_at":1,"enabled":true,"glyph":"🌙","id":"aut_01","last_run":null,"name":"Nights","needs_review":0,
         "next_run_at":null,"queued":0,"running":false,"scope":{"kind":"projects","project_ids":["beta"]},
         "settings":{"budget_usd":4.0,"draft_pr":true,"issue_timeout_minutes":90,"label":"fondation:auto","max_tries":2,"model":null,"provider":null},
         "template":"nightly_issue_fixer","tint":["#1e3a8a","#7c3aed"],"trigger":{"endTime":"06:00","timeOfDay":"02:00","weekdays":[0]},
         "unseen_digest":null,"updated_at":1,"window_open":false},
         "last_run":null,"last_run_items":[],"projects":[],"queue":[],"review":[],
         "stats":{"avg_minutes":null,"cost_last_night":0,"fixed_this_week":0,"success_rate":null},"stopped":false}
        """#
        try await assertLoadsWhenTheMacIsBack(answer: answer, { MobileAutomationPage(store: $0, automationId: "aut_01", automations: $1) },
                                              loaded: { $0.details["aut_01"] != nil })
    }

    /// Why ThreadStatusStrip keeps its Group: its `.onChange` runs, empty or not.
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
