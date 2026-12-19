import Foundation
import Testing
@testable import FondationKit

struct BotDayTextTests {
    @Test func titlesDropTheSlashCommand() {
        #expect(BotDayText.title("/echo Shipped the release notes") == "Shipped the release notes")
        #expect(BotDayText.title("/echo shipped it") == "Shipped it")
        #expect(BotDayText.title("/summarize") == "Summarize")
        #expect(BotDayText.title("/daily_report") == "Daily report")
        #expect(BotDayText.title("Plain request\nsecond line") == "Plain request")
        #expect(BotDayText.title("") == "Turn")
        #expect(BotDayText.title("/") == "Turn")
    }

    @Test func sourcesInWordsOrNone() {
        #expect(BotDayText.source("app", kind: "turn") == "You")
        #expect(BotDayText.source("schedule", kind: "turn") == "Scheduled")
        #expect(BotDayText.source("telegram", kind: "turn") == "Telegram")
        #expect(BotDayText.source(nil, kind: "proactive") == "On its own")
        #expect(BotDayText.source(nil, kind: "briefing") == nil)
        #expect(BotDayText.source("mystery", kind: "turn") == nil)
    }

    @Test func usualNeedsThreeActiveDays() {
        #expect(BotDayText.usual([0, 0, 0, 0, 0, 2, 4]) == nil)
        #expect(BotDayText.usual([1, 0, 0, 0, 0, 2, 4]) == 1)
        #expect(BotDayText.usualText(3.26) == "3")
        #expect(BotDayText.usualText(3.67) == "4")
        #expect(BotDayText.usualText(4) == "4")
    }

    @Test func paceAgainstUsualOrPlan() {
        #expect(BotDayText.pace(done: 0, toDo: 0, usual: nil) == .quiet)
        #expect(BotDayText.pace(done: 4, toDo: 0, usual: nil) == .allDone)
        #expect(BotDayText.pace(done: 1, toDo: 2, usual: nil) == .toDo(2))
        #expect(BotDayText.pace(done: 6, toDo: 0, usual: 4) == .busier)
        #expect(BotDayText.pace(done: 4, toDo: 0, usual: 4) == .usual)
        #expect(BotDayText.pace(done: 3, toDo: 0, usual: 4) == .onPace)
        #expect(BotDayText.pace(done: 1, toDo: 0, usual: 4) == .quieter)
        #expect(BotDayText.sentence(.toDo(1)) == "1 thing still to do")
    }

    @Test func clockFollowsTheLocale() {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        let d = c.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 23, minute: 0))!
        let ms = Int64(d.timeIntervalSince1970 * 1000)
        #expect(BotProactiveText.clock(ms, locale: Locale(identifier: "en_US")).contains("PM"))
        #expect(BotProactiveText.clock(ms, locale: Locale(identifier: "fr_FR")) == "23:00")
    }
}

struct BotDayGoalTests {
    private func at(_ h: Int) -> Int64 { Int64(1_766_016_000 + h * 3600) * 1000 }

    @Test func goalIsUsualOrPlanAndCleanTitles() {
        var feed = BotTodayFeed(botId: "b")
        feed.done = [BotDoneItem(id: "1", kind: "turn", at: at(9), title: "/echo Shipped it", source: "app")]
        feed.history = [2, 0, 3, 0, 5, 0, 4]
        let d = BotDayDigest(feed: feed, needsYou: [], status: .idle)
        #expect(d.usual == 2)
        #expect(d.goal == 2 && d.goalShare == 0.5)
        #expect(d.events.first?.title == "Shipped it")
        #expect(d.events.first?.detail == "You")

        let plain = BotDayDigest(feed: BotTodayFeed(botId: "b", done: feed.done), needsYou: [], status: .working)
        #expect(plain.usual == nil && plain.goal == 2 && plain.goalShare == 0.5)
        #expect(plain.pace == .toDo(1))
    }

    @Test func weekChartNeedsThreeActiveDays() {
        var feed = BotTodayFeed(botId: "b")
        feed.history = [0, 0, 0, 0, 0, 1, 2]
        let now = Date(timeIntervalSince1970: Double(at(15)) / 1000)
        #expect(BotWorkChartData.of(BotDayDigest(feed: feed, needsYou: [], status: .idle), now: now) == nil)
        feed.history = [1, 0, 0, 0, 3, 1, 2]
        let week = BotWorkChartData.of(BotDayDigest(feed: feed, needsYou: [], status: .idle), now: now)
        #expect(week?.points.count == 7 && week?.bucket == .day)
    }
}

struct BotJournalTextTests {
    @Test func actionsInWords() {
        #expect(BotJournalText.action("read_window") == "Read window")
        #expect(BotJournalText.action("app_list") == "List apps")
        #expect(BotJournalText.action("custom_tool") == "Custom tool")
        #expect(BotJournalText.symbol("click") == "cursorarrow.click")
        #expect(BotAppName.displayName("com.apple.Notes") == "Notes")
    }
}
