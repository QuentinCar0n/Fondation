import SwiftUI

// Live data nodes of the declarative UI (`tabs`, `section`, `stacked_bars`, `meter_list` and the
// ring gauge), drawn with the data visual language (DataVisuals/). A colour is a role on the wire;
// `UINodeTone.hue` is the only place that turns it into one.

extension UINodeTone {
    var hue: DataHue {
        switch self {
        case .primary: .accent
        case .secondary: .graphite
        case .warning: .orange
        case .critical: .red
        }
    }
}

// MARK: - Tabs

enum DeclarativeTabChoice {
    /// The tab to show: the chosen one while the extension still sends it, else the first.
    static func resolve(_ chosen: String?, in tabs: [UINodeTab]) -> String? {
        tabs.contains { $0.id == chosen } ? chosen : tabs.first?.id
    }
}

/// Tabs whose choice stays with the app: a refresh changes the content, not the open tab.
struct DeclarativeTabs<Content: View>: View {
    let tabs: [UINodeTab]
    @ViewBuilder let content: (UINode) -> Content
    @State private var chosen: String?

    var body: some View {
        let id = DeclarativeTabChoice.resolve(chosen, in: tabs)
        VStack(alignment: .leading, spacing: DataMetrics.gridSpacing) {
            if tabs.count > 1 {
                // A tab name is never cut: with large text or many tabs, the row scrolls.
                ViewThatFits(in: .horizontal) {
                    bar(id)
                    ScrollView(.horizontal) { bar(id).fixedSize() }.scrollIndicators(.hidden)
                }
            }
            if let tab = tabs.first(where: { $0.id == id }) {
                content(tab.child).id(tab.id)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.declarative.tabs")
    }

    private func bar(_ selection: String?) -> some View {
        BotSegmentedTabs(tabs.map { BotSegment(id: $0.id, title: $0.title, identifier: "fd.declarative.tab.\($0.id)") },
                         selection: selection) { chosen = $0 }
    }
}

// MARK: - Section

/// A titled card; `trailing` is its main value, on the title's line while both fit.
struct DeclarativeSection<Content: View>: View {
    let title: String
    let trailing: String?
    @ViewBuilder let content: Content
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        DataCard {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    name.fixedSize()
                    Spacer(minLength: 8)
                    value.fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) { name; value }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(trailing ?? "")
            .accessibilityAddTraits(.isHeader)
            content
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.declarative.section")
    }

    private var name: some View {
        Text(title).textFont(DataType.cardTitle).foregroundStyle(DataSurface.secondary(scheme))
    }

    @ViewBuilder private var value: some View {
        if let trailing { Text(trailing).textFont(DataType.smallNumber).foregroundStyle(DataSurface.primary(scheme)) }
    }
}

// MARK: - Bars

enum BarsLayout {
    /// The layers of one bar as fractions of the scale, from the bottom up. A negative or non-finite
    /// value counts as 0, and nothing goes past the top.
    static func stack(_ bar: [Double], max: Double) -> [ClosedRange<Double>] {
        guard max > 0, max.isFinite else { return bar.map { _ in 0...0 } }
        var base = 0.0
        return bar.map { v in
            let top = Swift.min(1, base + (v.isFinite ? Swift.max(0, v) : 0) / max)
            defer { base = top }
            return base...top
        }
    }

    /// Top of the scale: the extension's, else the highest bar.
    static func top(_ b: UINodeBars) -> Double {
        if let max = b.max, max.isFinite, max > 0 { return max }
        return b.bars.map { $0.filter(\.isFinite).reduce(0) { $0 + Swift.max(0, $1) } }.max() ?? 0
    }
}

/// Stacked bars, oldest on the left. One `Canvas`: a refresh redraws it without any animation. An
/// empty bar is a missing measure and leaves a gap.
struct DeclarativeBars: View {
    let bars: UINodeBars
    @ScaledMetric(relativeTo: .footnote) private var dot: CGFloat = 7
    @Environment(\.colorScheme) private var scheme

    /// Bars over time (`period`) are taller than a row of items such as the cores.
    private var height: CGFloat { bars.period == nil ? 56 : 104 }
    private static let widest: CGFloat = 22

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let max = bars.maxLabel {
                Text(max).frame(maxWidth: .infinity, alignment: .trailing)
            }
            Canvas { ctx, size in draw(ctx, size) }
                .frame(height: height)
                .overlay(alignment: .top) { line }
                .overlay(alignment: .bottom) { line }
            if bars.period != nil || !named.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { period; Spacer(minLength: 0); legend }
                    VStack(alignment: .leading, spacing: 4) { period; legend }
                }
            }
        }
        .textFont(DataType.caption)
        .foregroundStyle(DataSurface.secondary(scheme))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(["Chart", bars.period].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(bars.summary ?? "")
        .accessibilityIdentifier("fd.declarative.bars")
    }

    private var line: some View { Rectangle().fill(DataSurface.grid(scheme)).frame(height: 0.5) }

    @ViewBuilder private var period: some View {
        if let p = bars.period { Text(p).fixedSize() }
    }

    /// The legend: layers without a name are not in it (a chart above on the page already has it).
    private var named: [UINodeBarSeries] { bars.series.count > 1 ? bars.series.filter { !$0.name.isEmpty } : [] }

    @ViewBuilder private var legend: some View {
        if !named.isEmpty {
            HStack(spacing: 12) {
                ForEach(Array(named.enumerated()), id: \.offset) { _, s in
                    HStack(spacing: 5) {
                        Circle().fill(s.tone.hue.mark(scheme)).frame(width: dot, height: dot)
                        Text(s.name).fixedSize()
                    }
                }
            }
        }
    }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        guard !bars.bars.isEmpty else { return }
        let top = BarsLayout.top(bars)
        // Few bars (one per core) keep a bar's width and spread over the whole line.
        let slot = size.width / CGFloat(bars.bars.count)
        let width = min(slot - min(slot * 0.25, 3), Self.widest)
        let colors = bars.series.map { $0.tone.hue.mark(scheme) }
        for (i, bar) in bars.bars.enumerated() {
            for (layer, part) in BarsLayout.stack(bar, max: top).enumerated() where part.upperBound > part.lowerBound {
                let y = size.height * (1 - part.upperBound)
                let rect = CGRect(x: (CGFloat(i) + 0.5) * slot - width / 2, y: y, width: width,
                                  height: size.height * (part.upperBound - part.lowerBound))
                ctx.fill(Path(roundedRect: rect, cornerRadius: min(1.5, rect.width / 4)),
                         with: .color(layer < colors.count ? colors[layer] : UINodeTone.primary.hue.mark(scheme)))
            }
        }
    }
}

// MARK: - Meter list

/// Rows of a label and a value, with a thin bar under the ones that are part of a whole.
struct DeclarativeMeters: View {
    let rows: [UINodeMeterRow]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in row(r) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.declarative.meters")
    }

    private func label(_ r: UINodeMeterRow) -> Text { Text(r.label).foregroundStyle(DataSurface.primary(scheme)) }
    private func value(_ r: UINodeMeterRow) -> Text { Text(r.value).monospacedDigit().foregroundStyle(DataSurface.secondary(scheme)) }

    private func row(_ r: UINodeMeterRow) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Group {
                if typeSize.isAccessibilitySize {
                    // Very large text: a long value goes under its label, and wraps.
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            label(r).fixedSize()
                            Spacer(minLength: 0)
                            value(r).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 2) { label(r); value(r) }
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        label(r).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        value(r).fixedSize()
                    }
                }
            }
            .font(.system(.subheadline))
            if let f = r.fraction, f.isFinite {
                GeometryReader { g in
                    Capsule().fill(r.tone.hue.track(scheme))
                    Capsule().fill(r.tone.hue.mark(scheme)).frame(width: g.size.width * min(max(f, 0), 1))
                }
                .frame(height: 4)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(r.label)
        .accessibilityValue(r.value)
    }
}

// MARK: - Ring

struct DeclarativeRing: View {
    let gauge: UINodeGauge

    var body: some View {
        RingGaugeLabeled(RingValue(label: gauge.label, value: gauge.value - gauge.min, goal: gauge.max - gauge.min, hue: gauge.tone.hue),
                         diameter: 84, text: gauge.valueLabel ?? "")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(gauge.label)
            .accessibilityValue(gauge.valueLabel ?? "")
            .accessibilityIdentifier("fd.declarative.gauge")
    }
}
