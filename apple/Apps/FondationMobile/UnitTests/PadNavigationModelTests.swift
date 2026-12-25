import XCTest
@testable import FondationMobile

@MainActor
final class PadNavigationModelTests: XCTestCase {
    func test_openThread_selectsChatsAndThread() {
        let m = PadNavigationModel()
        m.tab = .usage
        m.route(.openThread("t1"))
        XCTAssertEqual(m.tab, .chats)
        XCTAssertEqual(m.chatsSelection, .thread("t1"))
        XCTAssertEqual(m.chatsPath, [])
    }

    /// A press while a new chat is dictated goes back to that draft, on whatever tab the iPad is (#3).
    func test_dictationDraft_showsTheDraftBeingDictated() {
        let m = PadNavigationModel()
        m.route(.openThread("t1"))
        m.tab = .usage
        m.route(.dictationDraft(key: "draft:p1", homeProjectId: "p2"))
        XCTAssertEqual(m.tab, .chats)
        XCTAssertEqual(m.chatsSelection, .draft("p1"))
        m.route(.openThread("t1"))
        m.route(.dictationDraft(key: "draft:p2", homeProjectId: "p2")) // the start page holds that draft
        XCTAssertNil(m.chatsSelection)
        XCTAssertTrue(m.chatsPath.isEmpty)
        m.route(.draft(projectId: "p2"))
        m.route(.screen(.terminal(threadId: "t1", terminalId: nil)))
        m.route(.dictationDraft(key: "draft:p2", homeProjectId: "p2"))
        XCTAssertEqual(m.chatsSelection, .draft("p2"), "its own page is open")
        XCTAssertTrue(m.chatsPath.isEmpty)
    }

    func test_compose_clearsSelection() {
        let m = PadNavigationModel()
        m.route(.openThread("t1"))
        m.route(.compose)
        XCTAssertNil(m.chatsSelection)
        XCTAssertEqual(m.tab, .chats)
    }

    func test_screen_pushesOnTopOfSelection() {
        let m = PadNavigationModel()
        m.route(.openThread("t1"))
        let r = MobileScreensRoute.terminal(threadId: "t1", terminalId: nil)
        m.route(.screen(r))
        XCTAssertEqual(m.chatsPath, [.screen(r)])
        XCTAssertEqual(m.chatsSelection, .thread("t1"))
    }

    func test_replaceScreen_root_replacesPath() {
        let m = PadNavigationModel()
        m.route(.openThread("t1"))
        m.route(.screen(.addProject))
        let r = MobileScreensRoute.review(threadId: "t1")
        m.route(.replaceScreen(r, root: true))
        XCTAssertEqual(m.chatsPath, [.screen(r)])
    }

    func test_replaceDraftInstant_keepsInspectorState() {
        let m = PadNavigationModel()
        m.chatsSelection = .draft("p")
        m.setInspector(.init(isOpen: true, surface: .files), for: "draft:p")
        m.route(.replaceTop(threadId: "t2", instant: true))
        XCTAssertEqual(m.chatsSelection, .thread("t2"))
        XCTAssertEqual(m.inspector(for: "t2"), .init(isOpen: true, surface: .files))
    }

    func test_replaceTopInstant_ignoredWhenNotOnDraft() {
        let m = PadNavigationModel()
        m.chatsSelection = .thread("t1")
        m.route(.replaceTop(threadId: "t2", instant: true))
        XCTAssertEqual(m.chatsSelection, .thread("t1"))
    }

    func test_threadNotFound_clearsSelection() {
        let m = PadNavigationModel()
        m.chatsSelection = .thread("t1")
        m.route(.threadNotFound("t0"))
        XCTAssertEqual(m.chatsSelection, .thread("t1"))
        m.route(.threadNotFound("t1"))
        XCTAssertNil(m.chatsSelection)
        XCTAssertTrue(m.unavailableThreads.contains("t1"))
    }

    func test_hidingCurrentTab_fallsBackToChats() {
        let m = PadNavigationModel()
        m.tab = .pullRequests
        // Issues still on: the shared tab stays, on its Issues list.
        m.applyHiddenTabs("PRs")
        XCTAssertEqual(m.tab, .pullRequests)
        m.applyHiddenTabs("PRs,Issues")
        XCTAssertEqual(m.tab, .chats)
        XCTAssertEqual(m.visibleTabs(hiddenTabsRaw: "PRs,Issues"), [.chats, .usage, .settings])
        XCTAssertEqual(m.visibleTabs(hiddenTabsRaw: ""), [.chats, .pullRequests, .usage, .settings])
    }

    func test_issuesOpenTheSharedTab() {
        let m = PadNavigationModel()
        m.setTab(.issues, hiddenTabsRaw: "")
        XCTAssertEqual(m.tab, .pullRequests)
        XCTAssertEqual(UserDefaults.standard.string(forKey: MobilePullRequestsTab.reviewSectionKey), "issues")
    }

    func test_setTab_hiddenTab_fallsBackToChats() {
        let m = PadNavigationModel()
        m.setTab(.usage, hiddenTabsRaw: "Usage")
        XCTAssertEqual(m.tab, .chats)
        m.setTab(.pullRequests, hiddenTabsRaw: "Usage")
        XCTAssertEqual(m.tab, .pullRequests)
        m.setTab(.settings, hiddenTabsRaw: "Chats,PRs,Issues,Usage")
        XCTAssertEqual(m.tab, .settings)
    }

    /// Navigation flow 2026-12-19: Bots is a page of Chats, not a tab; asking for it pushes the page.
    func test_bots_isAPageOfChats() {
        let m = PadNavigationModel()
        m.setTab(.usage, hiddenTabsRaw: "")
        m.setTab(.bots, hiddenTabsRaw: "")
        XCTAssertEqual(m.tab, .chats)
        XCTAssertEqual(m.chatsPath, [.screen(.bots())])
        XCTAssertFalse(m.visibleTabs(hiddenTabsRaw: "").contains(.bots))
    }

    func test_pendingInsert_onlyForTargetThread() {
        let m = PadNavigationModel()
        m.route(.prStartThread(projectId: "p", threadId: "t9", text: "hello"))
        XCTAssertEqual(m.chatsSelection, .thread("t9"))
        XCTAssertNil(m.takePendingInsert(threadId: "t1", projectId: "p"))
        XCTAssertEqual(m.takePendingInsert(threadId: "t9", projectId: "p"), "hello")
        XCTAssertNil(m.takePendingInsert(threadId: "t9", projectId: "p"))

        m.route(.prStartThread(projectId: "p", threadId: nil, text: "hello"))
        XCTAssertEqual(m.chatsSelection, .draft("p"))
        XCTAssertEqual(m.takePendingInsert(threadId: nil, projectId: "p"), "hello")
    }

    func test_twoModels_independentInspector() {
        let a = PadNavigationModel()
        let b = PadNavigationModel()
        a.toggleInspector(for: "t1")
        XCTAssertTrue(a.inspector(for: "t1").isOpen)
        XCTAssertFalse(b.inspector(for: "t1").isOpen)
    }

    func test_openSettings_selectsSettingsTab() {
        let m = PadNavigationModel()
        m.route(.openSettings)
        XCTAssertEqual(m.tab, .settings)
    }

    func test_replaceTopInstant_fromHome_selectsThread() {
        let m = PadNavigationModel()
        m.route(.replaceTop(threadId: "t2", instant: true))
        XCTAssertEqual(m.chatsSelection, .thread("t2"))
    }

    func test_replaceTopNonInstant_selectsThreadAndClearsPath() {
        let m = PadNavigationModel()
        m.route(.openThread("t1"))
        m.route(.screen(.addProject))
        m.setInspector(.init(isOpen: true, surface: .files), for: "t1")
        m.route(.replaceTop(threadId: "t2", instant: false))
        XCTAssertEqual(m.chatsSelection, .thread("t2"))
        XCTAssertEqual(m.chatsPath, [])
        XCTAssertEqual(m.inspector(for: "t2"), .init(isOpen: true, surface: .files))
    }

    func test_reopeningThread_clearsUnavailableFlag() {
        let m = PadNavigationModel()
        for open: PadEntry in [.openThread("t1"), .replaceTop(threadId: "t1", instant: false),
                               .prStartThread(projectId: "p", threadId: "t1", text: "x")] {
            m.route(.threadNotFound("t1"))
            XCTAssertTrue(m.unavailableThreads.contains("t1"))
            m.route(open)
            XCTAssertFalse(m.unavailableThreads.contains("t1"))
        }
    }

    func test_threadNotFound_setsLastUnavailable_clearedByCompose() {
        let m = PadNavigationModel()
        m.chatsSelection = .thread("t1")
        m.route(.threadNotFound("t0")) // not the selection: nothing to show
        XCTAssertNil(m.lastUnavailableThread)
        m.route(.threadNotFound("t1"))
        XCTAssertEqual(m.lastUnavailableThread, "t1")
        m.route(.compose)
        XCTAssertNil(m.lastUnavailableThread)
        for next: PadEntry in [.openThread("t2"), .draft(projectId: "p")] {
            m.chatsSelection = .thread("t1")
            m.route(.threadNotFound("t1"))
            XCTAssertEqual(m.lastUnavailableThread, "t1")
            m.route(next)
            XCTAssertNil(m.lastUnavailableThread)
        }
    }
}
