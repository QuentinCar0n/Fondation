import Foundation
import Testing
@testable import FondationKit

@Suite("Health insights")
struct HealthInsightsTests {
    let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.firstWeekday = 2
        return c
    }()
    var today: Date { cal.date(from: DateComponents(year: 2026, month: 12, day: 18))! }

    /// `days` daily values ending today, newest last.
    func snapshot(_ m: HealthMetric, _ values: [Double]) -> HealthSnapshot {
        let days = values.enumerated().map { i, v in
            HealthDaySummary(date: HealthMath.dayKey(cal.date(byAdding: .day, value: -(values.count - 1 - i), to: today)!, calendar: cal), value: v)
        }
        return HealthSnapshot(enabled: true, categories: [HealthCategoryState(id: m.rawValue, allowed: true, days: days)])
    }

    @Test func sleepMoreThanUsual() {
        // 28 usual nights of 420 min, then 7 nights of 460 min.
        let s = snapshot(.sleep, Array(repeating: 420, count: 28) + Array(repeating: 460, count: 7))
        let i = HealthInsights.build(s, today: today, calendar: cal)
        #expect(i.first?.metric == .sleep)
        #expect(i.first?.sentence == "You slept 40 min more than usual each night this week.")
        #expect(abs((i.first?.current ?? 0) - 460.0 / 60) < 1e-9)
        #expect(i.first?.usual == 7)
    }

    @Test func sleepCloseToUsual() {
        let s = snapshot(.sleep, Array(repeating: 420, count: 28) + Array(repeating: 425, count: 7))
        #expect(HealthInsights.build(s, today: today, calendar: cal).first?.sentence == "Your sleep this week is close to your usual 7 h.")
    }

    @Test func stepsPercent() {
        let s = snapshot(.steps, Array(repeating: 8000, count: 28) + Array(repeating: 6000, count: 7))
        #expect(HealthInsights.build(s, today: today, calendar: cal).first?.sentence == "You walked 25% less than usual this week.")
    }

    @Test func notEnoughDataGivesNothing() {
        let s = snapshot(.steps, [8000, 9000])
        #expect(HealthInsights.build(s, today: today, calendar: cal).isEmpty)
    }

    @Test func restingHeartTrend() {
        let s = snapshot(.restingHeartRate, Array(repeating: 62, count: 7) + Array(repeating: 60, count: 21) + Array(repeating: 58, count: 7))
        let i = HealthInsights.build(s, today: today, calendar: cal).first
        #expect(i?.sentence == "Your resting heart rate is trending down: 58 bpm this week, 62 a month ago.")
        #expect((i?.trend.count ?? 0) > 20)
    }

    @Test func latestAndUsual() {
        let s = snapshot(.steps, Array(repeating: 8000, count: 10) + [12000])
        let l = HealthInsights.latest(s, .steps, today: today, calendar: cal)
        #expect(l?.value == 12000)
        #expect(l?.usual == 8000)
        #expect(HealthInsights.today(s, .steps, today: today, calendar: cal) == 12000)
    }

    @Test func durationText() {
        #expect(HealthInsights.duration(minutes: 40) == "40 min")
        #expect(HealthInsights.duration(minutes: -65) == "1 h 5 min")
        #expect(HealthInsights.duration(minutes: 120) == "2 h")
    }

    @Test func displaySentenceKeepsUnitsWithNumbers() {
        let nb = "\u{00A0}"
        #expect(HealthInsights.keepUnits("usual 7 h 27 min.") == "usual 7\(nb)h\(nb)27\(nb)min.")
        #expect(HealthInsights.keepUnits("down: 57 bpm this week") == "down: 57\(nb)bpm this week")
        #expect(HealthInsights.keepUnits("You walked 9% less") == "You walked 9% less")
    }

    @Test func detailRangeMapping() {
        #expect(HealthDetailRange.day.range == .week)
        #expect(HealthDetailRange(.sixMonths) == .sixMonths)
        #expect(HealthDetailRange.allCases.map(\.rawValue) == ["D", "W", "M", "6M", "Y"])
    }

    @Test func everyMetricHasItsSectionHue() {
        for m in HealthMetric.allCases {
            #expect(m.hue == m.section.hue)
            #expect(!m.about.isEmpty)
        }
    }
}
