import XCTest
@testable import FondationMobile

@MainActor
final class PadNavigationModelTests: XCTestCase {
    func test_openThread_selectsChatsAndThread() {
        let m = PadNavigationModel()
        m.tab = .bots
        m.route(.openThread("t1"))
        XCTAssertEqual(m.tab, .chats)
        XCTAssertEqual(m.chatsSelection, .thread("t1"))
        XCTAssertEqual(m.chatsPath, [])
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
        m.applyHiddenTabs("PRs")
        XCTAssertEqual(m.tab, .chats)
        XCTAssertEqual(m.visibleTabs(hiddenTabsRaw: "PRs,Issues"), [.chats, .bots, .usage, .settings])
    }

    func test_setTab_hiddenTab_fallsBackToChats() {
        let m = PadNavigationModel()
        m.setTab(.usage, hiddenTabsRaw: "Usage")
        XCTAssertEqual(m.tab, .chats)
        m.setTab(.pullRequests, hiddenTabsRaw: "Usage")
        XCTAssertEqual(m.tab, .pullRequests)
        m.setTab(.bots, hiddenTabsRaw: "Chats,PRs,Issues,Usage")
        XCTAssertEqual(m.tab, .bots)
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

    func test_sidebarProject_setsChatsAndFilter_allChatsClearsIt() {
        let m = PadNavigationModel()
        m.tab = .bots
        m.select(.project("p1"), hiddenTabsRaw: "")
        XCTAssertEqual(m.tab, .chats)
        XCTAssertEqual(m.chatsProjectFilter, "p1")
        XCTAssertEqual(m.sidebarItem(hiddenTabsRaw: ""), .project("p1"))
        m.select(.allChats, hiddenTabsRaw: "")
        XCTAssertNil(m.chatsProjectFilter)
        XCTAssertEqual(m.sidebarItem(hiddenTabsRaw: ""), .allChats)
        m.select(.project("p2"), hiddenTabsRaw: "")
        m.select(.tab(.chats), hiddenTabsRaw: "")
        XCTAssertNil(m.chatsProjectFilter)
        XCTAssertEqual(m.tab, .chats)
    }

    func test_sidebarItem_otherTabKeepsFilter_hiddenTabFallsBackToChats() {
        let m = PadNavigationModel()
        m.select(.project("p1"), hiddenTabsRaw: "")
        m.select(.tab(.bots), hiddenTabsRaw: "")
        XCTAssertEqual(m.sidebarItem(hiddenTabsRaw: ""), .tab(.bots))
        XCTAssertEqual(m.chatsProjectFilter, "p1")
        m.tab = .usage
        XCTAssertEqual(m.sidebarItem(hiddenTabsRaw: "Usage"), .project("p1"))
        // A hidden tab never becomes the selection: Chats, filter cleared.
        m.select(.tab(.pullRequests), hiddenTabsRaw: "PRs")
        XCTAssertEqual(m.tab, .chats)
        XCTAssertNil(m.chatsProjectFilter)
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
