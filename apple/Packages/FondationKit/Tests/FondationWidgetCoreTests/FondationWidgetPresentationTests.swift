import Foundation
import Testing
@testable import FondationWidgetCore

@Suite struct FondationWidgetPresentationTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func usage(resetIn: TimeInterval? = 3600, accounts: Int = 1) -> FondationWidgetSnapshot.Usage {
        let w = FondationWidgetSnapshot.Window(id: "five_hour", label: "5h", remaining: 40, resetsAt: resetIn.map { t0.addingTimeInterval($0) },
                                               accounts: [.init(name: "QC", remaining: 40)])
        let wk = FondationWidgetSnapshot.Window(id: "weekly", label: "Weekly", remaining: 80, resetsAt: nil, accounts: [])
        return .init(checkedAt: t0, providers: [
            .init(name: "Claude", driver: "claudeAgent", accountCount: accounts, windows: [wk, w]),
            .init(name: "Codex", driver: "codex", accountCount: 1, windows: []),
        ])
    }

    @Test func freshSnapshotShowsWindowsLowestFirst() {
        let v = usage().present(at: t0.addingTimeInterval(60), maxWindows: 4)
        #expect(v[0].detail == "Subscription remaining")
        #expect(v[0].windows.map(\.label) == ["5h", "Weekly"])
        #expect(v[1].detail == "No limits available")
        #expect(!v[1].hasLimits)
        #expect(FondationWidgetText.windowPercentLeft("5h", 40) == "5h · 40% left")
    }

    @Test func snapshotExpiresAfterFifteenMinutesOrAtReset() {
        #expect(usage(resetIn: 3600).expiresAt == t0.addingTimeInterval(15 * 60))
        #expect(usage(resetIn: 120).expiresAt == t0.addingTimeInterval(120))
        let stale = usage().present(at: t0.addingTimeInterval(16 * 60), maxWindows: 4)
        #expect(stale[0].detail == "Open Fondation to refresh")
        #expect(stale[0].windows.isEmpty)
    }

    @Test func pooledAccountsAndHiddenWindows() {
        let v = usage(accounts: 2).present(at: t0, maxWindows: 1)
        #expect(v[0].detail == "2 accounts · pooled")
        #expect(usage().hiddenCount(at: t0, maxWindows: 1) == 1)
        #expect(FondationWidgetText.moreInApp(1) == "1 more in Fondation")
    }

    @Test func resetLabelsTellUpcomingFromPast() {
        let w = usage().providers[0].windows[1]
        let fmt: (Date) -> String = { _ in "3:00 PM" }
        #expect(FondationWidgetProviderView.resetLabel(w, checkedAt: t0, format: fmt) == "Next reset 3:00 PM")
        #expect(FondationWidgetProviderView.resetLabel(w, checkedAt: t0.addingTimeInterval(7200), format: fmt) == "Reset 3:00 PM")
        #expect(FondationWidgetProviderView.resetLabel(usage().providers[0].windows[0], checkedAt: t0, format: fmt) == "Reset time unavailable")
    }

    @Test func accountNamesNeverCarryEmails() {
        #expect(fondationWidgetAccountName(label: "Work", email: "a@b.com") == "Work")
        #expect(fondationWidgetAccountName(label: "quentin@example.com", email: nil) == "QE")
        #expect(fondationWidgetAccountName(label: nil, email: nil) == "Account")
    }

    @Test func agentRowsGoStaleAndSummarize() {
        let a = FondationWidgetSnapshot.Agents(state: "snapshot", environment: "Mac", updatedAt: t0, rows: [
            .init(threadId: "1", title: "Build", phase: "running"),
            .init(threadId: "2", title: "Deploy", phase: "waiting_for_approval"),
            .init(threadId: "3", title: "Lint", phase: "completed"),
        ])
        #expect(a.rows(at: t0).first?.title == "Deploy")
        #expect(a.summary(at: t0, small: false) == "1 needs you")
        #expect(a.summary(at: t0, small: true) == "1 needs you")
        let later = a.rows(at: t0.addingTimeInterval(11 * 60))
        #expect(later.first { $0.threadId == "1" }?.phase == "stale")
        #expect(later.first { $0.threadId == "3" }?.phase == "completed")
        #expect(FondationWidgetSnapshot.Agents.status("waiting_for_input") == "Needs you")
        #expect(FondationWidgetSnapshot.Agents.status("waiting_for_approval") == "Needs you")
        #expect(FondationWidgetSnapshot.Agents.status("stale") == "Out of date")
        #expect(FondationWidgetSnapshot.Agents.status("running") == "Working")
        let out = FondationWidgetSnapshot.Agents(state: "signedOut", environment: "", updatedAt: t0, rows: [])
        #expect(out.emptyMessage == "Sign in to Fondation to see agents")
    }

    @Test func snapshotRoundTripsWithoutAppGroup() {
        // Hors app signée, pas de groupe d'apps : écrire échoue proprement, lire rend nil.
        if !FondationWidgetStore.isAvailable {
            #expect(FondationWidgetStore.write(.init()) == false)
            #expect(FondationWidgetStore.read() == nil)
        }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .millisecondsSince1970
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .millisecondsSince1970
        let s = FondationWidgetSnapshot(usage: usage(), agents: nil)
        let back = try? dec.decode(FondationWidgetSnapshot.self, from: enc.encode(s))
        #expect(back == s)
    }
}
