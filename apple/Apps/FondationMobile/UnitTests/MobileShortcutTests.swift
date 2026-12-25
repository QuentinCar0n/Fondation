import FondationKit
import FondationWidgetCore
import XCTest
@testable import FondationMobile

/// Siri, Shortcuts, the Action button and action links on iPhone and iPad (#3).
@MainActor
final class MobileShortcutTests: XCTestCase {
    /// Nothing listens there: a Mac that does not answer.
    private let nowhere = URL(string: "http://127.0.0.1:9")!
    private let relay = URL(string: "http://127.0.0.1:52001")!

    override func setUp() async throws { ShortcutService.patience = 1 }
    override func tearDown() async throws {
        ShortcutService.patience = 9
        _ = PendingShortcutStore().take()
        MobileComposerInbox.reset()
    }

    private func host(selected: String? = nil) -> (MobileShortcutHost, FondationStoreViewModel) {
        let store = FondationStoreViewModel(baseURL: nowhere)
        store.draftRequested = true
        store.selectedThreadId = selected
        let host = MobileShortcutHost()
        host.attach(store)
        return (host, store)
    }

    // MARK: Errors

    func testWhyNoMacCanBeReached() {
        func blocked(_ url: URL, mac: Bool, signedIn: Bool = false, readable: Bool = true, connected: Bool = false) -> ShortcutFailure? {
            MobileShortcutHost.blocked(hasMac: mac, signedIn: signedIn, accountReadable: readable, connected: connected, url: url,
                                       connectURLs: [relay.absoluteString: "hst_1"])
        }
        XCTAssertEqual(blocked(nowhere, mac: false), .notPaired)
        XCTAssertEqual(blocked(relay, mac: true), .signedOut)
        XCTAssertNil(blocked(relay, mac: true, readable: false)) // Keychain locked: the session may be there
        XCTAssertNil(blocked(relay, mac: true, signedIn: true)) // worth a try
        XCTAssertNil(blocked(nowhere, mac: true)) // paired on the local network
        XCTAssertNil(blocked(nowhere, mac: false, connected: true))
    }

    func testDictationActionsSayWhenNothingRuns() async {
        MSDictationLaunch.install()
        MSDictationLaunch.endOrphanActivities()
        do {
            _ = try await DictationPauseIntent().perform()
            XCTFail("a pause with no dictation reported a success")
        } catch { XCTAssertEqual(error as? DictationIntentError, .notDictating) }
    }

    // MARK: Messages

    func testAMessageToAnUnreachableMacIsKeptOnceAndSaidSo() async {
        let (host, _) = host()
        let chat = "thr_test_\(UUID().uuidString.prefix(6))"
        defer { MobileThreadOutbox.shared.messages(for: chat).forEach { _ = MobileThreadOutbox.shared.take($0.id) } }
        for _ in 0..<2 { // the person runs the shortcut again
            do {
                try await host.send("Run the tests", chatId: chat)
                XCTFail("reported as sent")
            } catch { XCTAssertEqual(error as? ShortcutFailure, .savedForLater) }
        }
        let kept = MobileThreadOutbox.shared.messages(for: chat)
        XCTAssertEqual(kept.map(\.text), ["Run the tests"])
        XCTAssertNotNil(kept.first?.runId)
        XCTAssertNotNil(kept.first?.idempotencyKey)
    }

    func testATaskForAnUnreachableMacIsKeptOnce() async throws {
        let (host, _) = host()
        let defaults = try JSONDecoder().decode(ShortcutDirectory.ProjectDefaults.self,
                                                from: Data(#"{"agentId":"claude-default","runtimeMode":"auto"}"#.utf8))
        let project = "prj_test_\(UUID().uuidString.prefix(6))"
        defer { MobilePendingTasks.shared.tasks.filter { $0.projectId == project }.forEach { MobilePendingTasks.shared.remove($0.key) } }
        for _ in 0..<2 {
            do {
                _ = try await host.start("Fix the login", projectId: project, agentId: nil, defaults: defaults)
                XCTFail("reported as started")
            } catch { XCTAssertEqual(error as? ShortcutFailure, .savedForLater) }
        }
        let kept = MobilePendingTasks.shared.tasks.filter { $0.projectId == project }
        XCTAssertEqual(kept.count, 1)
        XCTAssertNotNil(kept.first?.threadId) // the same chat on every try
    }

    // MARK: Links

    func testLinksAreRouted() throws {
        let host = MobileShortcutHost.shared
        XCTAssertFalse(host.handles(.newChat(.init()))) // widgets and the icon menu keep their direct path
        XCTAssertFalse(host.handles(.chat(id: "t", text: nil, dictate: false)))
        XCTAssertTrue(host.handles(.newChat(.init(dictate: true))))
        XCTAssertTrue(host.handles(.approvals))
        // A prompt link stays with the reader that says the text came from a link.
        XCTAssertFalse(MobileAppShortcuts.open(try XCTUnwrap(URL(string: "fondation://new?prompt=hello"))))
        XCTAssertFalse(MobileAppShortcuts.open(try XCTUnwrap(URL(string: "fondation://approve/req_1"))))
    }

    // MARK: Open and dictate

    /// The launch: the action waits, then runs once.
    func testAWaitingActionOpensOneNewChat() async throws {
        let (host, store) = host(selected: "thr_other") // no composer ever holds this store: no microphone
        var composed = 0
        let token = NotificationCenter.default.addObserver(forName: Notification.Name("fondation.command"), object: "compose", queue: nil) { _ in
            MainActor.assumeIsolated { composed += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        host.open(.newChat(.init(dictate: true)))
        host.runPending(store)
        host.runPending(store)
        try await Task.sleep(for: .milliseconds(500))
        if UIDevice.current.userInterfaceIdiom == .phone { XCTAssertEqual(composed, 1) }
        XCTAssertNil(PendingShortcutStore().take())
    }

    /// A press that cannot dictate says why instead of nothing (#3).
    func testAPressThatCannotDictateSaysWhy() {
        XCTAssertNil(MobileShortcutHost.dictationProblem(available: true, idle: true))
        XCTAssertEqual(MobileShortcutHost.dictationProblem(available: true, idle: false), .dictationBusy)
        XCTAssertEqual(MobileShortcutHost.dictationProblem(available: false, idle: true), .dictationOff)
    }

    /// The whole way in the running app: one ask, and the new chat's own composer starts the dictation.
    func testOneAskStartsDictationInTheNewChat() async throws {
        try XCTSkipUnless(MSGlobalVoice.isAvailable, "no speech recognition on this device")
        MSGlobalVoice.shared.ownerKey = nil
        defer { MobileDictation.shared.cancel(); MSGlobalVoice.shared.ownerKey = nil }
        MobileShortcutHost.shared.open(.newChat(.init(projectId: "prj_test_dictate", dictate: true)))
        let deadline = Date().addingTimeInterval(12)
        while MSGlobalVoice.shared.ownerKey == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(MSGlobalVoice.shared.ownerKey, "draft:prj_test_dictate")
    }
}
