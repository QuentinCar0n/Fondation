import Charts
import SwiftUI

/// One point of a trend: a date bucket and its value, with an optional low...high band.
public struct TrendPoint: Identifiable, Equatable, Sendable {
    public var date: Date
    public var value: Double
    public var low: Double?
    public var high: Double?
    public var id: Date { date }
    public init(date: Date, value: Double, low: Double? = nil, high: Double? = nil) {
        self.date = date
        self.value = value
        self.low = low
        self.high = high
    }
}

/// The arithmetic behind a trend chart, tested.
public enum TrendMath {
    public static func average(_ points: [TrendPoint]) -> Double? {
        guard !points.isEmpty else { return nil }
        return points.map(\.value).reduce(0, +) / Double(points.count)
    }

    /// The y band: from zero for counts and totals (with headroom for the goal and the average),
    /// else the data padded by 15 % so a measure's changes stay visible.
    public static func yDomain(_ points: [TrendPoint], zeroBased: Bool, extras: [Double] = []) -> ClosedRange<Double> {
        let highs = points.map { $0.high ?? $0.value } + extras
        let lows = points.map { $0.low ?? $0.value } + extras
        guard let top = highs.max(), let bottom = lows.min() else { return 0...1 }
        if zeroBased { return 0...max(top * 1.12, 1) }
        let span = max(top - bottom, max(abs(top) * 0.02, 1))
        return max(0, bottom - span * 0.15)...(top + span * 0.15)
    }

    /// The point nearest to a date (scrubbing).
    public static func nearest(_ points: [TrendPoint], to d: Date) -> TrendPoint? {
        points.min { abs($0.date.timeIntervalSince(d)) < abs($1.date.timeIntervalSince(d)) }
    }

    /// Where the average label goes: the index at the middle of the run of `span` consecutive
    /// points whose highest value is the lowest (the leading one on a tie), so the label sits above
    /// the line over low bars instead of on a tall one. nil without points.
    public static func averageLabelSlot(_ points: [TrendPoint], span: Int) -> Int? {
        guard !points.isEmpty else { return nil }
        let n = min(max(span, 1), points.count)
        var best = 0, bestMax = Double.infinity
        for start in 0...(points.count - n) {
            let m = points[start..<(start + n)].map { $0.high ?? $0.value }.max() ?? 0
            if m < bestMax { best = start; bestMax = m }
        }
        return best + (n - 1) / 2
    }

    /// How many points the average label covers, for a label `labelWidth` wide over a plot
    /// `plotWidth` wide.
    public static func averageLabelSpan(count: Int, plotWidth: Double, labelWidth: Double) -> Int {
        guard count > 0, plotWidth > 0 else { return 1 }
        return min(count, max(1, Int((labelWidth / (plotWidth / Double(count))).rounded(.up))))
    }

    /// The point the chart marks: the selection, else the latest.
    public static func highlighted(_ points: [TrendPoint], selection: Date?) -> TrendPoint? {
        if let selection { return nearest(points, to: selection) }
        return points.max { $0.date < $1.date }
    }
}

/// A bar or line trend in Swift Charts: one hue, an optional dashed average and goal, the latest
/// (or scrubbed) point highlighted with a callout, a trailing y axis. VoiceOver gets an audio graph.
///
/// ```swift
/// TrendChart(points, style: .bar, hue: .orange, title: "Steps",
///            showsAverage: true, valueText: { "\(Int($0)) steps" }, selection: $selected)
/// ```
public struct TrendChart: View {
    public enum Style: Sendable { case bar, line }

    let points: [TrendPoint]
    let style: Style
    let hue: DataHue
    let title: String
    let bucket: Calendar.Component
    let zeroBased: Bool
    let showsAverage: Bool
    let goal: Double?
    let compact: Bool
    let valueText: (Double) -> String
    let averageText: (Double) -> String
    let dateText: (Date) -> String
    let xAxis: AxisMarkValues
    let xFormat: Date.FormatStyle
    @Binding var selection: Date?
    @Environment(\.colorScheme) private var scheme

    /// - Parameters:
    ///   - bucket: the calendar unit of one point (bars span it).
    ///   - compact: no axes, no callout (cards); the full chart opens on tap.
    ///   - valueText: a value with its unit, for the callout, the average label and VoiceOver.
    ///   - averageLabel: the text of the average label (default "Avg" and the value).
    public init(_ points: [TrendPoint], style: Style, hue: DataHue, title: String,
                bucket: Calendar.Component = .day, zeroBased: Bool? = nil, showsAverage: Bool = true,
                goal: Double? = nil, compact: Bool = false,
                xAxis: AxisMarkValues = .automatic(desiredCount: 5),
                xFormat: Date.FormatStyle = .dateTime.month(.abbreviated).day(),
                valueText: @escaping (Double) -> String = { $0.formatted(.number.precision(.fractionLength(0))) },
                averageLabel: ((Double) -> String)? = nil,
                dateText: @escaping (Date) -> String = { $0.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) },
                selection: Binding<Date?> = .constant(nil)) {
        self.points = points.sorted { $0.date < $1.date }
        self.style = style
        self.hue = hue
        self.title = title
        self.bucket = bucket
        self.zeroBased = zeroBased ?? (style == .bar)
        self.showsAverage = showsAverage
        self.goal = goal
        self.compact = compact
        self.xAxis = xAxis
        self.xFormat = xFormat
        self.valueText = valueText
        self.averageText = averageLabel ?? { "Avg \(valueText($0))" }
        self.dateText = dateText
        _selection = selection
    }

    private var selected: TrendPoint? { selection.flatMap { TrendMath.nearest(points, to: $0) } }

    public var body: some View {
        let mark = hue.mark(scheme)
        let average = showsAverage ? TrendMath.average(points) : nil
        let highlight = TrendMath.highlighted(points, selection: selection)
        let domain = TrendMath.yDomain(points, zeroBased: zeroBased, extras: [goal, average].compactMap { $0 })
        Chart {
            switch style {
            case .bar:
                ForEach(points) { p in
                    BarMark(x: .value("Date", p.date, unit: bucket), y: .value(title, p.value), width: .ratio(compact ? 0.66 : 0.6))
                        .foregroundStyle(mark.opacity(barOpacity(p)))
                        .clipShape(.rect(topLeadingRadius: compact ? 2 : 4, topTrailingRadius: compact ? 2 : 4))
                }
            case .line:
                if points.contains(where: { $0.low != nil && $0.high != nil && $0.low != $0.high }) {
                    ForEach(points) { p in
                        if let lo = p.low, let hi = p.high {
                            RuleMark(x: .value("Date", p.date), yStart: .value("Low", lo), yEnd: .value("High", hi))
                                .foregroundStyle(mark.opacity(0.22))
                                .lineStyle(StrokeStyle(lineWidth: points.count > 60 ? 2 : 4, lineCap: .round))
                        }
                    }
                }
                ForEach(points) { p in
                    AreaMark(x: .value("Date", p.date), yStart: .value("Base", domain.lowerBound), yEnd: .value(title, p.value))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(LinearGradient(colors: [mark.opacity(scheme == .dark ? 0.3 : 0.22), mark.opacity(0)],
                                                        startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Date", p.date), y: .value(title, p.value))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(mark)
                        .lineStyle(StrokeStyle(lineWidth: compact ? 2 : 2.5, lineCap: .round, lineJoin: .round))
                }
                if let h = highlight {
                    PointMark(x: .value("Date", h.date), y: .value(title, h.value))
                        .symbol {
                            Circle().fill(mark).frame(width: compact ? 7 : 10, height: compact ? 7 : 10)
                                .overlay(Circle().stroke(DataSurface.card(scheme), lineWidth: 2))
                        }
                }
            }
            if let average {
                RuleMark(y: .value("Average", average))
                    .foregroundStyle(DataSurface.secondary(scheme).opacity(0.7))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            if let goal {
                RuleMark(y: .value("Goal", goal))
                    .foregroundStyle(hue.ink(scheme).opacity(0.7))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [1, 3]))
                    .annotation(position: .top, alignment: .trailing, spacing: 2) {
                        if !compact {
                            Text("Goal \(valueText(goal))")
                                .textFont(.style(.caption2, weight: .semibold).monospacedDigit())
                                .foregroundStyle(hue.ink(scheme))
                                .padding(.horizontal, 4)
                                .background(Capsule().fill(DataSurface.card(scheme).opacity(0.9)))
                        }
                    }
            }
            if let s = selected, !compact {
                RuleMark(x: .value("Selected", s.date, unit: style == .bar ? bucket : .second))
                    .foregroundStyle(DataSurface.secondary(scheme).opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .zIndex(-1)
            }
        }
        .chartYScale(domain: domain)
        .chartXSelection(value: compact ? .constant(nil) : $selection)
        .chartXAxis {
            if compact {
                AxisMarks { _ in }
            } else {
                AxisMarks(values: xAxis) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(DataSurface.grid(scheme))
                    AxisValueLabel(format: xFormat)
                        .font(.system(.caption2).monospacedDigit())
                        .foregroundStyle(DataSurface.secondary(scheme))
                }
            }
        }
        .chartYAxis {
            if compact {
                AxisMarks { _ in }
            } else {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { v in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(DataSurface.grid(scheme))
                    AxisValueLabel {
                        if let d = v.as(Double.self) {
                            Text(d.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))))
                                .textFont(.style(.caption2).monospacedDigit())
                                .foregroundStyle(DataSurface.secondary(scheme))
                        }
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                // The average label sits above the line over the lowest run of points (a label
                // pinned to the leading edge sat on a bar taller than the average).
                if !compact, let average, let plot = proxy.plotFrame, let y = proxy.position(forY: average) {
                    let frame = geo[plot]
                    let span = TrendMath.averageLabelSpan(count: points.count, plotWidth: frame.width, labelWidth: averageLabelWidth + 8)
                    if let slot = TrendMath.averageLabelSlot(points, span: span), let x = centerX(points[slot], proxy) {
                        let half = averageLabelWidth / 2
                        averageLabelView(average)
                            .position(x: min(max(frame.minX + x, frame.minX + half), frame.maxX - half),
                                      y: frame.minY + y - averageLabelHeight / 2 - 2)
                            .allowsHitTesting(false)
                    }
                }
                if !compact, let s = selected, let plot = proxy.plotFrame, let x = proxy.position(forX: s.date) {
                    let frame = geo[plot]
                    TrendCallout(date: dateText(s.date), value: valueText(s.value), hue: hue)
                        .fixedSize()
                        .position(x: min(max(frame.minX + x, frame.minX + 64), frame.maxX - 64), y: frame.minY - 22)
                        .allowsHitTesting(false)
                }
            }
        }
        .animation(DataMotion.change, value: points)
        .accessibilityChartDescriptor(TrendChartDescriptor(title: title, points: points, valueText: valueText, dateText: dateText))
    }

    @State private var averageLabelWidth: CGFloat = 72
    @State private var averageLabelHeight: CGFloat = 16

    private func averageLabelView(_ average: Double) -> some View {
        Text(averageText(average))
            .textFont(.style(.caption2, weight: .semibold).monospacedDigit())
            .foregroundStyle(DataSurface.secondary(scheme))
            .padding(.horizontal, 4)
            .background(Capsule().fill(DataSurface.card(scheme).opacity(0.9)))
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: {
                averageLabelWidth = $0.width
                averageLabelHeight = $0.height
            }
    }

    /// The x of a point's middle in the plot: a bar's middle spans its bucket.
    private func centerX(_ p: TrendPoint, _ proxy: ChartProxy) -> CGFloat? {
        guard let start = proxy.position(forX: p.date) else { return nil }
        guard style == .bar, let next = Calendar.current.date(byAdding: bucket, value: 1, to: p.date),
              let end = proxy.position(forX: next) else { return start }
        return (start + end) / 2
    }

    private func barOpacity(_ p: TrendPoint) -> Double {
        guard let s = selected else { return 1 }
        return s.date == p.date ? 1 : (scheme == .dark ? 0.5 : 0.42)
    }
}

/// The value under the finger or pointer.
struct TrendCallout: View {
    let date: String
    let value: String
    let hue: DataHue
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(date).textFont(.style(.caption2, weight: .medium)).foregroundStyle(DataSurface.secondary(scheme))
            Text(value).textFont(.style(.subheadline, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(DataSurface.primary(scheme))
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DataSurface.inset(scheme)))
    }
}

/// VoiceOver audio graph of a trend.
struct TrendChartDescriptor: AXChartDescriptorRepresentable {
    let title: String
    let points: [TrendPoint]
    let valueText: (Double) -> String
    let dateText: (Date) -> String

    func makeChartDescriptor() -> AXChartDescriptor {
        let values = points.map(\.value)
        let lo = values.min() ?? 0, hi = max(values.max() ?? 1, lo + 1)
        let x = AXCategoricalDataAxisDescriptor(title: "Date", categoryOrder: points.map { dateText($0.date) })
        let fmt = valueText
        let y = AXNumericDataAxisDescriptor(title: title, range: lo...hi, gridlinePositions: []) { fmt($0) }
        let series = AXDataSeriesDescriptor(name: title, isContinuous: true,
                                            dataPoints: points.map { .init(x: dateText($0.date), y: $0.value) })
        let avg = TrendMath.average(points).map { "Average \(valueText($0))." } ?? ""
        return AXChartDescriptor(title: title, summary: avg, xAxis: x, yAxis: y, additionalAxes: [], series: [series])
    }
}

#Preview("TrendChart") {
    let cal = Calendar.current
    let today = cal.startOfDay(for: Date())
    let pts = (0..<14).map { i in
        TrendPoint(date: cal.date(byAdding: .day, value: -13 + i, to: today)!, value: 6000 + Double((i * 1337) % 5000))
    }
    return VStack(spacing: 24) {
        TrendChart(pts, style: .bar, hue: .orange, title: "Steps", goal: 10_000).frame(height: 220)
        TrendChart(pts, style: .line, hue: .red, title: "Heart", zeroBased: false).frame(height: 160)
        TrendChart(pts, style: .bar, hue: .orange, title: "Steps", compact: true).frame(height: 48)
    }
    .padding(20)
}
