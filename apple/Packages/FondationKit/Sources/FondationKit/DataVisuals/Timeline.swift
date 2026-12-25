import SwiftUI

// MARK: - Timeline row

/// Time column of a timeline row, tested. Under a 12 hour clock "12:31 AM" needs more room than
/// "23:00": the column widens instead of wrapping the time onto two lines.
public enum TimelineRowMetrics {
    /// Base width (before Dynamic Type scaling) for a 24 hour clock.
    public static let narrowTimeWidth: CGFloat = 52
    /// Base width for a 12 hour clock ("12:31 AM").
    public static let wideTimeWidth: CGFloat = 70

    /// True when the locale's clock shows AM and PM.
    public static func usesTwelveHourClock(_ locale: Locale = .autoupdatingCurrent) -> Bool {
        (DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale) ?? "").contains("a")
    }

    public static func timeWidth(twelveHour: Bool) -> CGFloat { twelveHour ? wideTimeWidth : narrowTimeWidth }

    /// The wide column: a 12 hour locale, or a time that carries letters ("2:05 PM" from a
    /// formatter that does not follow the locale).
    public static func needsWideColumn(time: String, locale: Locale = .autoupdatingCurrent) -> Bool {
        usesTwelveHourClock(locale) || time.contains(where: \.isLetter)
    }
}

/// One event of a vertical timeline: a time on the left (tabular), a dot on a rail in the event's
/// hue, a title and detail, an optional trailing value. Stack rows with `isFirst` / `isLast` so
/// the rail joins between them.
public struct TimelineRow<Trailing: View>: View {
    let time: String
    let title: String
    let detail: String?
    let hue: DataHue
    let symbol: String?
    let isFirst: Bool
    let isLast: Bool
    let trailing: Trailing
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .footnote) private var narrowWidth: CGFloat = TimelineRowMetrics.narrowTimeWidth
    @ScaledMetric(relativeTo: .footnote) private var wideWidth: CGFloat = TimelineRowMetrics.wideTimeWidth
    private var timeWidth: CGFloat { TimelineRowMetrics.needsWideColumn(time: time, locale: locale) ? wideWidth : narrowWidth }

    public init(time: String, title: String, detail: String? = nil, hue: DataHue, symbol: String? = nil,
                isFirst: Bool = false, isLast: Bool = false, @ViewBuilder trailing: () -> Trailing) {
        self.time = time
        self.title = title
        self.detail = detail
        self.hue = hue
        self.symbol = symbol
        self.isFirst = isFirst
        self.isLast = isLast
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(time)
                .textFont(DataType.caption)
                .foregroundStyle(DataSurface.secondary(scheme))
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: timeWidth, alignment: .trailing)
                .padding(.top, 2)
            rail
            VStack(alignment: .leading, spacing: 2) {
                Text(title).textFont(.style(.subheadline, weight: .semibold)).foregroundStyle(DataSurface.primary(scheme))
                if let detail {
                    Text(detail).textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, isLast ? 0 : 16)
            Spacer(minLength: 8)
            trailing
        }
        // The rail line stretches to the row's height; without this a row in a taller container
        // grows with it and the rows drift apart.
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private var rail: some View {
        VStack(spacing: 0) {
            Rectangle().fill(isFirst ? .clear : DataSurface.separator(scheme)).frame(width: 2, height: 4)
            ZStack {
                Circle().fill(hue.wash(scheme)).frame(width: symbol == nil ? 14 : 22, height: symbol == nil ? 14 : 22)
                if let symbol {
                    Image(systemName: symbol).glyphFont(10, weight: .bold).foregroundStyle(hue.ink(scheme))
                } else {
                    Circle().fill(hue.mark(scheme)).frame(width: 8, height: 8)
                }
            }
            Rectangle().fill(isLast ? .clear : DataSurface.separator(scheme)).frame(width: 2).frame(maxHeight: .infinity)
        }
        .frame(width: 22)
        .accessibilityHidden(true)
    }
}

public extension TimelineRow where Trailing == EmptyView {
    init(time: String, title: String, detail: String? = nil, hue: DataHue, symbol: String? = nil,
         isFirst: Bool = false, isLast: Bool = false) {
        self.init(time: time, title: title, detail: detail, hue: hue, symbol: symbol, isFirst: isFirst, isLast: isLast) { EmptyView() }
    }
}

// MARK: - Day timeline

/// A span of a day (a night's sleep stage, a bot run).
public struct DaySpan: Identifiable, Sendable, Equatable {
    public var id: String
    public var start: Date
    public var end: Date
    public var hue: DataHue
    /// The lane (row) for stacked kinds, 0 at the top.
    public var lane: Int
    public var label: String
    public init(id: String = UUID().uuidString, start: Date, end: Date, hue: DataHue, lane: Int = 0, label: String) {
        self.id = id
        self.start = start
        self.end = end
        self.hue = hue
        self.lane = lane
        self.label = label
    }
}

/// Day timeline geometry, tested.
public enum DayTimelineMath {
    /// The span's left edge and width as fractions of the window, clamped to it. nil when the span
    /// is entirely outside the window or empty.
    public static func frame(_ span: DaySpan, from: Date, to: Date) -> (x: Double, width: Double)? {
        let total = to.timeIntervalSince(from)
        guard total > 0 else { return nil }
        let s = max(span.start, from), e = min(span.end, to)
        guard e > s else { return nil }
        return (s.timeIntervalSince(from) / total, e.timeIntervalSince(s) / total)
    }

    /// Hour marks inside the window, every `step` hours, on the hour.
    public static func ticks(from: Date, to: Date, step: Int, calendar: Calendar = .current) -> [Date] {
        guard step > 0, to > from else { return [] }
        var c = calendar.dateComponents([.year, .month, .day, .hour], from: from)
        c.minute = 0
        guard var t = calendar.date(from: c) else { return [] }
        if t < from { t = calendar.date(byAdding: .hour, value: 1, to: t) ?? to }
        var out: [Date] = []
        while t <= to {
            if calendar.component(.hour, from: t) % step == 0 { out.append(t) }
            guard let n = calendar.date(byAdding: .hour, value: 1, to: t) else { break }
            t = n
        }
        return out
    }
}

/// A horizontal band of a time window (a night, a day) with spans in lanes and hour ticks below:
/// sleep stages, a bot's runs today. Each span is a rounded bar in its hue.
public struct DayTimeline: View {
    let spans: [DaySpan]
    let from: Date
    let to: Date
    let lanes: [String]
    let tickStep: Int
    let laneHeight: CGFloat
    @Environment(\.colorScheme) private var scheme

    /// - Parameters:
    ///   - lanes: lane names, top first (shown on the left when there is more than one).
    ///   - tickStep: hours between labelled ticks.
    public init(_ spans: [DaySpan], from: Date, to: Date, lanes: [String] = [], tickStep: Int = 3, laneHeight: CGFloat = 14) {
        self.spans = spans
        self.from = from
        self.to = to
        self.lanes = lanes
        self.tickStep = tickStep
        self.laneHeight = laneHeight
    }

    private var laneCount: Int { max(lanes.count, (spans.map(\.lane).max() ?? 0) + 1) }

    public var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if lanes.count > 1 {
                VStack(alignment: .trailing, spacing: 4) {
                    ForEach(lanes, id: \.self) { l in
                        Text(l).textFont(.style(.caption2, weight: .medium)).foregroundStyle(DataSurface.secondary(scheme))
                            .frame(height: laneHeight)
                    }
                }
            }
            VStack(spacing: 6) {
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        ForEach(0..<laneCount, id: \.self) { lane in
                            RoundedRectangle(cornerRadius: laneHeight / 3)
                                .fill(DataSurface.inset(scheme))
                                .frame(height: laneHeight)
                                .offset(y: CGFloat(lane) * (laneHeight + 4))
                        }
                        ForEach(spans) { s in
                            if let f = DayTimelineMath.frame(s, from: from, to: to) {
                                RoundedRectangle(cornerRadius: laneHeight / 3)
                                    .fill(s.hue.mark(scheme))
                                    .frame(width: max(2, geo.size.width * f.width), height: laneHeight)
                                    .offset(x: geo.size.width * f.x, y: CGFloat(s.lane) * (laneHeight + 4))
                            }
                        }
                    }
                }
                .frame(height: CGFloat(laneCount) * (laneHeight + 4) - 4)
                GeometryReader { geo in
                    ForEach(DayTimelineMath.ticks(from: from, to: to, step: tickStep), id: \.self) { t in
                        let x = geo.size.width * t.timeIntervalSince(from) / to.timeIntervalSince(from)
                        Text(t.formatted(.dateTime.hour()))
                            .textFont(.style(.caption2).monospacedDigit())
                            .foregroundStyle(DataSurface.secondary(scheme))
                            .fixedSize()
                            .position(x: min(max(x, 12), geo.size.width - 12), y: 6)
                    }
                }
                .frame(height: 14)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spans.map { "\($0.label), \($0.start.formatted(date: .omitted, time: .shortened)) to \($0.end.formatted(date: .omitted, time: .shortened))" }
            .joined(separator: ". "))
    }
}

#Preview("Timeline") {
    let cal = Calendar.current
    let night = cal.date(bySettingHour: 23, minute: 0, second: 0, of: Date())!
    func at(_ m: Int) -> Date { night.addingTimeInterval(Double(m) * 60) }
    return VStack(alignment: .leading, spacing: 24) {
        VStack(alignment: .leading, spacing: 0) {
            TimelineRow(time: "9:02", title: "Morning brief sent", detail: "3 items, 1 needs you", hue: .accent, isFirst: true)
            TimelineRow(time: "11:40", title: "Watched the deploy", hue: .mint, symbol: "checkmark")
            TimelineRow(time: "14:15", title: "Run failed", detail: "Timeout after 2 min", hue: .red, symbol: "xmark", isLast: true)
        }
        DayTimeline([
            DaySpan(start: at(10), end: at(70), hue: .teal, lane: 1, label: "Core"),
            DaySpan(start: at(70), end: at(130), hue: .purple, lane: 2, label: "Deep"),
            DaySpan(start: at(130), end: at(200), hue: .blue, lane: 0, label: "REM"),
        ], from: night, to: at(480), lanes: ["REM", "Core", "Deep"])
    }
    .padding(20)
}
