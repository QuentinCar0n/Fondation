import SwiftUI

/// Ring arithmetic, tested: how much of a ring to draw for a value against a goal.
public enum RingMath {
    /// The drawn fraction (0...1) of a ring for `value / goal`. Over the goal, the ring stays full
    /// (the number says by how much); a missing or zero goal draws nothing.
    public static func fraction(_ value: Double, goal: Double) -> Double {
        guard goal > 0, value.isFinite else { return 0 }
        return min(max(value / goal, 0), 1)
    }

    /// Percent of the goal, rounded ("112%" over the goal).
    public static func percent(_ value: Double, goal: Double) -> Int {
        guard goal > 0 else { return 0 }
        return Int((value / goal * 100).rounded())
    }

    /// Stroke width and gap of `count` concentric rings in a gauge of `diameter`.
    public static func layout(diameter: CGFloat, count: Int) -> (stroke: CGFloat, gap: CGFloat) {
        let n = CGFloat(max(count, 1))
        // One ring: a tenth of the diameter. Several: they share 42 % of the radius.
        if count <= 1 { return (max(4, diameter * 0.1), 0) }
        let band = diameter / 2 * 0.42
        let gap = max(2, band * 0.1)
        return (max(4, (band - gap * (n - 1)) / n), gap)
    }
}

/// One ring of a gauge.
public struct RingValue: Identifiable, Sendable {
    public var id: String { label }
    public var label: String
    public var value: Double
    public var goal: Double
    public var hue: DataHue
    public init(label: String, value: Double, goal: Double, hue: DataHue) {
        self.label = label
        self.value = value
        self.goal = goal
        self.hue = hue
    }
    public var fraction: Double { RingMath.fraction(value, goal: goal) }
}

/// A ring gauge: one ring, or up to three concentric rings (outermost first), with any content in
/// the centre. Rings fill on appear (off with Reduce Motion and in stills).
///
/// Not the system's activity rings: the track is always visible, strokes are thinner with a gap,
/// hues come from `DataHue`, and a ring never laps past full.
public struct RingGauge<Center: View>: View {
    let rings: [RingValue]
    let diameter: CGFloat
    let center: Center
    @State private var appear: Double = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dataStill) private var still

    public init(_ rings: [RingValue], diameter: CGFloat = 120, @ViewBuilder center: () -> Center) {
        self.rings = Array(rings.prefix(3))
        self.diameter = diameter
        self.center = center()
    }

    public var body: some View {
        let shown = DataAppear.shown(appear, reduceMotion: reduceMotion, still: still)
        let layout = RingMath.layout(diameter: diameter, count: rings.count)
        ZStack {
            ForEach(Array(rings.enumerated()), id: \.element.id) { i, r in
                let inset = CGFloat(i) * (layout.stroke + layout.gap) + layout.stroke / 2
                RingStroke(fraction: r.fraction * shown, hue: r.hue, stroke: layout.stroke)
                    .padding(inset)
            }
            center
                .padding(CGFloat(rings.count) * (layout.stroke + layout.gap) + 4)
        }
        .frame(width: diameter, height: diameter)
        .modifier(DataAppear(amount: $appear, animation: DataMotion.fill))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rings.map { "\($0.label), \(RingMath.percent($0.value, goal: $0.goal)) percent of goal" }.joined(separator: ". "))
    }
}

public extension RingGauge where Center == EmptyView {
    init(_ rings: [RingValue], diameter: CGFloat = 120) {
        self.init(rings, diameter: diameter) { EmptyView() }
    }
}

/// A single ring with a big number in the centre.
public struct RingGaugeLabeled: View {
    let ring: RingValue
    let diameter: CGFloat
    let text: String
    let caption: String?
    @Environment(\.colorScheme) private var scheme

    public init(_ ring: RingValue, diameter: CGFloat = 96, text: String, caption: String? = nil) {
        self.ring = ring
        self.diameter = diameter
        self.text = text
        self.caption = caption
    }

    public var body: some View {
        RingGauge([ring], diameter: diameter) {
            VStack(spacing: 0) {
                Text(text)
                    .font(.system(size: diameter * 0.24, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(DataSurface.primary(scheme))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                if let caption {
                    Text(caption).font(.system(size: max(10, diameter * 0.1), weight: .semibold))
                        .foregroundStyle(DataSurface.secondary(scheme))
                        .lineLimit(1)
                }
            }
        }
    }
}

struct RingStroke: View {
    var fraction: Double
    let hue: DataHue
    let stroke: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Circle().stroke(hue.track(scheme), lineWidth: stroke)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(AngularGradient(colors: hue.sweep(scheme), center: .center,
                                        startAngle: .degrees(0), endAngle: .degrees(max(1, 360 * fraction))),
                        style: StrokeStyle(lineWidth: stroke, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .opacity(fraction > 0.001 ? 1 : 0)
        }
    }
}

#Preview("RingGauge") {
    HStack(spacing: 24) {
        RingGauge([
            RingValue(label: "Move", value: 520, goal: 600, hue: .orange),
            RingValue(label: "Exercise", value: 24, goal: 30, hue: .mint),
            RingValue(label: "Mindful", value: 6, goal: 10, hue: .teal),
        ], diameter: 132)
        RingGaugeLabeled(RingValue(label: "Sleep", value: 7.2, goal: 8, hue: .purple), text: "90%", caption: "of goal")
    }
    .padding(24)
}
