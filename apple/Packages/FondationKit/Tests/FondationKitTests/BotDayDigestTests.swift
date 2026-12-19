import Foundation
import Testing
@testable import FondationKit

struct BotDayDigestTests {
    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    /// 2026-12-18 at hh:mm UTC, in ms.
    private func at(_ h: Int, _ m: Int = 0) -> Int64 { Int64(1_766_016_000 + h * 3600 + m * 60) * 1000 }

    @Test func emptyDayIsQuiet() {
        let d = BotDayDigest(feed: nil, needsYou: [], status: .idle, calendar: utc)
        #expect(d.doneCount == 0)
        #expect(d.ring.done == 0 && d.ring.running == 0 && d.ring.waiting == 0)
        #expect(d.highlights(botName: "Ops") == ["Ops has a quiet day so far"])
        #expect(d.nextRunAt == nil)
        #expect(d.hourly.count == 24)
    }

    @Test func countsHoursRingAndHighlights() {
        var feed = BotTodayFeed(botId: "b")
        feed.done = [
            BotDoneItem(id: "1", kind: "turn", at: at(9, 5), title: "Shipped PR"),
            BotDoneItem(id: "2", kind: "turn", at: at(9, 40), title: "Triage"),
            BotDoneItem(id: "3", kind: "proactive", at: at(14), title: "Heads up"),
        ]
        feed.proactive.enabled = true
        feed.upcoming = .init(nextCheckAt: at(15), eveningBriefingAt: at(18))
        let card = BotPendingCard(requestId: "r", threadId: "t", title: "Push to main", openedAt: at(14, 48))
        let d = BotDayDigest(feed: feed, needsYou: [.approval(card)], status: .working, calendar: utc)
        #expect(d.doneCount == 3)
        #expect(d.proactiveCount == 1)
        #expect(d.hourly[9] == 2 && d.hourly[14] == 1)
        #expect(d.busiestHour == 9)
        #expect(abs(d.ring.done - 0.6) < 0.001 && abs(d.ring.running - 0.2) < 0.001)
        #expect(d.nextRunAt == at(15) && d.nextRunTitle == "Next check")
        let now = Date(timeIntervalSince1970: Double(at(15)) / 1000)
        #expect(d.highlights(botName: "Ops", now: now) == ["Waiting for your OK for 12 min", "Did 3 things today", "Spoke first once"])
        // Timeline: done, waiting, then what comes, in time order.
        #expect(d.events.map(\.kind) == [.done, .done, .proactive, .waiting, .check, .briefingNext])
        #expect(d.events.filter(\.past).count == 4)
    }

    @Test func budgetHighlightAndShare() {
        let cost = BotDayCost(day: "2026-12-18", usd: 4.5, limitUsd: 5, inputTokens: 0, outputTokens: 0, requests: 3)
        let d = BotDayDigest(feed: BotTodayFeed(botId: "b"), needsYou: [], status: .idle, cost: cost, calendar: utc)
        #expect(d.budgetShare == 0.9)
        #expect(d.highlights(botName: "Ops").contains("Used 90% of today's spend cap"))
        #expect(BotDayDigest.usd(nil) == "–")
        #expect(BotDayDigest.usd(1.234) == "1.23 $")
    }

    @Test func durationsAndWhen() {
        #expect(BotDayDigest.duration(minutes: 12) == "12 min")
        #expect(BotDayDigest.duration(minutes: 60) == "1 hr")
        #expect(BotDayDigest.duration(minutes: 65) == "1 hr 5 min")
        let now = Date(timeIntervalSince1970: Double(at(10)) / 1000)
        #expect(BotDayDigest.when(at(10, 12), now: now) == "in 12 min")
        #expect(BotDayDigest.when(at(9), now: now) == "now")
    }
}

struct BotDayViewsMathTests {
    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    @Test func hoursWindows() {
        var hourly = Array(repeating: 0, count: 24)
        hourly[9] = 2
        hourly[14] = 1
        let now = Date(timeIntervalSince1970: 1_766_016_000 + 15 * 3600 + 60)
        let active = BotDayViewsMath.activeHours(hourly, now: now, calendar: utc)
        #expect(active.count == 8 && active[1] == 2) // 08:00 to 15:00, at least 8 bars
        let last = BotDayViewsMath.lastHours(hourly, count: 12, now: now, calendar: utc)
        #expect(last.count == 12 && last[5] == 2 && last[10] == 1)
        let early = Date(timeIntervalSince1970: 1_766_016_000 + 2 * 3600)
        #expect(BotDayViewsMath.lastHours(hourly, count: 12, now: early, calendar: utc).count == 12)
        #expect(BotDayViewsMath.activeHours(Array(repeating: 0, count: 24), now: early, calendar: utc).count >= 1)
    }
}

struct BotJournalSummaryTests {
    @Test func countsAskedProblemsAndMedian() throws {
        let json = """
        [{"id":"a","tool":"click","decision":"auto","outcome":"ok","durationMs":100,"createdAt":1000},
         {"id":"b","tool":"type","decision":"approved_once","outcome":"ok","durationMs":300,"createdAt":2000},
         {"id":"c","tool":"key","decision":"denied","outcome":"error","durationMs":200,"createdAt":3000}]
        """
        let entries = try JSONDecoder().decode([BotJournalEntry].self, from: Data(json.utf8))
        let s = BotJournalSummary(entries)
        #expect(s.actions == 3 && s.asked == 2 && s.problems == 1)
        #expect(s.medianMs == 200)
        #expect(s.buckets.count == 16 && s.buckets.reduce(0, +) == 3)
        #expect(BotJournalSummary([]).medianMs == nil)
    }
}

struct BotDayDigestWaitingTests {
    @Test func homeThreadCardsCountAsNeedsYou() {
        let d = BotDayDigest(feed: BotTodayFeed(botId: "b"), needsYou: [], status: .waitingApproval, waitingElsewhere: 2)
        #expect(d.waitingCount == 2)
        #expect(d.approvalsWaiting == 0)
    }
}

struct BotDayDigestBusiestTests {
    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func at(_ h: Int, _ m: Int = 0) -> Int64 { Int64(1_766_016_000 + h * 3600 + m * 60) * 1000 }

    private func feed(hours: [Int]) -> BotTodayFeed {
        var f = BotTodayFeed(botId: "b")
        f.done = hours.enumerated().map { BotDoneItem(id: "\($0.offset)", kind: "turn", at: at($0.element, $0.offset), title: "T") }
        return f
    }

    @Test func busiestNeedsWorkSpreadOverHours() {
        let oneHour = BotDayDigest(feed: feed(hours: [22, 22, 22, 22]), needsYou: [], status: .idle, calendar: utc)
        #expect(!oneHour.highlightItems(botName: "Scout").contains { $0.kind == .busiest })
        let spread = BotDayDigest(feed: feed(hours: [9, 9, 14]), needsYou: [], status: .idle, calendar: utc)
        #expect(spread.highlightItems(botName: "Scout").contains { $0.kind == .busiest })
    }
}
