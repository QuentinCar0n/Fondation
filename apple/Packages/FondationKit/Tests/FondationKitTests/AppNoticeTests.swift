import Foundation
import Testing
@testable import FondationKit

@Suite struct AppNoticeBookTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func notice(_ id: String, kind: AppNoticeKind = .deviceApproval, expires: Date? = nil, alert: Bool = true) -> AppNotice {
        AppNotice(id: id, kind: kind, title: "T \(id)", createdAt: t0, expiresAt: expires, alert: alert)
    }

    @Test func newPendingNoticeShowsBanner() {
        var b = AppNoticeBook()
        let first = b.post(notice("a"))
        #expect(first == .new)
        #expect(b.banners.map(\.id) == ["a"])
        #expect(b.needsAnswerCount == 1)
        let again = b.post(notice("a"))
        #expect(again == .ignored)
    }

    @Test func inboxOnlyNoticeHasNoBanner() {
        var b = AppNoticeBook()
        b.post(notice("c", kind: .connection, alert: false))
        #expect(b.banners.isEmpty)
        #expect(b.pending.count == 1)
    }

    @Test func resolveMovesToRecentAndCannotComeBack() {
        var b = AppNoticeBook()
        b.post(notice("a"))
        let resolved = b.resolve("a", outcome: AppNoticeAction.approve.id, at: t0)
        #expect(resolved)
        #expect(b.pending.isEmpty)
        #expect(b.recent.first?.outcomeLabel == "Approved")
        #expect(b.banners.isEmpty)
        // A late read of the source does not bring it back.
        let late = b.post(notice("a"))
        #expect(late == .ignored)
        let twice = b.resolve("a", at: t0)
        #expect(!twice)
    }

    @Test func updateKeepsCreationDateAndBanner() {
        var b = AppNoticeBook()
        b.post(notice("a"))
        var n = notice("a")
        n.title = "New title"
        n.createdAt = t0.addingTimeInterval(50)
        let updated = b.post(n)
        #expect(updated == .updated)
        #expect(b.notice("a")?.createdAt == t0)
        #expect(b.notice("a")?.title == "New title")
        #expect(b.banners.count == 1)
    }

    @Test func expiry() {
        var b = AppNoticeBook()
        b.post(notice("a", expires: t0.addingTimeInterval(10)))
        b.post(notice("b"))
        #expect(b.nextExpiry == t0.addingTimeInterval(10))
        let early = b.expire(now: t0.addingTimeInterval(5))
        #expect(early.isEmpty)
        let gone = b.expire(now: t0.addingTimeInterval(11))
        #expect(gone == ["a"])
        #expect(b.notice("a")?.state == .expired)
        #expect(b.notice("a")?.outcomeLabel == "Expired")
        #expect(b.banners.map(\.id) == ["b"])
    }

    @Test func hideBannerKeepsPending() {
        var b = AppNoticeBook()
        b.post(notice("a"))
        b.hideBanner("a")
        #expect(b.banners.isEmpty)
        #expect(b.needsAnswerCount == 1)
    }

    @Test func recentIsPruned() {
        var b = AppNoticeBook()
        b.recentLimit = 3
        for i in 0..<6 {
            b.post(notice("\(i)"))
            b.resolve("\(i)", at: t0.addingTimeInterval(Double(i)))
        }
        #expect(b.recent.map(\.id) == ["5", "4", "3"])
    }

    @Test func remoteDesktopActions() {
        let n = AppNotice(id: AppNoticeID.remoteDesktop("r1"), kind: .remoteDesktopConsent, title: "iPhone wants to control this Mac")
        #expect(n.actions.map(\.id) == ["allowOnce", "alwaysAllow", "deny"])
        #expect(AppNoticeAction.displayOrder(n.actions).map(\.id) == ["deny", "alwaysAllow", "allowOnce"])
    }
}

@MainActor
@Suite(.serialized) struct AppNoticeCenterTests {
    final class Recorder: AppNoticeDelivery {
        var delivered: [String] = []
        var withdrawn: [String] = []
        func deliver(_ notice: AppNotice) { delivered.append(notice.id) }
        func withdraw(ids: [String]) { withdrawn += ids }
    }

    func makeCenter() -> (NoticeCenter, Recorder) {
        let d = UserDefaults(suiteName: "AppNoticeCenterTests.\(UUID().uuidString)")!
        let c = NoticeCenter(defaults: d)
        let r = Recorder()
        c.appDelivery = r
        return (c, r)
    }

    @Test func answerResolvesEverywhereOnce() async {
        let (c, r) = makeCenter()
        var calls: [String] = []
        c.post(AppNotice(id: "device:1", kind: .deviceApproval, title: "iPad wants to join")) { action in
            calls.append(action)
            return true
        }
        #expect(r.delivered == ["device:1"])
        #expect(c.needsYouCount == 1)
        await c.perform("approve", on: "device:1")
        await c.perform("deny", on: "device:1")
        #expect(calls == ["approve"])
        #expect(r.withdrawn == ["device:1"])
        #expect(c.needsYouCount == 0)
        #expect(c.recentNotices.first?.outcome == "approve")
    }

    @Test func failedAnswerStaysPendingWithError() async {
        let (c, _) = makeCenter()
        c.post(AppNotice(id: "pair:1", kind: .pairingRequest, title: "x")) { _ in false }
        await c.perform("approve", on: "pair:1")
        #expect(c.pendingNotices.count == 1)
        #expect(c.answerErrors["pair:1"] != nil)
    }

    @Test func systemResponseBeforePostRunsOnPost() async {
        let (c, _) = makeCenter()
        let handled = await c.handleSystemResponse(actionIdentifier: NoticeCenter.systemActionIdentifier("deny"),
                                                   noticeId: NoticeCenter.noticeId([NoticeCenter.appNoticeKey: "device:9"]))
        #expect(handled)
        var got: String?
        c.post(AppNotice(id: "device:9", kind: .deviceApproval, title: "x")) { a in got = a; return true }
        for _ in 0..<20 where got == nil { await Task.yield() }
        #expect(got == "deny")
    }

    @Test func plainTapOpensInbox() async {
        let (c, _) = makeCenter()
        c.post(AppNotice(id: "desktop:1", kind: .remoteDesktopConsent, title: "x"))
        let handled = await c.handleSystemResponse(actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier",
                                                   noticeId: "desktop:1")
        #expect(handled)
        #expect(c.inboxPresented)
        #expect(await !c.handleSystemResponse(actionIdentifier: "x", noticeId: NoticeCenter.noticeId(["noticeKey": "k"])))
    }

    @Test func withdrawByTheSource() {
        let (c, r) = makeCenter()
        c.post(AppNotice(id: "pair:2", kind: .pairingRequest, title: "x")) { _ in true }
        c.withdraw(notice: "pair:2")
        #expect(c.pendingNotices.isEmpty)
        #expect(r.withdrawn == ["pair:2"])
        #expect(c.recentNotices.first?.outcomeLabel == "Answered elsewhere")
    }

    @Test func settingsAnswerGoesThroughTheNotice() async {
        let (c, _) = makeCenter()
        var fell = false
        c.post(AppNotice(id: "device:3", kind: .deviceApproval, title: "x")) { _ in true }
        await c.answer("device:3", action: "approve") { fell = true }
        #expect(!fell)
        #expect(c.pendingNotices.isEmpty)
        await c.answer("device:4", action: "approve") { fell = true }
        #expect(fell)
    }
}

@Suite struct UIModeTests {
    @Test func defaultsToSimple() {
        let key = UIMode.defaultsKey
        let saved = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        #expect(UIMode.current == .simple)
        #expect(!UIMode.isAdvanced)
        UIMode.current = .advanced
        #expect(UIMode.isAdvanced)
        #expect(UserDefaults.standard.string(forKey: key) == "advanced")
    }
}

@Suite struct AppNoticeBookRemoveRecentTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func removesOneRecentNoticeAndKeepsPending() {
        var b = AppNoticeBook()
        b.post(AppNotice(id: "a", kind: .deviceApproval, title: "A", createdAt: t0))
        b.post(AppNotice(id: "b", kind: .deviceApproval, title: "B", createdAt: t0))
        b.post(AppNotice(id: "c", kind: .deviceApproval, title: "C", createdAt: t0))
        b.resolve("a", at: t0)
        b.resolve("b", at: t0)
        b.removeRecent("a")
        #expect(b.recent.map(\.id) == ["b"])
        // A request that still waits is not removed by a swipe on the recent list.
        b.removeRecent("c")
        #expect(b.pending.map(\.id) == ["c"])
    }
}
