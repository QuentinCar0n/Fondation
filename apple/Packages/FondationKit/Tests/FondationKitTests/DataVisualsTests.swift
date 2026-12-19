import Foundation
import SwiftUI
import Testing
@testable import FondationKit

@Suite("Data visuals")
struct DataVisualsTests {
    // MARK: Palette

    @Test func inkReadsOnTheCardInBothModes() {
        for hue in DataHue.allCases where hue != .accent {
            for (s, card) in [(ColorScheme.light, UInt32(0xFFFFFF)), (.dark, 0x1C1C1E)] {
                let r = DataContrast.ratio(hue.inkHex(s), card)
                #expect(r >= 4.5, "\(hue) ink \(s) \(r)")
            }
        }
    }

    @Test func marksReachGraphicContrastOnTheCard() {
        for hue in DataHue.allCases where hue != .accent {
            for (s, card) in [(ColorScheme.light, UInt32(0xFFFFFF)), (.dark, 0x1C1C1E)] {
                let r = DataContrast.ratio(hue.markHex(s), card)
                #expect(r >= 3, "\(hue) mark \(s) \(r)")
            }
        }
    }

    @Test func secondaryTextReadsOnCardAndPage() {
        // Default theme values (no theme palette): the iOS and Mac pages and the card.
        #expect(DataContrast.ratio(0x6C6C70, 0xFFFFFF) >= 4.5)
        #expect(DataContrast.ratio(0x6C6C70, 0xF2F2F7) >= 4.5)
        #expect(DataContrast.ratio(0x6C6C70, 0xF5F5F7) >= 4.5)
        #expect(DataContrast.ratio(0x98989F, 0x1C1C1E) >= 4.5)
        #expect(DataContrast.ratio(0x98989F, 0x141415) >= 4.5)
        #expect(DataContrast.ratio(0x98989F, 0x000000) >= 4.5)
    }

    @Test func contrastMatchesKnownValues() {
        #expect(abs(DataContrast.ratio(0x000000, 0xFFFFFF) - 21) < 0.01)
        #expect(abs(DataContrast.ratio(0x777777, 0xFFFFFF) - 4.48) < 0.02)
    }

    // MARK: Delta

    @Test func deltaDirectionToneAndText() {
        let up = DataDelta(current: 110, usual: 100)
        #expect(up.direction == .up)
        #expect(up.tone == .better)
        #expect(up.percentText == "+10%")
        #expect(up.spoken() == "10 percent higher than usual")

        let rhr = DataDelta(current: 58, usual: 61, higherIsBetter: false)
        #expect(rhr.direction == .down)
        #expect(rhr.tone == .better)
        #expect(rhr.percentText == "-4.9%")

        let flat = DataDelta(current: 100.4, usual: 100)
        #expect(flat.direction == .flat)
        #expect(flat.tone == .neutral)
        #expect(flat.percentText == "0%")

        let neutral = DataDelta(current: 80, usual: 82, higherIsBetter: nil)
        #expect(neutral.tone == .neutral)

        let zero = DataDelta(current: 5, usual: 0)
        #expect(zero.percent == nil)
        #expect(zero.percentText == "")
    }

    @Test func minutesFormat() {
        #expect(DataValueFormat.minutes(452) == [DataValuePart("7", "h"), DataValuePart("32", "min")])
        #expect(DataValueFormat.minutes(45) == [DataValuePart("45", "min")])
        #expect(DataValueFormat.spoken(DataValueFormat.minutes(452)) == "7 h 32 min")
    }

    // MARK: Rings

    @Test func ringFractionClampsAndPercentRounds() {
        #expect(RingMath.fraction(50, goal: 100) == 0.5)
        #expect(RingMath.fraction(150, goal: 100) == 1)
        #expect(RingMath.fraction(-3, goal: 100) == 0)
        #expect(RingMath.fraction(10, goal: 0) == 0)
        #expect(RingMath.percent(112.4, goal: 100) == 112)
    }

    @Test func ringLayoutFitsInsideTheRadius() {
        for count in 1...3 {
            let l = RingMath.layout(diameter: 120, count: count)
            let used = CGFloat(count) * l.stroke + CGFloat(count - 1) * l.gap
            #expect(used <= 60 * 0.45, "count \(count) uses \(used)")
            #expect(l.stroke >= 4)
        }
    }

    // MARK: Trend

    @Test func trendAverageDomainAndHighlight() {
        let d0 = Date(timeIntervalSince1970: 0)
        let pts = (0..<5).map { TrendPoint(date: d0.addingTimeInterval(Double($0) * 86_400), value: Double(10 + $0 * 10)) }
        #expect(TrendMath.average(pts) == 30)
        #expect(TrendMath.average([]) == nil)
        let zero = TrendMath.yDomain(pts, zeroBased: true, extras: [80])
        #expect(zero.lowerBound == 0)
        #expect(zero.upperBound >= 80)
        let band = TrendMath.yDomain(pts, zeroBased: false)
        #expect(band.lowerBound > 0 && band.lowerBound < 10)
        #expect(TrendMath.highlighted(pts, selection: nil)?.value == 50)
        #expect(TrendMath.highlighted(pts, selection: d0.addingTimeInterval(86_400 * 1.2))?.value == 20)
    }

    @Test func averageLabelSitsOverTheLowestRun() {
        let d0 = Date(timeIntervalSince1970: 0)
        let pts = [5.0, 9, 1, 2, 8, 7, 6].enumerated().map { TrendPoint(date: d0.addingTimeInterval(Double($0.offset) * 86_400), value: $0.element) }
        // Two points wide: the run 1, 2 (indexes 2 and 3) is the lowest; the label centers on 2.
        #expect(TrendMath.averageLabelSlot(pts, span: 2) == 2)
        // One point: the lowest bar.
        #expect(TrendMath.averageLabelSlot(pts, span: 1) == 2)
        // Wider than the chart: the whole chart, centered.
        #expect(TrendMath.averageLabelSlot(pts, span: 20) == 3)
        // A tie keeps the leading run.
        let flat = (0..<4).map { TrendPoint(date: d0.addingTimeInterval(Double($0) * 86_400), value: 3) }
        #expect(TrendMath.averageLabelSlot(flat, span: 2) == 0)
        #expect(TrendMath.averageLabelSlot([], span: 2) == nil)
        // A 72 pt label over 7 bars in 300 pt covers 2 bars; over 14 bars, 4.
        #expect(TrendMath.averageLabelSpan(count: 7, plotWidth: 300, labelWidth: 72) == 2)
        #expect(TrendMath.averageLabelSpan(count: 14, plotWidth: 300, labelWidth: 72) == 4)
        #expect(TrendMath.averageLabelSpan(count: 0, plotWidth: 300, labelWidth: 72) == 1)
    }

    @MainActor @Test func averageLabelTakesACustomText() {
        let chart = TrendChart([], style: .bar, hue: .green, title: "Work done", averageLabel: { "Usual \(Int($0))" })
        #expect(chart.averageText(4) == "Usual 4")
        let plain = TrendChart([], style: .bar, hue: .green, title: "Steps", valueText: { "\(Int($0)) steps" })
        #expect(plain.averageText(4) == "Avg 4 steps")
    }

    // MARK: Timeline row

    @Test func timelineTimeColumnWidensForTwelveHourClocks() {
        let us = Locale(identifier: "en_US"), fr = Locale(identifier: "fr_FR")
        #expect(TimelineRowMetrics.usesTwelveHourClock(us))
        #expect(!TimelineRowMetrics.usesTwelveHourClock(fr))
        #expect(TimelineRowMetrics.needsWideColumn(time: "12:31\u{202F}AM", locale: us))
        #expect(!TimelineRowMetrics.needsWideColumn(time: "23:00", locale: fr))
        // A 12 hour time under a 24 hour locale (an app setting) still gets the wide column.
        #expect(TimelineRowMetrics.needsWideColumn(time: "2:05 PM", locale: fr))
        #expect(TimelineRowMetrics.timeWidth(twelveHour: true) > TimelineRowMetrics.timeWidth(twelveHour: false))
    }

    // MARK: Card header

    @Test func cardHeaderStacksAtAccessibilitySizes() {
        #expect(DataCardHeaderLayout.alwaysStacks(.accessibility1))
        #expect(DataCardHeaderLayout.alwaysStacks(.accessibility5))
        #expect(!DataCardHeaderLayout.alwaysStacks(.large))
        #expect(!DataCardHeaderLayout.alwaysStacks(.xxxLarge))
    }

    // MARK: Sparkline

    @Test func sparklinePointsSpanTheBox() {
        let pts = SparklineMath.points([1, 2, 3], in: CGSize(width: 100, height: 40), zeroBased: false)
        #expect(pts.count == 3)
        #expect(pts[0].y > pts[2].y) // higher value draws higher
        #expect(pts.allSatisfy { $0.x >= 0 && $0.x <= 100 && $0.y >= 0 && $0.y <= 40 })
        let flat = SparklineMath.points([5, 5], in: CGSize(width: 100, height: 40), zeroBased: false)
        #expect(flat.allSatisfy { abs($0.y - 20) < 0.01 })
        #expect(SparklineMath.points([], in: CGSize(width: 10, height: 10), zeroBased: true).isEmpty)
    }

    // MARK: Day timeline

    @Test func dayTimelineClampsSpans() {
        let from = Date(timeIntervalSince1970: 0), to = from.addingTimeInterval(8 * 3600)
        let inside = DaySpan(start: from.addingTimeInterval(3600), end: from.addingTimeInterval(3 * 3600), hue: .teal, label: "a")
        let f = DayTimelineMath.frame(inside, from: from, to: to)
        #expect(f.map { abs($0.x - 0.125) < 1e-9 && abs($0.width - 0.25) < 1e-9 } == true)
        let before = DaySpan(start: from.addingTimeInterval(-7200), end: from.addingTimeInterval(1800), hue: .teal, label: "b")
        #expect(DayTimelineMath.frame(before, from: from, to: to).map { $0.x == 0 } == true)
        let outside = DaySpan(start: to.addingTimeInterval(60), end: to.addingTimeInterval(120), hue: .teal, label: "c")
        #expect(DayTimelineMath.frame(outside, from: from, to: to) == nil)
    }

    @Test func dayTimelineTicksOnTheStep() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let from = Date(timeIntervalSince1970: 23 * 3600 + 1800) // 23:30
        let to = from.addingTimeInterval(8 * 3600) // 07:30
        let ticks = DayTimelineMath.ticks(from: from, to: to, step: 3, calendar: cal)
        #expect(ticks.map { cal.component(.hour, from: $0) } == [0, 3, 6])
    }

    // MARK: Highlight

    @Test func comparisonFractions() {
        let c = HighlightComparison(currentLabel: "This week", current: 50, currentText: "", usualLabel: "Usual", usual: 100, usualText: "")
        #expect(c.fractions.current == 0.5 && c.fractions.usual == 1)
        let z = HighlightComparison(currentLabel: "", current: 0, currentText: "", usualLabel: "", usual: 0, usualText: "")
        #expect(z.fractions.current == 0 && z.fractions.usual == 0)
    }
}
