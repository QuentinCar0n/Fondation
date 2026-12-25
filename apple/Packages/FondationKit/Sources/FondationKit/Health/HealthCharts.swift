import Charts
import SwiftUI

/// Chart colours of the Health page: each metric wears its category hue (`HealthMetric.hue`),
/// sleep stages take four distinct hues. Text never wears a mark colour.
public enum HealthPalette {
    public static func color(_ m: HealthMetric, _ s: ColorScheme) -> Color { m.hue.mark(s) }

    /// Sleep stages, bottom to top, each with its own hue (labelled in every legend).
    public static let stages: [(key: String, title: String, hue: DataHue)] = [
        ("deep", "Deep", .purple), ("core", "Core", .blue), ("rem", "REM", .teal), ("awake", "Awake", .orange),
    ]

    static func grid(_ s: ColorScheme) -> Color { DataSurface.grid(s) }
    static func axis(_ s: ColorScheme) -> Color { DataSurface.secondary(s) }
}

// MARK: - Small chart of a metric row

/// The last 30 days of a metric, as a smooth line over a soft area (bars for sleep and workouts).
/// Sparse data keeps its points and the line between them.
public struct HealthSparkChart: View {
    let metric: HealthMetric
    let points: [HealthPoint]
    @Environment(\.colorScheme) private var scheme

    public init(metric: HealthMetric, points: [HealthPoint]) {
        self.metric = metric
        self.points = points
    }

    public var body: some View {
        let color = HealthPalette.color(metric, scheme)
        let domain = HealthMath.yDomain(points, metric: metric)
        Chart {
            if metric == .sleep || metric == .workouts {
                ForEach(points) { p in
                    BarMark(x: .value("Day", p.date, unit: .day), y: .value(metric.title, p.value), width: .ratio(0.62))
                        .foregroundStyle(color.opacity(0.85))
                        .clipShape(.rect(topLeadingRadius: 1.5, topTrailingRadius: 1.5))
                }
            } else {
                ForEach(points) { p in
                    AreaMark(x: .value("Day", p.date), yStart: .value("Base", domain.lowerBound), yEnd: .value(metric.title, p.value))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(LinearGradient(colors: [color.opacity(0.26), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Day", p.date), y: .value(metric.title, p.value))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(color)
                        .lineStyle(StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                }
                if points.count <= 8 {
                    ForEach(points) { p in
                        PointMark(x: .value("Day", p.date), y: .value(metric.title, p.value)).symbolSize(14).foregroundStyle(color)
                    }
                }
                if let last = points.last {
                    PointMark(x: .value("Day", last.date), y: .value(metric.title, last.value))
                        .symbolSize(34)
                        .foregroundStyle(color)
                }
            }
        }
        .chartYScale(domain: domain)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .accessibilityHidden(true)
    }
}

// MARK: - Detail chart

/// The large interactive chart of a metric's detail page: axes, goal line, scrubbing.
public struct HealthDetailChart: View {
    let metric: HealthMetric
    let points: [HealthPoint]
    let range: HealthRange
    @Binding var selection: Date?
    @Environment(\.colorScheme) private var scheme

    public init(metric: HealthMetric, points: [HealthPoint], range: HealthRange, selection: Binding<Date?>) {
        self.metric = metric
        self.points = points
        self.range = range
        _selection = selection
    }

    private var unit: Calendar.Component { Self.unit(range) }

    /// The calendar unit of one point of a range.
    static func unit(_ range: HealthRange) -> Calendar.Component {
        switch range.bucket {
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        }
    }

    private var selected: HealthPoint? { selection.flatMap { HealthMath.nearest(points, to: $0) } }
    @TextSize private var axisSize: CGFloat = 10.5

    private func goalLabel(_ goal: Double) -> some View {
        Text(metric == .sleep ? "Goal" : "Goal \(metric.format(goal))")
            .glyphFont(10, weight: .medium)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(DataSurface.card(scheme)))
            .foregroundStyle(HealthPalette.axis(scheme))
    }

    /// Drawn as bars (sleep stages, workouts, a week of daily totals) rather than a line.
    private var barred: Bool { metric == .sleep || metric == .workouts || (metric.kind == .total && range == .week) }

    public var body: some View {
        let color = HealthPalette.color(metric, scheme)
        let domain = HealthMath.yDomain(points, metric: metric)
        Chart {
            if metric == .sleep {
                ForEach(points) { p in
                    ForEach(HealthPalette.stages, id: \.key) { st in
                        BarMark(x: .value("Date", p.date, unit: unit), y: .value("Hours", p.parts[st.key] ?? 0), width: .ratio(0.7))
                            .foregroundStyle(by: .value("Stage", st.title))
                            .opacity(selected == nil || selected?.date == p.date ? 1 : 0.45)
                    }
                }
            } else if barred {
                ForEach(points) { p in
                    BarMark(x: .value("Date", p.date, unit: unit), y: .value(metric.title, p.value), width: .ratio(0.62))
                        .foregroundStyle(color.opacity(selected == nil || selected?.date == p.date ? 1 : 0.45))
                        .clipShape(.rect(topLeadingRadius: 4, topTrailingRadius: 4))
                }
            } else {
                ForEach(points) { p in
                    AreaMark(x: .value("Date", p.date), yStart: .value("Base", domain.lowerBound), yEnd: .value(metric.title, p.value))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(LinearGradient(colors: [color.opacity(0.24), color.opacity(0.01)], startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Date", p.date), y: .value(metric.title, p.value))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(color)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
                // Measures show their daily band (lowest to highest) behind the line.
                if metric.kind == .measure, points.contains(where: { $0.low != nil && $0.high != nil && $0.high != $0.low }) {
                    ForEach(points) { p in
                        if let lo = p.low, let hi = p.high {
                            RuleMark(x: .value("Date", p.date), yStart: .value("Low", lo), yEnd: .value("High", hi))
                                .foregroundStyle(color.opacity(0.22))
                                .lineStyle(StrokeStyle(lineWidth: range == .week ? 6 : 3, lineCap: .round))
                        }
                    }
                }
                if points.count <= 31 {
                    ForEach(points) { p in
                        PointMark(x: .value("Date", p.date), y: .value(metric.title, p.value))
                            .symbolSize(range == .week ? 46 : 18)
                            .foregroundStyle(color)
                    }
                }
            }
            if let goal = metric.goal {
                RuleMark(y: .value("Goal", goal))
                    .foregroundStyle(HealthPalette.axis(scheme).opacity(0.8))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    // Sleep bars reach the goal line, so its label sits in the axis gutter, not on a bar.
                    .annotation(position: metric == .sleep ? .trailing : .top, alignment: metric == .sleep ? .center : .trailing,
                                spacing: 2, overflowResolution: .init(x: .disabled, y: .disabled)) {
                        goalLabel(goal)
                    }
            }
            if let s = selected {
                // Bars span their bucket; lines put each point at the bucket's start.
                if barred {
                    RuleMark(x: .value("Selected", s.date, unit: range.bucket == .day ? .day : unit))
                        .foregroundStyle(HealthPalette.axis(scheme).opacity(0.5))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                        .zIndex(-1)
                } else {
                    RuleMark(x: .value("Selected", s.date))
                        .foregroundStyle(HealthPalette.axis(scheme).opacity(0.5))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                        .zIndex(-1)
                }
                if !barred {
                    PointMark(x: .value("Selected", s.date), y: .value(metric.title, s.value))
                        .symbolSize(90)
                        .foregroundStyle(color)
                        .symbol { Circle().fill(color).frame(width: 10, height: 10).overlay(Circle().stroke(DataSurface.card(scheme), lineWidth: 2)) }
                }
            }
        }
        .chartYScale(domain: metric == .sleep ?0...max(10, (points.map { $0.parts.values.reduce(0, +) }.max() ?? 0) * 1.1) : domain)
        .chartXSelection(value: $selection)
        .chartForegroundStyleScale(domain: HealthPalette.stages.map(\.title),
                                   range: HealthPalette.stages.map { $0.hue.mark(scheme) })
        .chartLegend(metric == .sleep ? .visible : .hidden)
        .chartLegend(position: .top, alignment: .leading, spacing: 10)
        .chartXAxis {
            AxisMarks(values: xTicks) { v in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(HealthPalette.grid(scheme).opacity(0.6))
                AxisValueLabel(format: xFormat, centered: range == .week)
                    .font(.system(size: axisSize))
                    .foregroundStyle(HealthPalette.axis(scheme))
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { v in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(HealthPalette.grid(scheme))
                AxisValueLabel {
                    if let d = v.as(Double.self) {
                        Text(metric == .sleep ? "\(HealthFormat.number(d)) h" : HealthFormat.number(d, decimals: d.rounded() == d ? 0 : 1))
                            .textFont(10.5).monospacedDigit()
                            .foregroundStyle(HealthPalette.axis(scheme))
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                if let s = selected, let plot = proxy.plotFrame, let x = proxy.position(forX: s.date) {
                    let frame = geo[plot]
                    HealthSelectionCallout(metric: metric, point: s, range: range)
                        .fixedSize()
                        .position(x: min(max(frame.minX + x, frame.minX + 70), frame.maxX - 70), y: frame.minY + 2)
                        .allowsHitTesting(false)
                }
            }
        }
        // The chart keeps its height: its labels stop growing before they cover the drawing.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityChartDescriptor(HealthChartDescriptor(metric: metric, points: points))
    }

    private var xTicks: AxisMarkValues { Self.ticks(range) }
    private var xFormat: Date.FormatStyle { Self.format(range) }

    static func ticks(_ range: HealthRange) -> AxisMarkValues {
        switch range {
        case .week: .stride(by: .day)
        case .month: .stride(by: .day, count: 7)
        case .sixMonths: .stride(by: .month)
        case .year: .stride(by: .month, count: 2)
        }
    }

    static func format(_ range: HealthRange) -> Date.FormatStyle {
        switch range {
        case .week: .dateTime.weekday(.abbreviated)
        case .month: .dateTime.month(.abbreviated).day()
        case .sixMonths, .year: .dateTime.month(.abbreviated)
        }
    }
}

/// The value under the finger or pointer.
struct HealthSelectionCallout: View {
    let metric: HealthMetric
    let point: HealthPoint
    let range: HealthRange
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(HealthDates.label(point.date, bucket: range.bucket))
                .textFont(10.5, weight: .medium)
                .foregroundStyle(DataSurface.secondary(scheme))
            HStack(spacing: 5) {
                Circle().fill(HealthPalette.color(metric, scheme)).frame(width: 7, height: 7)
                Text(metric.format(point.value)).textFont(13, weight: .semibold).monospacedDigit()
                    .foregroundStyle(DataSurface.primary(scheme))
            }
            if range.bucket != .day {
                Text("Daily average, \(point.days) days").textFont(10).foregroundStyle(DataSurface.secondary(scheme))
            } else if let lo = point.low, let hi = point.high, lo != hi {
                Text("\(metric.format(lo, unit: false)) to \(metric.format(hi))").textFont(10).foregroundStyle(DataSurface.secondary(scheme))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DataSurface.inset(scheme)))
    }
}

public enum HealthDates {
    public static func label(_ d: Date, bucket: HealthBucket) -> String {
        switch bucket {
        case .day:
            let cal = HealthMath.calendar()
            if cal.isDateInToday(d) { return "Today" }
            if cal.isDateInYesterday(d) { return "Yesterday" }
            return d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        case .week:
            return "Week of " + d.formatted(.dateTime.month(.abbreviated).day())
        case .month:
            return d.formatted(.dateTime.month(.wide).year())
        }
    }

    public static func span(_ from: Date, _ to: Date) -> String {
        let sameYear = HealthMath.calendar().isDate(from, equalTo: to, toGranularity: .year)
        let a = from.formatted(sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
        return "\(a) to \(to.formatted(.dateTime.month(.abbreviated).day().year()))"
    }
}

/// VoiceOver Audio Graph of a metric's chart.
struct HealthChartDescriptor: AXChartDescriptorRepresentable {
    let metric: HealthMetric
    let points: [HealthPoint]

    func makeChartDescriptor() -> AXChartDescriptor {
        let values = points.map(\.value)
        let x = AXCategoricalDataAxisDescriptor(title: "Date", categoryOrder: points.map { HealthDates.label($0.date, bucket: .day) })
        let y = AXNumericDataAxisDescriptor(title: metric.title, range: (values.min() ?? 0)...(max(values.max() ?? 1, (values.min() ?? 0) + 1)),
                                            gridlinePositions: []) { metric.format($0) }
        let series = AXDataSeriesDescriptor(name: metric.title, isContinuous: true,
                                            dataPoints: points.map { .init(x: HealthDates.label($0.date, bucket: .day), y: $0.value) })
        return AXChartDescriptor(title: metric.title, summary: nil, xAxis: x, yAxis: y, additionalAxes: [], series: [series])
    }
}
