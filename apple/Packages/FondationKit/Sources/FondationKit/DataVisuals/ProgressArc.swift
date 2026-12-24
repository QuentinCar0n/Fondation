import SwiftUI

/// An open dial (a 270 degree arc, gap at the bottom) for a score or a share of a budget: a
/// recovery-style score, a bot's monthly budget used. Optional threshold ticks. Fills on appear.
public struct ProgressArc<Center: View>: View {
    let fraction: Double
    let hue: DataHue
    let lineWidth: CGFloat
    let ticks: [Double]
    let label: String
    let center: Center
    @State private var appear: Double = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dataStill) private var still

    /// The arc's sweep, in degrees.
    static var sweep: Double { 270 }

    /// - Parameters:
    ///   - fraction: 0...1 (clamped).
    ///   - ticks: positions (0...1) of thresholds drawn as small marks across the track.
    ///   - label: VoiceOver name ("Budget used").
    public init(fraction: Double, hue: DataHue, lineWidth: CGFloat = 10, ticks: [Double] = [], label: String,
                @ViewBuilder center: () -> Center) {
        self.fraction = min(max(fraction.isFinite ? fraction : 0, 0), 1)
        self.hue = hue
        self.lineWidth = lineWidth
        self.ticks = ticks
        self.label = label
        self.center = center()
    }

    public var body: some View {
        let shown = DataAppear.shown(appear, reduceMotion: reduceMotion, still: still)
        ZStack {
            ArcShape(from: 0, to: 1)
                .stroke(hue.track(scheme), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            ArcShape(from: 0, to: fraction * shown)
                .stroke(AngularGradient(colors: hue.sweep(scheme), center: .center,
                                        startAngle: .degrees(135), endAngle: .degrees(135 + Self.sweep)),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .opacity(fraction > 0.001 ? 1 : 0)
            ForEach(ticks, id: \.self) { t in
                ArcTick(at: t, length: lineWidth + 4)
                    .stroke(DataSurface.card(scheme), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
            center.padding(lineWidth + 6)
        }
        .padding(lineWidth / 2)
        .modifier(DataAppear(amount: $appear, animation: DataMotion.fill))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
    }
}

public extension ProgressArc where Center == EmptyView {
    init(fraction: Double, hue: DataHue, lineWidth: CGFloat = 10, ticks: [Double] = [], label: String) {
        self.init(fraction: fraction, hue: hue, lineWidth: lineWidth, ticks: ticks, label: label) { EmptyView() }
    }
}

/// Part of the 270 degree dial, from `from` to `to` (0...1 of the sweep), starting bottom left.
struct ArcShape: Shape {
    var from: Double
    var to: Double

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(from, to) }
        set { from = newValue.first; to = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let r = min(rect.width, rect.height) / 2
        let c = CGPoint(x: rect.midX, y: rect.midY)
        var p = Path()
        guard to > from else { return p }
        p.addArc(center: c, radius: r, startAngle: .degrees(135 + 270 * from), endAngle: .degrees(135 + 270 * to), clockwise: false)
        return p
    }
}

/// A short radial mark across the track at `at` (0...1 of the sweep).
struct ArcTick: Shape {
    let at: Double
    let length: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = min(rect.width, rect.height) / 2
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let a = Angle.degrees(135 + 270 * min(max(at, 0), 1)).radians
        var p = Path()
        p.move(to: CGPoint(x: c.x + cos(a) * (r - length / 2), y: c.y + sin(a) * (r - length / 2)))
        p.addLine(to: CGPoint(x: c.x + cos(a) * (r + length / 2), y: c.y + sin(a) * (r + length / 2)))
        return p
    }
}

#Preview("ProgressArc") {
    HStack(spacing: 24) {
        ProgressArc(fraction: 0.72, hue: .mint, ticks: [0.33, 0.66], label: "Recovery") {
            VStack(spacing: 0) {
                Text("72").textFont(DataType.number)
                Text("Recovery").textFont(DataType.caption).foregroundStyle(.secondary)
            }
        }
        .frame(width: 120, height: 120)
        ProgressArc(fraction: 0.4, hue: .accent, label: "Budget used")
            .frame(width: 80, height: 80)
    }
    .padding(24)
}
