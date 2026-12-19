import Charts
import SwiftUI

// [bots] "Work done" (Wave 2 of docs/design/2026-12-19-bots-review.md): a real chart only when
// there is enough data to say something, otherwise the sentence and a small sparkline.
// - A week with work on 3 days or more: 7 bars (the past 6 days and today), with the average line
//   and a trailing axis.
// - Else, a day with work in 3 hours or more: bars per hour up to now, with the average line.
// - Else: the sentence and a word-sized sparkline of the last hours.

public struct BotWorkCard: View {
    let digest: BotDayDigest
    let sentence: String
    let now: Date
    @Environment(\.colorScheme) private var scheme

    public init(digest: BotDayDigest, sentence: String, now: Date = Date()) {
        self.digest = digest
        self.sentence = sentence
        self.now = now
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    public var body: some View {
        let chart = BotWorkChartData.of(digest, now: now)
        DataCard(title: "Work done", symbol: "checkmark.circle.fill", hue: .green,
                 timestamp: typeSize.isAccessibilitySize ? nil : chart?.span) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .bottom, spacing: 12) {
                    Text(sentence)
                        .font(DataType.sentence).foregroundStyle(DataSurface.primary(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if chart == nil {
                        BotActivityBars(values: BotDayViewsMath.lastHours(digest.hourly, count: 12, now: now))
                            .frame(width: 64, height: 24)
                            .accessibilityHidden(true)
                    }
                }
                if let chart {
                    TrendChart(chart.points, style: .bar, hue: .green, title: "Work done",
                               bucket: chart.bucket, showsAverage: true,
                               xAxis: chart.bucket == .day ? .stride(by: .day) : .stride(by: .hour, count: 3),
                               xFormat: chart.bucket == .day ? .dateTime.weekday(.narrow) : .dateTime.hour(),
                               valueText: { v in Int(v.rounded()) == 1 ? "1 thing" : "\(Int(v.rounded())) things" })
                        .frame(height: 150)
                }
            }
        }
    }
}

/// The points of the work chart, or nil when there is too little to chart.
public struct BotWorkChartData: Equatable, Sendable {
    public let points: [TrendPoint]
    public let bucket: Calendar.Component
    /// "Last 7 days" or "Today".
    public let span: String

    public static func of(_ d: BotDayDigest, now: Date, calendar: Calendar = .current) -> BotWorkChartData? {
        let today = calendar.startOfDay(for: now)
        if d.history.count >= 6, d.history.filter({ $0 > 0 }).count >= 3 {
            let past = Array(d.history.suffix(6))
            var pts: [TrendPoint] = []
            for (i, v) in past.enumerated() {
                if let day = calendar.date(byAdding: .day, value: i - past.count, to: today) {
                    pts.append(TrendPoint(date: day, value: Double(v)))
                }
            }
            pts.append(TrendPoint(date: today, value: Double(d.doneCount)))
            return BotWorkChartData(points: pts, bucket: .day, span: "Last 7 days")
        }
        if d.hourly.filter({ $0 > 0 }).count >= 3 {
            let h = calendar.component(.hour, from: now)
            let first = d.hourly.firstIndex { $0 > 0 } ?? h
            let start = max(0, min(first, h - 5))
            let pts = (start...max(start, h)).compactMap { hour -> TrendPoint? in
                calendar.date(byAdding: .hour, value: hour, to: today).map { TrendPoint(date: $0, value: Double(d.hourly[hour])) }
            }
            return BotWorkChartData(points: pts, bucket: .hour, span: "Today")
        }
        return nil
    }
}
