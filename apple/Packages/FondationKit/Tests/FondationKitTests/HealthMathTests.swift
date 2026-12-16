import Foundation
import Testing
@testable import FondationKit

@Suite("Health summary math")
struct HealthMathTests {
    let cal = HealthMath.calendar(TimeZone(identifier: "America/Los_Angeles")!)

    func date(_ s: String) -> Date { HealthMath.date(s, calendar: cal)! }
    var today: Date { date("2026-12-15") } // a Tuesday

    func days(_ values: [(String, Double)]) -> [HealthDaySummary] {
        values.map { HealthDaySummary(date: $0.0, value: $0.1) }
    }

    @Test func dayKeysRoundTrip() {
        #expect(HealthMath.dayKey(date("2026-02-28"), calendar: cal) == "2026-02-28")
        #expect(HealthMath.date("2026-13-40", calendar: cal) == nil || HealthMath.date("bad", calendar: cal) == nil)
        #expect(HealthMath.start(of: .week, today: today, calendar: cal) == date("2026-12-09"))
    }

    @Test func weekComparesWithTheWeekBefore() {
        var all: [(String, Double)] = []
        for i in 0..<14 {
            let d = cal.date(byAdding: .day, value: -i, to: today)!
            all.append((HealthMath.dayKey(d, calendar: cal), i < 7 ? 11_000 : 10_000))
        }
        let c = HealthMath.compare(days(all), metric: .steps, range: .week, today: today, calendar: cal)
        #expect(c.current.average == 11_000)
        #expect(c.previous.average == 10_000)
        #expect(abs((c.changePercent ?? 0) - 10) < 0.0001)
        #expect(c.current.total == 77_000)
        #expect(c.current.daysWithData == 7)
    }

    @Test func noPreviousPeriodMeansNoChange() {
        let c = HealthMath.compare(days([("2026-12-14", 5)]), metric: .mindfulMinutes, range: .week, today: today, calendar: cal)
        #expect(c.changePercent == nil)
        #expect(c.current.average == 5)
    }

    @Test func measuresUseDailyLowsAndHighs() {
        let d = [HealthDaySummary(date: "2026-12-14", value: 60, min: 52, max: 71), HealthDaySummary(date: "2026-12-13", value: 58)]
        let s = HealthMath.stats(HealthMath.days(d, metric: .restingHeartRate, from: date("2026-12-01"), to: today, calendar: cal), metric: .restingHeartRate)
        #expect(s.low == 52)
        #expect(s.high == 71)
        #expect(s.total == nil)
        #expect(s.latest?.value == 60)
    }

    @Test func sixMonthsAreWeeklyAveragesOfDays() {
        // Monday 2026-12-07 to Sunday 2026-12-13: 2 days; Monday 2026-12-14 onward: 2 days.
        let d = days([("2026-12-08", 100), ("2026-12-10", 300), ("2026-12-14", 50), ("2026-12-15", 150)])
        let s = HealthMath.series(d, metric: .exerciseMinutes, range: .sixMonths, today: today, calendar: cal)
        #expect(s.count == 2)
        #expect(s[0].date == date("2026-12-07"))
        #expect(s[0].value == 200)
        #expect(s[0].days == 2)
        #expect(s[1].value == 100)
    }

    @Test func yearIsMonthly() {
        let d = days([("2026-11-02", 10), ("2026-11-20", 20), ("2026-12-01", 40)])
        let s = HealthMath.series(d, metric: .mindfulMinutes, range: .year, today: today, calendar: cal)
        #expect(s.map(\.value) == [15, 40])
    }

    @Test func sleepIsShownInHours() {
        let d = [HealthDaySummary(date: "2026-12-14", value: 450, parts: ["deep": 60, "rem": 90])]
        let p = HealthMath.series(d, metric: .sleep, range: .week, today: today, calendar: cal)
        #expect(p.first?.value == 7.5)
        #expect(p.first?.parts["deep"] == 1)
        #expect(HealthMetric.sleep.format(7.5) == "7 h 30 min")
    }

    @Test func yDomains() {
        let totals = [HealthPoint(date: today, value: 8_000)]
        #expect(HealthMath.yDomain(totals, metric: .steps).lowerBound == 0)
        #expect(HealthMath.yDomain(totals, metric: .steps).upperBound >= 10_000) // the goal fits
        let weights = [HealthPoint(date: today, value: 80), HealthPoint(date: today.addingTimeInterval(86_400), value: 78)]
        let w = HealthMath.yDomain(weights, metric: .weight)
        #expect(w.lowerBound > 70 && w.lowerBound < 78)
        #expect(w.upperBound > 80 && w.upperBound < 90)
        #expect(HealthMath.yDomain([], metric: .weight) == 0...1)
    }

    @Test func nearestPointForScrubbing() {
        let pts = [HealthPoint(date: date("2026-12-10"), value: 1), HealthPoint(date: date("2026-12-14"), value: 2)]
        #expect(HealthMath.nearest(pts, to: date("2026-12-13"))?.value == 2)
    }

    @Test func sleepNightsTakeOneSourceAndTheWakeUpDay() {
        let bed = date("2026-12-14").addingTimeInterval(-2 * 3600) // 22:00 the evening before
        func seg(_ startH: Double, _ hours: Double, _ stage: HealthSleepSegment.Stage, _ src: String) -> HealthSleepSegment {
            HealthSleepSegment(start: bed.addingTimeInterval(startH * 3600), end: bed.addingTimeInterval((startH + hours) * 3600), stage: stage, source: src)
        }
        let segments = [
            seg(0, 1, .deep, "watch"), seg(1, 4, .core, "watch"), seg(5, 2, .rem, "watch"), seg(7, 0.25, .awake, "watch"),
            // The phone recorded the same night, unstaged: not counted twice.
            seg(0, 7.5, .asleep, "phone"),
            seg(-0.5, 8, .inBed, "phone"),
        ]
        let nights = HealthSleepMath.nights(segments, calendar: cal)
        #expect(nights.count == 1)
        #expect(nights[0].date == "2026-12-14")
        #expect(nights[0].value == 420)
        #expect(nights[0].parts?["awake"] == 15)
        #expect(nights[0].parts?["deep"] == 60)
    }

    @Test func inBedAloneIsNoSleep() {
        let s = HealthSleepSegment(start: today, end: today.addingTimeInterval(3600), stage: .inBed, source: "phone")
        #expect(HealthSleepMath.nights([s], calendar: cal).isEmpty)
    }

    @Test func percentFormatting() {
        #expect(HealthFormat.percent(6.24) == "+6.2%")
        #expect(HealthFormat.percent(-12.0) == "-12%")
        #expect(HealthFormat.percent(0) == "0%")
        #expect(HealthMetric.steps.format(8412) == "8,412 steps")
        #expect(HealthMetric.bodyFat.format(19.64) == "19.6%")
    }

    @Test func sampleDataIsDeterministicAndPlausible() {
        let a = HealthSampleData.days(today: today, days: 60, calendar: cal)
        let b = HealthSampleData.days(today: today, days: 60, calendar: cal)
        #expect(a == b)
        #expect(a[.steps]?.count == 60)
        #expect((a[.restingHeartRate] ?? []).allSatisfy { (40...90).contains($0.value) })
        #expect((a[.sleep]?.count ?? 0) < 60) // a few nights without the watch
    }

    @Test func localContextOnlyListsAllowedMetrics() {
        var s = HealthSampleData.snapshot(today: today)
        for i in s.categories.indices { s.categories[i].allowed = s.categories[i].id == "steps" }
        let text = HealthModel.localContext(s, range: .week, metric: nil, today: today)
        #expect(text.contains("Steps"))
        #expect(!text.contains("Weight"))
        let msg = HealthModel.chatMessage(prompt: "How am I doing?", context: text)
        #expect(msg.hasPrefix("How am I doing?"))
        #expect(msg.contains("<health_summary"))
    }

    @Test func decodesTheDaemonState() throws {
        let json = """
        {"version":3,"enabled":true,"lastSyncMs":1765800000000,"device":"iPhone",
         "categories":[{"id":"steps","label":"Steps","unit":"steps","allowed":true,"days":[{"date":"2026-12-14","value":8000}]},
                       {"id":"sleep","label":"Sleep","unit":"min","allowed":false,"days":[{"date":"2026-12-14","value":420,"parts":{"deep":60}}]}],
         "reads":[{"atMs":1,"threadId":"thr_1","tool":"health_summary","categories":["steps"],"range":"7d","allowed":true}]}
        """
        let s = try JSONDecoder().decode(HealthSnapshot.self, from: Data(json.utf8))
        #expect(s.enabled)
        #expect(s.allowed(.steps))
        #expect(!s.allowed(.sleep))
        #expect(s.days(.sleep).first?.parts?["deep"] == 60)
        #expect(s.reads.first?.threadId == "thr_1")
        #expect(s.hasData)
    }
}
