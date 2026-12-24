import Foundation
import Testing
@testable import FondationKit

/// Decoding of the daemon's `/api/automations` answers (JSON taken from the Rust API test of
/// `crates/fondation-automations`) and the small formatting rules of the screens.
struct AutomationsTests {
    static let detailJSON = #"""
    {"automation":{"active_run_id":null,"created_at":1797469200000,"enabled":true,"glyph":"🌙","id":"aut_01","last_run":{"automation_id":"aut_01","digest_seen":false,"ended_at":1797469260000,"id":"arun_01","manual":true,"spent_usd":0.3,"started_at":1797469200000,"status":"done","stop_reason":"queue_empty"},"name":"Nightly issue fixer","needs_review":1,"next_run_at":1797472800000,"queued":1,"running":false,"scope":{"kind":"projects","project_ids":["beta"]},"settings":{"budget_usd":4.0,"draft_pr":true,"issue_timeout_minutes":90,"label":"fondation:auto","max_tries":2,"model":null,"provider":null},"template":"nightly_issue_fixer","tint":["#1e3a8a","#7c3aed"],"trigger":{"endTime":"06:00","timeOfDay":"02:00","weekdays":[0,1,2,3,4,5,6]},"unseen_digest":{"automation_id":"aut_01","automation_name":"Nightly issue fixer","blocked":0,"failed":0,"fixed":1,"run_id":"arun_01","skipped":0,"spent_usd":0.3,"stop_reason":"queue_empty"},"updated_at":1797469200000,"window_open":false},
     "last_run":null,"last_run_items":[],
     "projects":[{"id":"alpha","name":"alpha","repo":"owner/alpha"},{"id":"beta","name":"beta","repo":null}],
     "queue":[{"added_at":1797469200000,"attempts":0,"automation_id":"aut_01","number":4,"position":1,"project_id":"beta","project_name":"beta","state":"queued","title":"Issue 4 in beta","url":"https://github.com/owner/beta/issues/4"}],
     "review":[{"id":"aitem_1","run_id":"arun_01","automation_id":"aut_01","project_id":"beta","project_name":"beta","number":212,"title":"Usage ring shows 0%","url":"u","status":"fixed","tries":1,"started_at":1,"ended_at":2,"duration_ms":1080000,"cost_usd":1.25,"cost_source":"provider","branch":"auto/212-usage-ring","pr_url":"https://github.com/owner/beta/pull/231","report_path":"/x/beta-212.pdf","thread_id":"thr_1","summary":{"status":"fixed","cause":"c","changes":[],"tests":{"command":"swift test","passed":312,"failed":0,"total":312,"notes":""},"risk":"low","risk_notes":"","flow":[],"blocked_reason":"","preview_url":"","pr_title":"t","extra_field":1},"log":"Try 1 of 2.\n","reviewed":false}],
     "stats":{"avg_minutes":18.0,"cost_last_night":0.3,"fixed_this_week":1,"success_rate":0.75},
     "stopped":false}
    """#

    @Test func decodesTheDaemonDetail() throws {
        let d = try #require(AutomationsStore.decodeDetail(Data(Self.detailJSON.utf8)))
        #expect(d.automation.name == "Nightly issue fixer")
        #expect(d.automation.scope == .projects(["beta"]))
        #expect(d.automation.trigger.timeOfDay == "02:00")
        #expect(d.automation.settings.budgetUsd == 4)
        #expect(d.automation.settings.label == "fondation:auto")
        #expect(d.automation.unseenDigest?.fixed == 1)
        #expect(d.automation.lastRun?.stopReasonLabel == "Queue empty")
        #expect(d.queue.first?.key == "beta:4")
        let item = try #require(d.review.first)
        #expect(item.itemStatus == .fixed)
        #expect(item.hasPDF)
        #expect(item.reviewLine == "Fixed · tests 312/312 · 1 try · $1.25")
        #expect(d.stats.successRate == 0.75)
        #expect(d.projects.count == 2)
    }

    @Test func listToleratesAMissingStopFlag() throws {
        let json = #"{"automations":[]}"#
        let list = try #require(AutomationsStore.decodeList(Data(json.utf8)))
        #expect(list.automations.isEmpty)
        #expect(list.stopped == false)
    }

    @Test func scopeEncodesTagged() throws {
        let data = try JSONEncoder().encode(AutomationScope.projects(["p1"]))
        let obj = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(obj["kind"] as? String == "projects")
        #expect(obj["project_ids"] as? [String] == ["p1"])
        let all = try JSONDecoder().decode(AutomationScope.self, from: Data(#"{"kind":"all"}"#.utf8))
        #expect(all == .all)
    }

    @Test func nightPillReadsLikeTheMockup() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Paris")!
        // 16 Dec 2026 15:00 Paris; next window 17 Dec 01:00 Paris.
        let now = Date(timeIntervalSince1970: 1_797_429_600)
        let next = Int64(1_797_465_600) * 1000
        let a = AutomationSummary(id: "a", name: "N", queued: 3, nextRunAt: next)
        #expect(a.nightPill(now: now, calendar: cal) == "Tonight 01:00 · 3 queued")
        let running = AutomationSummary(id: "a", name: "N", queued: 2, running: true)
        #expect(running.nightPill(now: now, calendar: cal) == "Running now · 2 queued")
        let off = AutomationSummary(id: "a", name: "N", enabled: false, queued: 1)
        #expect(off.nightPill(now: now, calendar: cal) == "Off · 1 queued")
    }

    @Test func movingQueueRowsFollowsOnMove() {
        let keys = ["a", "b", "c", "d"]
        #expect(AutomationFormat.moved(keys, from: [3], to: 0) == ["d", "a", "b", "c"])
        #expect(AutomationFormat.moved(keys, from: [0], to: 4) == ["b", "c", "d", "a"])
        #expect(AutomationFormat.moved(keys, from: [0, 1], to: 3) == ["c", "a", "b", "d"])
    }

    @Test func anItemThatWaitsForTheUserSaysSo() {
        let item = AutomationRunItem(id: "i", runId: "r", automationId: "a", projectId: "p", projectName: "p", number: 1,
                                     title: "t", url: "", status: "waiting", threadId: "thr_1")
        #expect(AutomationColors.status(item.itemStatus).label == "Needs you")
    }

    @Test func formats() {
        #expect(AutomationFormat.cost(3.4) == "$3.40")
        #expect(AutomationFormat.percent(0.754) == "75%")
        #expect(AutomationFormat.minutes(22.4) == "22 min")
        #expect(AutomationFormat.minutes(125) == "2 h 05")
        #expect(AutomationFormat.minutes(nil) == "—")
    }

    @Test func errorsCarryTheDaemonMessage() {
        let e = AutomationsStore.error(409, Data("A night is already running for this automation.".utf8))
        #expect(e.status == 409)
        #expect(e.message == "A night is already running for this automation.")
        #expect(AutomationsStore.error(0, Data()).message == "The daemon is not reachable.")
    }

    @MainActor @Test func sampleStoreCountsReviews() {
        let s = AutomationsSample.store()
        #expect(s.needsReviewTotal == 3)
        #expect(s.available)
    }
}
