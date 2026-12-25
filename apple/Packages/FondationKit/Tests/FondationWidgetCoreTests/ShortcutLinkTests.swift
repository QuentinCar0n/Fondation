import Foundation
import Testing
@testable import FondationWidgetCore

/// `fondation://` addresses of the actions (#3).
@Suite struct ShortcutLinkTests {
    private func link(_ s: String) -> ShortcutLink? { URL(string: s).flatMap(ShortcutLink.init(url:)) }

    @Test(arguments: [
        ShortcutLink.newChat(.init()),
        .newChat(.init(projectId: "prj_1", agentId: "codex-default", macId: "A1", text: "Fix a & b?\nThen push #3", dictate: true)),
        .chat(id: "thr_1", text: nil, dictate: false),
        .chat(id: "thr_1", text: "50% + 1 = été", dictate: true),
        .project(id: "prj_1"),
        .worktree(path: "/Users/me/My Code/app-wt"),
        .pullRequest(number: 42, projectId: "prj_1"),
        .pullRequest(number: 42, projectId: nil),
        .approvals, .status, .mac(id: "A1"),
        .dictation(.stop), .dictation(.pause), .dictation(.resume),
    ])
    func everyActionReadsItsOwnAddress(_ l: ShortcutLink) {
        #expect(ShortcutLink(url: l.url) == l)
    }

    @Test func documentedForms() {
        #expect(link("fondation://new?dictate=1") == .newChat(.init(dictate: true)))
        #expect(link("fondation://dictation/start") == .newChat(.init(dictate: true)))
        #expect(link("fondation://dictation/stop") == .dictation(.stop))
        #expect(link("fondation://thread/thr_9") == .chat(id: "thr_9", text: nil, dictate: false))
        #expect(link("FONDATION://pr/12?project=prj_1") == .pullRequest(number: 12, projectId: "prj_1"))
    }

    @Test(arguments: [
        "https://new", "fondation://", "fondation://thread", "fondation://thread/", "fondation://pr/abc", "fondation://pr/0",
        "fondation://pr/-1", "fondation://project", "fondation://worktree", "fondation://worktree?path=relative",
        "fondation://dictation", "fondation://dictation/erase", "fondation://mac", "fondation://unknown", "fondation://thread/a%20b",
        "fondation://approve/req_1", "fondation://send?text=hi",
    ])
    func refusesWhatItDoesNotKnow(_ s: String) { #expect(link(s) == nil) }

    @Test func promptLinksStayWithTheirOwnReader() {
        #expect(link("fondation://new?prompt=hi") == nil)
        #expect(link("fondation://new?repo=a/b&pr=3") == nil)
    }

    @Test func longTextIsCutAndBadIdsAreDropped() {
        let url = ShortcutLink.newChat(.init(text: String(repeating: "a", count: 20_000))).url
        guard case .newChat(let n)? = ShortcutLink(url: url) else { Issue.record("not a new chat"); return }
        #expect(n.text?.count == ShortcutLink.maxText)
        #expect(link("fondation://new?project=a%2Fb") == .newChat(.init()))
    }
}

/// "Open and dictate" asked before any screen exists.
@Suite struct PendingShortcutStoreTests {
    private let store: PendingShortcutStore
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let dictate = ShortcutLink.newChat(.init(dictate: true))

    init() {
        let name = "PendingShortcutStoreTests.\(UUID().uuidString)"
        store = PendingShortcutStore(defaults: UserDefaults(suiteName: name)!)
    }

    @Test func runsOnce() {
        store.put(dictate, now: now)
        #expect(store.take(now: now.addingTimeInterval(20)) == dictate)
        #expect(store.take(now: now.addingTimeInterval(21)) == nil)
    }

    @Test func aStalePressNeverOpensTheMicrophone() {
        store.put(dictate, now: now)
        #expect(store.take(now: now.addingTimeInterval(PendingShortcutStore.lifetime + 1)) == nil)
        #expect(store.take(now: now) == nil) // and it is gone, not kept for later
    }

    @Test func aClockSetBackDoesNotKeepItAlive() {
        store.put(dictate, now: now)
        #expect(store.take(now: now.addingTimeInterval(-3600)) == nil)
    }

    @Test func theNewestAskWins() {
        store.put(dictate, now: now)
        store.put(.chat(id: "thr_1", text: nil, dictate: false), now: now)
        #expect(store.take(now: now) == .chat(id: "thr_1", text: nil, dictate: false))
        #expect(store.take(now: now) == nil)
    }
}
