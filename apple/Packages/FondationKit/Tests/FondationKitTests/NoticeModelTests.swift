import Foundation
import Testing
@testable import FondationKit

@Suite("Notice engine")
struct NoticeEngineTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let away = NoticeContext(appActive: false)
    let here = NoticeContext(appActive: true)

    func finished(_ thread: String = "t1", run: String = "r1") -> NoticeDraft {
        NoticeDraft(key: NoticeKeys.finished(thread), occurrence: "idle:\(run)", category: .turnFinished,
                    title: "Fix login", body: "Finished", threadId: thread)
    }

    func failed(_ thread: String = "t1", run: String) -> NoticeDraft {
        NoticeDraft(key: NoticeKeys.failed(thread), occurrence: "failed:\(run)", category: .failed,
                    title: "Fix login", body: "Failed", threadId: thread)
    }

    @Test func backgroundDeliversSystemAndSound() {
        var e = NoticeEngine()
        let d = e.submit(finished(), preferences: .default, context: away, now: t0)
        #expect(d.reason == .delivered)
        #expect(d.surfaces.isSuperset(of: [.system, .sound, .history, .badge]))
        #expect(!d.surfaces.contains(.banner))
        #expect(e.unreadCount == 1)
    }

    @Test func foregroundShowsBannerNotSystem() {
        var e = NoticeEngine()
        let d = e.submit(finished(), preferences: .default, context: here, now: t0)
        #expect(d.surfaces.contains(.banner))
        #expect(!d.surfaces.contains(.system))
        #expect(e.orderedBanners.count == 1)
    }

    @Test func sameEventTwiceIsDropped() {
        var e = NoticeEngine()
        _ = e.submit(finished(), preferences: .default, context: away, now: t0)
        let d = e.submit(finished(), preferences: .default, context: away, now: t0.addingTimeInterval(1))
        #expect(d.reason == .duplicate)
        #expect(d.surfaces.isEmpty)
        #expect(e.history.count == 1)
        #expect(e.history[0].count == 1)
    }

    @Test func repeatedFailuresCoalesceWithCount() {
        var e = NoticeEngine()
        let first = e.submit(failed(run: "r1"), preferences: .default, context: away, now: t0)
        let second = e.submit(failed(run: "r2"), preferences: .default, context: away, now: t0.addingTimeInterval(30))
        let third = e.submit(failed(run: "r3"), preferences: .default, context: away, now: t0.addingTimeInterval(60))
        #expect(first.surfaces.contains(.system))
        #expect(second.reason == .coalesced && !second.surfaces.contains(.system))
        #expect(third.reason == .coalesced)
        #expect(e.history.count == 1)
        #expect(e.history[0].count == 3)
        #expect(e.history[0].displayTitle == "Fix login (3)")
    }

    @Test func repeatAfterWindowAlertsAgain() {
        var e = NoticeEngine()
        _ = e.submit(failed(run: "r1"), preferences: .default, context: away, now: t0)
        let later = e.submit(failed(run: "r2"), preferences: .default, context: away, now: t0.addingTimeInterval(11 * 60))
        #expect(later.reason == .delivered)
        #expect(later.surfaces.contains(.system))
        #expect(e.history.count == 1)
    }

    @Test func openApprovalCoalescesUntilResolved() {
        var e = NoticeEngine()
        let ask = { (n: String) in
            NoticeDraft(key: NoticeKeys.attention("t1"), occurrence: n, category: .approval, title: "T", threadId: "t1")
        }
        _ = e.submit(ask("a"), preferences: .default, context: here, now: t0)
        let again = e.submit(ask("b"), preferences: .default, context: here, now: t0.addingTimeInterval(3600))
        #expect(again.reason == .coalesced)
        #expect(e.orderedBanners.first?.record.count == 2)
        let resolved = e.resolve(key: NoticeKeys.attention("t1"))
        #expect(resolved)
        #expect(e.orderedBanners.isEmpty)
        let next = e.submit(ask("c"), preferences: .default, context: here, now: t0.addingTimeInterval(3700))
        #expect(next.reason == .delivered)
        #expect(next.surfaces.contains(.banner))
    }

    @Test func viewingThreadNeverNotifies() {
        var e = NoticeEngine()
        let ctx = NoticeContext(appActive: true, viewingThreadId: "t1")
        let d = e.submit(finished(), preferences: .default, context: ctx, now: t0)
        #expect(d.reason == .viewingThread)
        #expect(d.surfaces.isEmpty)
        #expect(e.history.isEmpty)
    }

    /// The main chat on screen already says it, with the request to answer (#28).
    @Test func mainChatOnScreenShowsNoBannerForAnotherChat() {
        var e = NoticeEngine()
        let ctx = NoticeContext(appActive: true, viewingThreadId: "main", viewingMainChat: true)
        let d = e.submit(finished(), preferences: .default, context: ctx, now: t0)
        #expect(d.surfaces == [.history, .badge])
        #expect(e.orderedBanners.isEmpty)
        let machine = NoticeDraft(key: "host", category: .hostHealth, title: "Mac", body: "Disk almost full")
        #expect(e.submit(machine, preferences: .default, context: ctx, now: t0).surfaces.contains(.banner))
    }

    /// A banner that came before the main chat was open leaves with it on screen (#28): nothing is read by that.
    @Test func openingTheMainChatTakesTheBannersOfTheChatsAway() {
        var e = NoticeEngine()
        let list = NoticeContext(appActive: true)
        #expect(e.submit(finished(), preferences: .default, context: list, now: t0).surfaces.contains(.banner))
        e.submit(NoticeDraft(key: "host", category: .hostHealth, title: "Mac", body: "Disk almost full"), preferences: .default, context: list, now: t0)
        let unread = e.unreadCount
        e.mainChatOpened()
        #expect(e.orderedBanners.map(\.record.key) == ["host"])
        #expect(e.unreadCount == unread)
    }

    /// The chat of a coordinator shows the question of its sub-agent with its answers (#12): no banner over it,
    /// and the inbox keeps it for the person who leaves without an answer.
    @Test func aSubAgentsQuestionShowsNoBannerOverItsOwnChat() throws {
        let asks = NoticeThreadState(id: "child", title: "Prepare the release", kind: "awaiting_input", runId: "r",
                                     pendingApprovals: 1, pendingRequestKind: "user_input", isChild: true, parentThreadId: "t1")
        let draft = try #require(NoticeThreadWatcher.draft(before: "running", after: asks))
        var e = NoticeEngine()
        let d = e.submit(draft, preferences: .default, context: NoticeContext(appActive: true, viewingThreadId: "t1"), now: t0)
        #expect(d.surfaces == [.history, .badge])
        #expect(e.orderedBanners.isEmpty)
        var other = NoticeEngine()
        let shown = other.submit(draft, preferences: .default, context: NoticeContext(appActive: true, viewingThreadId: "t2"), now: t0)
        #expect(shown.surfaces.contains(.banner))
    }

    @Test func viewingThreadInBackgroundStillNotifies() {
        var e = NoticeEngine()
        let ctx = NoticeContext(appActive: false, viewingThreadId: "t1")
        let v1 = e.submit(finished(), preferences: .default, context: ctx, now: t0)
        #expect(v1.surfaces.contains(.system))
    }

    @Test func peerActiveKeepsThisDeviceQuiet() {
        var e = NoticeEngine()
        let ctx = NoticeContext(appActive: false, peers: [NoticePeer(deviceId: "mac", platform: "macos", active: true)])
        let d = e.submit(finished(), preferences: .default, context: ctx, now: t0)
        #expect(d.reason == .peerActive)
        #expect(!d.surfaces.contains(.system) && !d.surfaces.contains(.sound))
        #expect(d.surfaces.contains(.history))
    }

    @Test func peerViewingThreadLeavesNoUnread() {
        var e = NoticeEngine()
        let ctx = NoticeContext(appActive: false, peers: [NoticePeer(deviceId: "mac", platform: "macos", active: true, viewingThreadId: "t1")])
        let d = e.submit(finished(), preferences: .default, context: ctx, now: t0)
        #expect(d.reason == .peerActive)
        #expect(e.unreadCount == 0)
    }

    @Test func inactivePeerDoesNotSilence() {
        var e = NoticeEngine()
        let ctx = NoticeContext(appActive: false, peers: [NoticePeer(deviceId: "mac", platform: "macos", active: false)])
        let v2 = e.submit(finished(), preferences: .default, context: ctx, now: t0)
        #expect(v2.surfaces.contains(.system))
    }

    @Test func disabledCategoryStaysInHistoryRead() {
        var e = NoticeEngine()
        let prefs = NoticePreferences(enabled: [.turnFinished: false])
        let d = e.submit(finished(), preferences: prefs, context: away, now: t0)
        #expect(d.reason == .disabled)
        #expect(d.surfaces == [.history])
        #expect(e.unreadCount == 0)
    }

    @Test func mutedThreadAndProject() {
        var e = NoticeEngine()
        var draft = finished()
        draft.projectId = "p1"
        let v3 = e.submit(draft, preferences: NoticePreferences(mutedThreads: ["t1"]), context: away, now: t0)
        #expect(v3.reason == .muted)
        var e2 = NoticeEngine()
        let v4 = e2.submit(draft, preferences: NoticePreferences(mutedProjects: ["p1"]), context: away, now: t0)
        #expect(v4.reason == .muted)
    }

    @Test func soundOffAndQuietHours() {
        var e = NoticeEngine()
        let d = e.submit(finished(), preferences: NoticePreferences(sound: false), context: away, now: t0)
        #expect(d.surfaces.contains(.system) && !d.surfaces.contains(.sound))
        var e2 = NoticeEngine()
        let quiet = NoticeContext(appActive: false, quiet: true)
        let q = e2.submit(finished(), preferences: .default, context: quiet, now: t0)
        #expect(q.surfaces.contains(.system) && !q.surfaces.contains(.sound))
    }

    @Test func soundOnlyMode() {
        var e = NoticeEngine()
        let d = e.submit(finished(), preferences: NoticePreferences(system: false, sound: true), context: away, now: t0)
        #expect(d.surfaces.contains(.sound) && !d.surfaces.contains(.system))
    }

    @Test func rateLimitPerCategory() {
        var e = NoticeEngine()
        var reasons: [NoticeReason] = []
        for i in 0..<5 {
            reasons.append(e.submit(finished("t\(i)"), preferences: .default, context: away,
                                    now: t0.addingTimeInterval(Double(i))).reason)
        }
        #expect(reasons == [.delivered, .delivered, .delivered, .rateLimited, .rateLimited])
        // The window passes: alerts resume.
        let v5 = e.submit(finished("t9"), preferences: .default, context: away, now: t0.addingTimeInterval(120))
        #expect(v5.reason == .delivered)
        #expect(e.unreadCount == 6)
    }

    @Test func persistentDismissalByKeyAndThread() {
        var e = NoticeEngine()
        _ = e.submit(failed(run: "r1"), preferences: .default, context: here, now: t0)
        e.dismissBanner(key: NoticeKeys.failed("t1"), dismissal: NoticeDismissal(scope: .thread, value: "t1", until: nil))
        let d = e.submit(finished(), preferences: .default, context: away, now: t0.addingTimeInterval(5))
        #expect(d.reason == .dismissed)
        e.removeDismissal(scope: .thread, value: "t1")
        let v6 = e.submit(finished(run: "r2"), preferences: .default, context: away, now: t0.addingTimeInterval(120))
        #expect(v6.reason == .delivered)

        var k = NoticeEngine()
        k.dismissBanner(key: "host:memory", dismissal: NoticeDismissal(scope: .key, value: "host:memory", until: t0.addingTimeInterval(3600)))
        let host = NoticeDraft(key: "host:memory", category: .hostHealth, title: "Low memory")
        let v7 = k.submit(host, preferences: .default, context: away, now: t0.addingTimeInterval(60))
        #expect(v7.reason == .dismissed)
        // The dismissal ends after an hour.
        var host2 = host
        host2.occurrence = "2"
        let v8 = k.submit(host2, preferences: .default, context: away, now: t0.addingTimeInterval(7200))
        #expect(v8.reason == .delivered)
    }

    @Test func bannersExpireByCategory() {
        var e = NoticeEngine()
        _ = e.submit(finished(), preferences: .default, context: here, now: t0)
        _ = e.submit(NoticeDraft(key: NoticeKeys.attention("t2"), category: .approval, title: "A", threadId: "t2"),
                     preferences: .default, context: here, now: t0)
        #expect(e.orderedBanners.count == 2)
        #expect(e.orderedBanners.first?.record.category == .approval)
        let gone = e.expire(now: t0.addingTimeInterval(9))
        #expect(gone == [NoticeKeys.finished("t1")])
        #expect(e.orderedBanners.count == 1)
        #expect(e.nextExpiry == nil)
    }

    @Test func readOnOtherDeviceClearsOnlyOlderNotices() {
        var e = NoticeEngine()
        _ = e.submit(finished(), preferences: .default, context: here, now: t0)
        // A read made before the notice leaves it.
        let early = e.markThreadRead("t1", at: t0.addingTimeInterval(-10))
        #expect(early.isEmpty)
        #expect(e.unreadCount == 1)
        let keys = e.markThreadRead("t1", at: t0.addingTimeInterval(10))
        #expect(keys == [NoticeKeys.finished("t1")])
        #expect(e.unreadCount == 0)
        #expect(e.orderedBanners.isEmpty)
    }

    @Test func historyIsBounded() {
        var policy = NoticePolicy()
        policy.historyLimit = 3
        var e = NoticeEngine(policy: policy)
        for i in 0..<5 {
            _ = e.submit(finished("t\(i)"), preferences: .default, context: here, now: t0.addingTimeInterval(Double(i)))
        }
        #expect(e.history.map(\.threadId) == ["t4", "t3", "t2"])
    }
}

@Suite("Notice sources")
struct NoticeSourceTests {
    func st(_ id: String, _ kind: String, run: String = "r1", approvals: UInt32 = 0, req: String? = nil,
            child: Bool = false) -> NoticeThreadState {
        NoticeThreadState(id: id, projectId: "p", title: "Thread \(id)", kind: kind, runId: run,
                          pendingApprovals: approvals, pendingRequestKind: req, durationMs: 65_000, isChild: child)
    }

    @Test func aRequestNobodyAnsweredIsNotCalledFinished() {
        var after = st("a", "completed")
        #expect(NoticeThreadWatcher.draft(before: "awaiting_input", after: after)?.category == .turnFinished)
        after.requestExpired = true
        let draft = NoticeThreadWatcher.draft(before: "awaiting_input", after: after)
        #expect(draft?.category == .expired)
        #expect(draft?.body == "Request expired")
    }

    @Test func firstListIsBaseline() {
        var w = NoticeThreadWatcher()
        let v9 = w.update([st("a", "failed")])
        #expect(v9.drafts.isEmpty)
    }

    @Test func runToIdleIsFinished() {
        var w = NoticeThreadWatcher()
        _ = w.update([st("a", "running")])
        let c = w.update([st("a", "idle")])
        #expect(c.drafts.count == 1)
        #expect(c.drafts[0].category == .turnFinished)
        #expect(c.drafts[0].body == "Finished in 1m 5s")
    }

    @Test func approvalThenAnswerResolves() {
        var w = NoticeThreadWatcher()
        _ = w.update([st("a", "running")])
        let ask = w.update([st("a", "awaiting_input", approvals: 1, req: "approval")])
        #expect(ask.drafts.first?.category == .approval)
        let back = w.update([st("a", "running")])
        #expect(back.resolved.contains(NoticeKeys.attention("a")))
        #expect(back.drafts.isEmpty)
    }

    @Test func threadLeavingTheListWhileWaitingResolves() {
        var w = NoticeThreadWatcher()
        _ = w.update([st("a", "running"), st("b", "running")])
        _ = w.update([st("a", "awaiting_input", approvals: 1, req: "approval"), st("b", "idle")])
        // "a" is archived with its approval open (a deleted bot's home thread): it leaves the list.
        let gone = w.update([st("b", "idle")])
        #expect(gone.resolved == [NoticeKeys.attention("a")])
        // A thread that left idle clears nothing.
        #expect(w.update([]).resolved.isEmpty)
    }

    @Test func waitingThreadGoneSinceLastLaunchResolves() {
        // Kinds kept from the previous run: the thread waited then; it is gone now.
        var w = NoticeThreadWatcher(last: ["a": "awaiting_input", "b": "idle"])
        let c = w.update([st("b", "idle")])
        #expect(c.resolved == [NoticeKeys.attention("a")])
    }

    @Test func questionAndFailureAndLimit() {
        var w = NoticeThreadWatcher()
        _ = w.update([st("a", "running"), st("b", "running"), st("c", "running")])
        let c = w.update([st("a", "awaiting_input", req: "user_input"), st("b", "failed"), st("c", "paused_usage_limit")])
        #expect(c.drafts.map(\.category) == [.question, .failed, .limit])
        #expect(c.drafts.last?.body == "Usage limit reached")
    }

    @Test func childOnlyWhenWaiting() {
        var w = NoticeThreadWatcher()
        _ = w.update([st("a", "running", child: true), st("b", "running", child: true)])
        let c = w.update([st("a", "idle", child: true), st("b", "awaiting_input", approvals: 1, child: true)])
        #expect(c.drafts.map(\.threadId) == ["b"])
    }

    @Test func newThreadAlreadyWaitingNotifies() {
        var w = NoticeThreadWatcher()
        _ = w.update([st("a", "idle")])
        let c = w.update([st("a", "idle"), st("b", "awaiting_input", approvals: 1, req: "approval"), st("c", "failed")])
        #expect(c.drafts.map(\.threadId) == ["b"])
        #expect(c.drafts.first?.category == .approval)
    }

    @Test func restartedRunResolvesFailure() {
        var w = NoticeThreadWatcher()
        _ = w.update([st("a", "failed")])
        let v10 = w.update([st("a", "running", run: "r2")])
        #expect(v10.resolved.contains(NoticeKeys.failed("a")))
    }

    @Test func pullRequestChanges() {
        func pr(_ checks: String?, _ review: String? = nil, requested: Bool = false, mine: Bool = true) -> NoticePullRequestState {
            NoticePullRequestState(repository: "o/r", number: 7, title: "Fix", state: "open", checksState: checks,
                                   reviewDecision: review, mine: mine, reviewRequested: requested)
        }
        var w = NoticePullRequestWatcher()
        let v11 = w.update([pr("pending")])
        #expect(v11.isEmpty)
        let v12 = w.update([pr("failing")])
        #expect(v12.map(\.body) == ["Checks failed"])
        let v13 = w.update([pr("pending")])
        #expect(v13.isEmpty)
        let v14 = w.update([pr("passing")])
        #expect(v14.map(\.body) == ["Checks passed"])
        let v15 = w.update([pr("passing", "approved")])
        #expect(v15.map(\.body) == ["Approved"])
        // Someone else's pull request: only a review request speaks.
        var o = NoticePullRequestWatcher()
        _ = o.update([pr("pending", mine: false)])
        let v16 = o.update([pr("failing", mine: false)])
        #expect(v16.isEmpty)
        let v17 = o.update([pr("failing", requested: true, mine: false)])
        #expect(v17.map(\.body) == ["Your review is requested"])
    }
}

@Suite("Notice center", .serialized)
@MainActor
struct NoticeCenterTests {
    final class Recorder: NoticeDeliverer {
        var system: [String] = []
        var withdrawn: [String] = []
        var badge = -1
        func deliverSystem(_ record: NoticeRecord, sound: Bool) { system.append(record.key) }
        func playSound(_ record: NoticeRecord) {}
        func haptic(_ record: NoticeRecord) {}
        func withdraw(keys: [String]) { withdrawn += keys }
        func setBadge(_ count: Int) { badge = count }
    }

    /// Throwaway defaults suite, removed at the end of each test.
    static let suite = "fondation.notices.tests"

    func makeCenter() -> (NoticeCenter, Recorder, UserDefaults) {
        let d = UserDefaults(suiteName: Self.suite)!
        d.removePersistentDomain(forName: Self.suite)
        let c = NoticeCenter(defaults: d, storageKey: "n")
        let r = Recorder()
        c.deliverer = r
        c.appActive = { false }
        return (c, r, d)
    }

    @Test func deliversWithdrawsAndPersists() {
        let (c, r, d) = makeCenter()
        defer { d.removePersistentDomain(forName: Self.suite) }
        c.submit(NoticeDraft(key: "finished:t1", occurrence: "1", category: .turnFinished, title: "T", threadId: "t1"))
        #expect(r.system == ["finished:t1"])
        #expect(r.badge == 1)
        var reads: [String] = []
        c.onLocalRead = { reads.append($0) }
        c.markThreadReadLocally("t1")
        c.markThreadReadLocally("t1")
        #expect(r.withdrawn == ["finished:t1"])
        // Told once, not on every call.
        #expect(reads == ["t1"])
        #expect(r.badge == 0)
        // A new center on the same storage sees the history.
        let again = NoticeCenter(defaults: d, storageKey: "n")
        #expect(again.history.map(\.key) == ["finished:t1"])
    }

    /// A chat that ends behind Settings or another page is told, and read once it is on screen (#28).
    @Test func aChatBehindAPageIsNotOnScreen() {
        let (c, r, d) = makeCenter()
        defer { d.removePersistentDomain(forName: Self.suite) }
        c.appActive = { true }
        c.viewingThreadId = { "t1" }
        #expect(c.context().viewingThreadId == "t1")
        c.coverChat(true)
        #expect(c.threadOnScreen == nil)
        #expect(c.context().viewingThreadId == nil)
        c.submit(NoticeDraft(key: "finished:t1", occurrence: "1", category: .turnFinished, title: "T", threadId: "t1"))
        #expect(c.unreadCount == 1)
        c.coverChat(false)
        #expect(c.threadOnScreen == "t1")
        #expect(c.unreadCount == 0)
        #expect(r.withdrawn == ["finished:t1"])
    }

    /// The Dock badge counted every request answered elsewhere, for good: "answered" left them unread.
    @Test func anAnsweredRequestLeavesTheBadge() {
        let (c, r, d) = makeCenter()
        defer { d.removePersistentDomain(forName: Self.suite) }
        c.submit(NoticeDraft(key: "attention:t1", category: .question, title: "T", threadId: "t1"))
        #expect(r.badge == 1)
        c.resolve(key: "attention:t1")
        #expect(r.badge == 0)
        #expect(c.history.first?.read == true)
        // The same thread asks again: it counts again.
        c.submit(NoticeDraft(key: "attention:t1", occurrence: "2", category: .question, title: "T", threadId: "t1"))
        #expect(r.badge == 1)
    }

    @Test func requestsAnsweredBeforeThisVersionLoadAsRead() throws {
        let (_, _, d) = makeCenter()
        defer { d.removePersistentDomain(forName: Self.suite) }
        let at = Date(timeIntervalSince1970: 1_000_000)
        let saved = [
            NoticeRecord(key: "attention:t1", occurrence: nil, category: .approval, priority: .high, title: "T", body: "",
                         threadId: "t1", projectId: nil, firstAt: at, lastAt: at, resolved: true),
            NoticeRecord(key: "attention:t2", occurrence: nil, category: .approval, priority: .high, title: "T", body: "",
                         threadId: "t2", projectId: nil, firstAt: at, lastAt: at),
        ]
        d.set(try JSONEncoder().encode(saved), forKey: "n.history")
        #expect(NoticeCenter(defaults: d, storageKey: "n").unreadCount == 1)
    }

    /// An archived chat has no row to open: its "Turn finished" stayed on the badge for good.
    @Test func archivedThreadsLeaveTheBadge() {
        let (c, r, d) = makeCenter()
        defer { d.removePersistentDomain(forName: Self.suite) }
        for t in ["t1", "t2", "t3"] {
            c.submit(NoticeDraft(key: "finished:\(t)", category: .turnFinished, title: t, threadId: t))
        }
        // t3 is archived in a list read before it came back: it is live, so its notice stays.
        c.reconcile([NoticeThreadState(id: "t2", title: "b", kind: "idle"), NoticeThreadState(id: "t3", title: "c", kind: "idle")],
                    archived: ["t1", "t3"])
        #expect(c.history.filter { !$0.read }.map(\.key) == ["finished:t3", "finished:t2"])
        #expect(r.badge == 2)
        #expect(r.withdrawn == ["finished:t1"])
    }

    /// A list that lacks a thread proves nothing (another computer, a list cut short): it stays.
    @Test func aThreadMissingFromTheListKeepsItsNotice() {
        let (c, r, d) = makeCenter()
        defer { d.removePersistentDomain(forName: Self.suite) }
        c.submit(NoticeDraft(key: "finished:t1", category: .turnFinished, title: "T", threadId: "t1"))
        c.reconcile([], archived: [])
        #expect(r.badge == 1)
    }

    /// "Checks passed" on a merged pull request counted until it was opened.
    @Test func closedPullRequestsLeaveTheBadge() async {
        let (c, r, d) = makeCenter()
        defer { d.removePersistentDomain(forName: Self.suite) }
        for n in 1...6 {
            c.submit(NoticeDraft(key: NoticeKeys.pullRequest("o/r", UInt64(n)), category: .pullRequest, title: "#\(n)", projectId: "p"))
        }
        c.submit(NoticeDraft(key: NoticeKeys.pullRequest("o/r", 7), category: .pullRequest, title: "#7"))
        c.submit(NoticeDraft(key: "finished:t1", category: .turnFinished, title: "T", threadId: "t1", projectId: "p"))
        c.setRead(NoticeKeys.pullRequest("o/r", 6), true)
        #expect(r.badge == 7)
        let open = [NoticePullRequestState(repository: "o/r", number: 1, title: "", state: "open", checksState: nil,
                                           reviewDecision: nil, mine: true, reviewRequested: false)]
        var asked: [UInt64] = []
        await c.clearClosedPullRequests(open: open) { project, number in
            #expect(project == "p")
            asked.append(number)
            // 4 is open but past the end of the list; 5 could not be read.
            return [2: "MERGED", 3: "closed", 4: "OPEN"][number]
        }
        // Listed (1), read (6) and without a project (7): nothing to ask.
        #expect(asked.sorted() == [2, 3, 4, 5])
        #expect(Set(c.history.filter { !$0.read }.map(\.key)) == ["pr:o/r#1", "pr:o/r#4", "pr:o/r#5", "pr:o/r#7", "finished:t1"])
        #expect(r.badge == 5)
        #expect(Set(r.withdrawn) == ["pr:o/r#6", "pr:o/r#2", "pr:o/r#3"])
    }

    @Test func aDeletedThreadLeavesTheBadge() async {
        let c = NoticeCenter.shared
        let id = "thr_deleted_\(UUID().uuidString)"
        let key = NoticeKeys.finished(id)
        defer { c.remove(key) }
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:7483")!)
        c.submit(NoticeDraft(key: key, category: .turnFinished, title: "T", threadId: id), banner: false)
        #expect(c.history.first { $0.key == key }?.read == false)
        await store.noteArchiveEvent("thread_deleted", ["type": "thread_deleted", "thread_id": id])
        #expect(c.history.first { $0.key == key }?.read == true)
    }

    @Test func remoteReadWithdraws() {
        let (c, r, d) = makeCenter()
        defer { d.removePersistentDomain(forName: Self.suite) }
        c.submit(NoticeDraft(key: "attention:t2", category: .approval, title: "T", threadId: "t2"))
        c.applyRemoteRead("t2", at: Date().addingTimeInterval(5))
        #expect(r.withdrawn == ["attention:t2"])
        #expect(c.unreadCount == 0)
    }

    @Test func peerPresenceDecodes() throws {
        let json = """
        {"now_ms": 1000, "stale_ms": 75000,
         "devices": [{"device_id": "me", "platform": "ios", "active": false, "viewing_thread_id": null, "at_ms": 900},
                     {"device_id": "mac", "platform": "macos", "active": true, "viewing_thread_id": "t1", "at_ms": 990}],
         "reads": {"t1": {"at_ms": 950, "device_id": "mac"}, "t2": {"at_ms": 960, "device_id": "me"}}}
        """
        let s = try JSONDecoder().decode(NoticePresenceSnapshot.self, from: Data(json.utf8))
        #expect(s.peers(excluding: "me") == [NoticePeer(deviceId: "mac", platform: "macos", active: true, viewingThreadId: "t1")])
        let reads = s.remoteReads(excluding: "me", since: [:])
        #expect(reads.map(\.thread) == ["t1"])
        #expect(s.remoteReads(excluding: "me", since: ["t1": 950]).isEmpty)
    }
}

@Suite("Stale request notices")
struct NoticeStaleAttentionTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func approval(_ thread: String) -> NoticeDraft {
        NoticeDraft(key: NoticeKeys.attention(thread), occurrence: "awaiting_approval:r1:1", category: .approval,
                    title: "Fix login", body: "Needs your approval", threadId: thread)
    }

    @Test func answeredElsewhereClearsAndWaitingStays() {
        var e = NoticeEngine()
        _ = e.submit(approval("t1"), preferences: .default, context: NoticeContext(appActive: false), now: t0)
        _ = e.submit(approval("t2"), preferences: .default, context: NoticeContext(appActive: false), now: t0)
        let threads = [
            NoticeThreadState(id: "t1", title: "a", kind: "running"),
            NoticeThreadState(id: "t2", title: "b", kind: "awaiting_approval", pendingApprovals: 1),
        ]
        #expect(NoticeThreadWatcher.staleAttention(open: e.history, threads: threads) == [NoticeKeys.attention("t1")])
    }

    @Test func aThreadGoneFromTheListClears() {
        var e = NoticeEngine()
        _ = e.submit(approval("t9"), preferences: .default, context: NoticeContext(appActive: false), now: t0)
        #expect(NoticeThreadWatcher.staleAttention(open: e.history, threads: []) == [NoticeKeys.attention("t9")])
    }

    @Test func resolvedRecordsAreLeftAlone() {
        var e = NoticeEngine()
        _ = e.submit(approval("t1"), preferences: .default, context: NoticeContext(appActive: false), now: t0)
        _ = e.resolve(key: NoticeKeys.attention("t1"))
        #expect(NoticeThreadWatcher.staleAttention(open: e.history, threads: []).isEmpty)
    }
}
