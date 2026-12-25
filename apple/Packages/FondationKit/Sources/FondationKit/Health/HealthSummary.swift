import SwiftUI

// The Home tab with data: today at a glance (rings), highlights, then every category's metrics as
// cards. Built from the shared data visuals (DataVisuals/).

/// Today at a glance: steps, last night's sleep and mindful minutes against their goals, as three
/// rings (one category each, so one hue each) and a legend with the numbers. Exercise stands in
/// when there is no mindfulness data.
struct HealthTodayCard: View {
    let model: HealthModel
    let onOpen: (HealthMetric) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let metrics: [HealthMetric] = [.steps, .sleep, .mindfulMinutes]

    private struct Item: Identifiable {
        let metric: HealthMetric
        let value: Double?
        let goal: Double
        var id: HealthMetric { metric }
    }

    private var items: [Item] {
        let pick = model.snapshot.days(.mindfulMinutes).isEmpty ? [HealthMetric.steps, .sleep, .exerciseMinutes] : Self.metrics
        return pick.compactMap { m in
            guard let goal = m.goal, !model.snapshot.days(m).isEmpty else { return nil }
            return Item(metric: m, value: HealthInsights.today(model.snapshot, m, today: model.today), goal: goal)
        }
    }

    var body: some View {
        let items = items
        if !items.isEmpty {
            DataCard(title: "Today", symbol: "sun.max.fill", hue: .orange,
                     timestamp: model.today.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())) {
                let rings = RingGauge(items.map { RingValue(label: $0.metric.title, value: $0.value ?? 0, goal: $0.goal, hue: $0.metric.hue) },
                                      diameter: 128)
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 16) { rings; legend(items) }
                } else {
                    HStack(alignment: .center, spacing: 20) {
                        rings
                        // Wide windows lay the three goals out in a row so the card has no empty half.
                        ViewThatFits(in: .horizontal) {
                            legend(items, axis: .horizontal).padding(.leading, 12)
                            legend(items)
                        }
                    }
                }
            }
        }
    }

    private func legend(_ items: [Item], axis: Axis = .vertical) -> some View {
        let layout = axis == .horizontal ? AnyLayout(HStackLayout(alignment: .top, spacing: 40))
                                         : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        return layout {
            ForEach(items) { it in
                Button { onOpen(it.metric) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(it.metric == .exerciseMinutes ? "Exercise" : it.metric == .sleep ? "Sleep last night" : it.metric == .mindfulMinutes ? "Mindful" : it.metric.title)
                            .textFont(DataType.captionStrong)
                            .foregroundStyle(it.metric.hue.ink(scheme))
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            if let v = it.value {
                                DataCountingValue(v, format: it.metric == .sleep ? it.metric.parts : { [DataValuePart($0.formatted(.number.precision(.fractionLength(0))))] },
                                                  numberFont: DataType.smallNumber, unitFont: DataType.caption)
                            } else {
                                Text("None yet").textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                            }
                            Text("/ " + (it.metric == .sleep ? "\(Int(it.goal))\u{00A0}h" : it.metric.format(it.goal)))
                                .textFont(DataType.caption)
                                .foregroundStyle(DataSurface.secondary(scheme))
                        }
                    }
                    .frame(minWidth: axis == .horizontal ? 150 : nil, maxWidth: axis == .horizontal ? nil : .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(it.metric.title), \(it.value.map { it.metric.format($0) } ?? "none yet") of \(it.metric.format(it.goal))")
                .accessibilityHint("Opens the chart")
            }
        }
    }
}

/// The highlight cards, two columns when the width allows.
struct HealthHighlights: View {
    let model: HealthModel
    let onOpen: (HealthMetric) -> Void

    var body: some View {
        let insights = HealthInsights.build(model.snapshot, today: model.today)
        if !insights.isEmpty {
            VStack(alignment: .leading, spacing: DataMetrics.gridSpacing) {
                SectionHeader("Highlights")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 420), spacing: DataMetrics.gridSpacing, alignment: .top)],
                          alignment: .leading, spacing: DataMetrics.gridSpacing) {
                    ForEach(insights) { i in
                        HighlightCard(title: i.metric.title, symbol: i.metric.symbol, hue: i.metric.hue, sentence: i.displaySentence,
                                      visual: visual(i)) { onOpen(i.metric) }
                    }
                }
            }
        }
    }

    private func visual(_ i: HealthInsight) -> HighlightCard.Visual {
        if let c = i.current, let u = i.usual {
            let text: (Double) -> String = { v in
                switch i.metric {
                case .workouts: "\(HealthFormat.number(v, decimals: v.rounded() == v ? 0 : 1)) sessions"
                case .steps: i.metric.format(v)
                default: i.metric.format(v)
                }
            }
            return .comparison(HighlightComparison(currentLabel: i.currentLabel, current: c, currentText: text(c),
                                                   usualLabel: i.usualLabel, usual: u, usualText: text(u)))
        }
        if i.trend.count > 1 { return .trend(i.trend, .line) }
        return .none
    }
}

/// One metric as a card: latest value, change against usual, a small chart of the last weeks.
struct HealthMetricCard: View {
    let metric: HealthMetric
    let model: HealthModel
    let onOpen: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let latest = HealthInsights.latest(model.snapshot, metric, today: model.today)
        let spark = HealthMath.series(model.snapshot.days(metric), metric: metric,
                                      range: metric.kind == .total ? .month : .month, today: model.today)
        let values = Array(spark.map(\.value).suffix(14))
        DataCard(title: metric.title, symbol: metric.symbol, hue: metric.hue,
                 timestamp: latest.map { HealthDates.label($0.date, bucket: .day) }, content: {
            // Accessibility sizes: the chart goes under the number so the number keeps its width.
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                                                      : AnyLayout(HStackLayout(alignment: .bottom, spacing: 12))
            layout {
                MetricTile(value: latest?.value, format: metric.parts,
                           delta: latest.flatMap { l in l.usual.map { DataDelta(current: l.value, usual: $0, higherIsBetter: metric.higherIsBetter) } },
                           deltaLabel: "vs usual", emptyText: "No data")
                    .layoutPriority(1)
                if values.count > 1 {
                    Sparkline(values, style: metric.kind == .total ? .bars : .line, hue: metric.hue)
                        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 112)
                        .frame(width: typeSize.isAccessibilitySize ? nil : 112, height: 44)
                }
            }
        }, action: onOpen)
        .accessibilityLabel(accessibility(latest))
        .accessibilityHint("Opens the chart")
    }

    private func accessibility(_ l: HealthLatest?) -> String {
        guard let l else { return "\(metric.title), no data" }
        var s = "\(metric.title), \(metric.format(l.value)), \(HealthDates.label(l.date, bucket: .day))"
        if let u = l.usual { s += ", " + DataDelta(current: l.value, usual: u, higherIsBetter: metric.higherIsBetter).spoken() }
        return s
    }
}

/// Every category with data: a section header, then its metric cards in a grid.
struct HealthCategoryList: View {
    let model: HealthModel
    let platform: HealthPlatform
    let onOpen: (HealthMetric) -> Void

    var body: some View {
        let sections = HealthSection.allCases.filter { s in s.metrics.contains { !model.snapshot.days($0).isEmpty } }
        VStack(alignment: .leading, spacing: DataMetrics.sectionSpacing) {
            ForEach(sections) { s in
                VStack(alignment: .leading, spacing: DataMetrics.gridSpacing) {
                    SectionHeader(s.title)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: platform == .mac ? 280 : 300), spacing: DataMetrics.gridSpacing, alignment: .top)],
                              alignment: .leading, spacing: DataMetrics.gridSpacing) {
                        ForEach(s.metrics.filter { !model.snapshot.days($0).isEmpty }) { m in
                            HealthMetricCard(metric: m, model: model) { onOpen(m) }
                        }
                    }
                }
            }
        }
    }
}
