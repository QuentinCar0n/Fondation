import SwiftUI

/// The detail's D view: the latest day of a metric against its goal and its usual level, the
/// night's stages for sleep, and the last seven days around it.
struct HealthDayView: View {
    let model: HealthModel
    let metric: HealthMetric
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let latest = HealthInsights.latest(model.snapshot, metric, today: model.today)
        VStack(alignment: .leading, spacing: 16) {
            if let l = latest {
                headline(l)
                if let goal = metric.goal, metric.kind == .total { goalCard(l, goal: goal) }
                if let u = l.usual { usualCard(l, usual: u) }
                if metric == .sleep, let night = night(l.date) { stagesCard(night) }
                if metric.kind == .measure, let band = band(l.date) { bandCard(band) }
                weekCard(l.date)
            } else {
                DataCard {
                    DataEmptyState(symbol: metric.symbol, hue: metric.hue, title: "No \(metric.title.lowercased()) yet",
                                   message: "Sync from your iPhone to see this day.")
                }
            }
        }
    }

    private func headline(_ l: HealthLatest) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(metric.kind == .measure ? "Latest" : metric == .sleep ? "Last night" : "Total")
                .textFont(DataType.captionStrong).foregroundStyle(DataSurface.secondary(scheme))
            DataCountingValue(l.value, format: metric.parts, numberFont: DataType.hero, unitFont: .style(.title3, weight: .semibold, design: .rounded))
            Text(HealthDates.label(l.date, bucket: .day)).textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
        }
        .accessibilityElement(children: .combine)
    }

    private func goalCard(_ l: HealthLatest, goal: Double) -> some View {
        DataCard(title: "Goal", symbol: "target", hue: metric.hue) {
            HStack(spacing: 20) {
                RingGaugeLabeled(RingValue(label: metric.title, value: l.value, goal: goal, hue: metric.hue),
                                 diameter: 96, text: "\(RingMath.percent(l.value, goal: goal))%", caption: "of goal")
                VStack(alignment: .leading, spacing: 4) {
                    Text(l.value >= goal ? "Goal reached" : "\(metric.format(goal - l.value)) to go")
                        .textFont(DataType.sentence).foregroundStyle(DataSurface.primary(scheme))
                    Text("Daily goal \(metric.format(goal))").textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                }
            }
        }
    }

    private func usualCard(_ l: HealthLatest, usual: Double) -> some View {
        let d = DataDelta(current: l.value, usual: usual, higherIsBetter: metric.higherIsBetter)
        let sentence: String = {
            switch d.direction {
            case .flat: "About the same as usual."
            case .up: "\(d.percentText.dropFirst()) above your usual level."
            case .down: "\(d.percentText.dropFirst()) below your usual level."
            }
        }()
        return HighlightCard(title: "Compared with usual", symbol: "chart.bar.fill", hue: metric.hue, sentence: sentence,
                             visual: .comparison(HighlightComparison(currentLabel: HealthDates.label(l.date, bucket: .day), current: l.value,
                                                                     currentText: metric.format(l.value), usualLabel: "Usual, 30 days",
                                                                     usual: usual, usualText: metric.format(usual))))
    }

    private func night(_ date: Date) -> HealthPoint? {
        HealthMath.days(model.snapshot.days(.sleep), metric: .sleep, from: date, to: date).first
    }

    private func stagesCard(_ p: HealthPoint) -> some View {
        DataCard(title: "Stages", symbol: "moon.zzz.fill", hue: .purple) {
            HealthStageBreakdown(stages: HealthPalette.stages.map { ($0.title, $0.hue, p.parts[$0.key] ?? 0) })
        }
    }

    private func band(_ date: Date) -> (low: Double, high: Double, avg: Double)? {
        guard let p = HealthMath.days(model.snapshot.days(metric), metric: metric, from: date, to: date).first,
              let lo = p.low, let hi = p.high, hi > lo else { return nil }
        return (lo, hi, p.value)
    }

    private func bandCard(_ b: (low: Double, high: Double, avg: Double)) -> some View {
        DataCard(title: "Range that day", symbol: "arrow.up.and.down", hue: metric.hue) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    MetricTile(label: "Lowest", value: b.low, format: metric.parts, size: .compact)
                    MetricTile(label: "Average", value: b.avg, format: metric.parts, size: .compact)
                    MetricTile(label: "Highest", value: b.high, format: metric.parts, size: .compact)
                }
                GeometryReader { geo in
                    let span = max(b.high - b.low, 0.0001)
                    Capsule().fill(metric.hue.track(scheme))
                    Circle().fill(metric.hue.mark(scheme)).frame(width: 12, height: 12)
                        .overlay(Circle().stroke(DataSurface.card(scheme), lineWidth: 2))
                        .position(x: geo.size.width * (b.avg - b.low) / span, y: 4)
                }
                .frame(height: 8)
                .padding(.horizontal, 6)
                .accessibilityHidden(true)
            }
        }
    }

    private func weekCard(_ date: Date) -> some View {
        let cal = HealthMath.calendar()
        let from = cal.date(byAdding: .day, value: -6, to: date) ?? date
        let pts = HealthMath.days(model.snapshot.days(metric), metric: metric, from: from, to: date)
        return DataCard(title: "Last 7 days", symbol: "calendar", hue: metric.hue) {
            TrendChart(pts.map { TrendPoint(date: $0.date, value: $0.value, low: $0.low, high: $0.high) },
                       style: metric.trendStyle, hue: metric.hue, title: metric.title, zeroBased: metric.zeroBased,
                       showsAverage: true, goal: metric.goal,
                       xAxis: .stride(by: .day), xFormat: .dateTime.weekday(.narrow),
                       valueText: { metric.format($0) }, dateText: { HealthDates.label($0, bucket: .day) },
                       selection: .constant(date))
                .frame(height: 160)
                .padding(.top, 30) // room for the callout
        }
    }
}
