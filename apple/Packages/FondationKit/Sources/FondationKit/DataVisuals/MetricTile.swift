import SwiftUI

// MARK: - Delta

/// A value against its usual level (a baseline, the previous period). Pure logic, tested.
public struct DataDelta: Equatable, Sendable {
    public enum Direction: Sendable { case up, down, flat }
    public enum Tone: Sendable { case better, worse, neutral }

    public var current: Double
    public var usual: Double
    /// True when up is good (steps), false when down is good (resting heart rate), nil when
    /// neither (weight without a goal). Only the accessibility text and an optional tint use it.
    public var higherIsBetter: Bool?
    /// Changes smaller than this fraction of the usual level read as flat (default 1 %).
    public var flatBand: Double

    public init(current: Double, usual: Double, higherIsBetter: Bool? = true, flatBand: Double = 0.01) {
        self.current = current
        self.usual = usual
        self.higherIsBetter = higherIsBetter
        self.flatBand = flatBand
    }

    public var difference: Double { current - usual }

    /// Percent change, nil when the usual level is zero.
    public var percent: Double? {
        guard abs(usual) > .ulpOfOne else { return nil }
        return difference / abs(usual) * 100
    }

    public var direction: Direction {
        let scale = max(abs(usual), .ulpOfOne)
        if abs(difference) / scale < flatBand { return .flat }
        return difference > 0 ? .up : .down
    }

    public var tone: Tone {
        guard let higherIsBetter, direction != .flat else { return .neutral }
        return (direction == .up) == higherIsBetter ? .better : .worse
    }

    /// "+12%", "-3%", "0%"; one decimal under 10 %.
    public var percentText: String {
        guard let p = percent else { return "" }
        if direction == .flat { return "0%" }
        let r = abs(p) >= 10 ? String(format: "%.0f", abs(p)) : String(format: "%.1f", abs(p)).replacingOccurrences(of: ".0", with: "")
        return (p > 0 ? "+" : "-") + r + "%"
    }

    public var symbol: String {
        switch direction {
        case .up: "arrow.up.right"
        case .down: "arrow.down.right"
        case .flat: "arrow.right"
        }
    }

    /// "12 percent higher than usual" (VoiceOver: words, never a bare sign).
    public func spoken(against label: String = "usual") -> String {
        guard let p = percent else { return "" }
        switch direction {
        case .flat: return "about the same as \(label)"
        case .up: return "\(Int(abs(p).rounded())) percent higher than \(label)"
        case .down: return "\(Int(abs(p).rounded())) percent lower than \(label)"
        }
    }
}

/// A delta as an arrow and a percent, in secondary ink (or the hue's ink when tinted). Colour never
/// carries the meaning alone: the arrow and the sign always say it.
public struct DataDeltaLabel: View {
    let delta: DataDelta
    let label: String?
    let tintHue: DataHue?
    @Environment(\.colorScheme) private var scheme

    public init(_ delta: DataDelta, label: String? = nil, tint: DataHue? = nil) {
        self.delta = delta
        self.label = label
        self.tintHue = tint
    }

    public var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                Image(systemName: delta.symbol).textFont(.style(.caption2, weight: .bold))
                Text(delta.direction == .flat ? "Same as" : delta.percentText)
            }
            .textFont(DataType.captionStrong)
            .foregroundStyle(tintHue?.ink(scheme) ?? DataSurface.secondary(scheme))
            if delta.direction == .flat {
                // "0% vs usual" reads like missing data: say it.
                Text(label.map { $0.replacingOccurrences(of: "vs ", with: "") } ?? "usual")
                    .textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
            } else if let label {
                Text(label).textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(delta.spoken(against: label?.replacingOccurrences(of: "vs ", with: "") ?? "usual"))
    }
}

// MARK: - Counting number

/// One run of a formatted value: a number and its unit ("7" "h", "32" "min").
public struct DataValuePart: Hashable, Sendable {
    public var number: String
    public var unit: String?
    public init(_ number: String, _ unit: String? = nil) {
        self.number = number
        self.unit = unit
    }
}

/// Formats for common values.
public enum DataValueFormat {
    /// "8,412" + unit.
    public static func integer(unit: String?) -> @Sendable (Double) -> [DataValuePart] {
        { v in [DataValuePart(v.formatted(.number.precision(.fractionLength(0))), unit)] }
    }

    /// "81.4" + unit.
    public static func decimal(_ digits: Int, unit: String?) -> @Sendable (Double) -> [DataValuePart] {
        { v in [DataValuePart(v.formatted(.number.precision(.fractionLength(digits))), unit)] }
    }

    /// Minutes as "7 h 32 min" (or "45 min" under an hour).
    public static let minutes: @Sendable (Double) -> [DataValuePart] = { v in
        let m = Int(v.rounded())
        return m >= 60 ? [DataValuePart("\(m / 60)", "h"), DataValuePart("\(m % 60)", "min")] : [DataValuePart("\(m)", "min")]
    }

    /// The parts as plain text ("7 h 32 min"), for VoiceOver.
    public static func spoken(_ parts: [DataValuePart]) -> String {
        parts.map { [$0.number, $0.unit].compactMap { $0 }.joined(separator: " ") }.joined(separator: " ")
    }
}

/// A number that counts up from zero on appear (off with Reduce Motion and in stills) and
/// interpolates when its value changes inside an animation.
public struct DataCountingValue: View {
    let value: Double
    let format: @Sendable (Double) -> [DataValuePart]
    let numberFont: TextFont
    let unitFont: TextFont
    let color: Color?
    @State private var appear: Double = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dataStill) private var still

    public init(_ value: Double, format: @escaping @Sendable (Double) -> [DataValuePart],
                numberFont: TextFont = DataType.number, unitFont: TextFont = DataType.unit, color: Color? = nil) {
        self.value = value
        self.format = format
        self.numberFont = numberFont
        self.unitFont = unitFont
        self.color = color
    }

    public var body: some View {
        let shown = DataAppear.shown(appear, reduceMotion: reduceMotion, still: still)
        DataCountingText(value: value * shown, format: format, numberFont: numberFont, unitFont: unitFont,
                         numberColor: color ?? DataSurface.primary(scheme), unitColor: DataSurface.secondary(scheme))
            .modifier(DataAppear(amount: $appear, animation: DataMotion.count))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(DataValueFormat.spoken(format(value)))
    }
}

private struct DataCountingText: View, @preconcurrency Animatable {
    var value: Double
    let format: @Sendable (Double) -> [DataValuePart]
    let numberFont: TextFont
    let unitFont: TextFont
    let numberColor: Color
    let unitColor: Color

    var animatableData: Double {
        get { value }
        set { value = newValue }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            ForEach(Array(format(value).enumerated()), id: \.offset) { i, p in
                Text(p.number).textFont(numberFont).foregroundStyle(numberColor)
                if let u = p.unit {
                    Text(u).textFont(unitFont).foregroundStyle(unitColor)
                        .padding(.trailing, i < format(value).count - 1 ? 3 : 0)
                }
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
}

// MARK: - Tile

/// A metric at a glance: optional label, a big rounded number with its unit, and the change
/// against the usual level.
public struct MetricTile: View {
    public enum Size: Sendable { case hero, regular, compact }

    let label: String?
    let value: Double?
    let format: @Sendable (Double) -> [DataValuePart]
    let delta: DataDelta?
    let deltaLabel: String?
    let caption: String?
    let size: Size
    let emptyText: String
    @Environment(\.colorScheme) private var scheme

    /// - Parameters:
    ///   - value: nil shows `emptyText`.
    ///   - caption: a line under the value when there is no delta ("Latest, 7:02").
    public init(label: String? = nil, value: Double?, unit: String? = nil, decimals: Int = 0,
                delta: DataDelta? = nil, deltaLabel: String? = nil, caption: String? = nil,
                size: Size = .regular, emptyText: String = "No data") {
        self.init(label: label, value: value,
                  format: decimals == 0 ? DataValueFormat.integer(unit: unit) : DataValueFormat.decimal(decimals, unit: unit),
                  delta: delta, deltaLabel: deltaLabel, caption: caption, size: size, emptyText: emptyText)
    }

    public init(label: String? = nil, value: Double?, format: @escaping @Sendable (Double) -> [DataValuePart],
                delta: DataDelta? = nil, deltaLabel: String? = nil, caption: String? = nil,
                size: Size = .regular, emptyText: String = "No data") {
        self.label = label
        self.value = value
        self.format = format
        self.delta = delta
        self.deltaLabel = deltaLabel
        self.caption = caption
        self.size = size
        self.emptyText = emptyText
    }

    private var numberFont: TextFont {
        switch size {
        case .hero: DataType.hero
        case .regular: DataType.number
        case .compact: DataType.smallNumber
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: size == .compact ? 2 : 4) {
            if let label {
                Text(label).textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme)).lineLimit(1)
            }
            if let value {
                DataCountingValue(value, format: format, numberFont: numberFont,
                                  unitFont: size == .compact ? DataType.caption : DataType.unit)
            } else {
                Text(emptyText).textFont(size == .compact ? DataType.caption : DataType.body)
                    .foregroundStyle(DataSurface.secondary(scheme))
            }
            if let delta, value != nil {
                DataDeltaLabel(delta, label: deltaLabel)
            } else if let caption {
                Text(caption).textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme)).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

#Preview("MetricTile") {
    VStack(alignment: .leading, spacing: 20) {
        MetricTile(label: "Today", value: 8412, unit: "steps", delta: DataDelta(current: 8412, usual: 7650), deltaLabel: "vs usual", size: .hero)
        MetricTile(value: 452, format: DataValueFormat.minutes, delta: DataDelta(current: 452, usual: 412), deltaLabel: "vs usual")
        MetricTile(label: "Weight", value: 78.4, unit: "kg", decimals: 1, caption: "Latest, 7:02", size: .compact)
        MetricTile(label: "HRV", value: nil, unit: "ms")
    }
    .padding(20)
}
