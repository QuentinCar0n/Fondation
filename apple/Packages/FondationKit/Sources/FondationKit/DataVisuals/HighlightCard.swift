import SwiftUI

/// A comparison drawn under a highlight: two horizontal bars, the current period in the hue and the
/// usual level in neutral grey, each with its value.
public struct HighlightComparison: Sendable, Equatable {
    public var currentLabel: String
    public var current: Double
    public var currentText: String
    public var usualLabel: String
    public var usual: Double
    public var usualText: String
    public init(currentLabel: String, current: Double, currentText: String, usualLabel: String, usual: Double, usualText: String) {
        self.currentLabel = currentLabel
        self.current = current
        self.currentText = currentText
        self.usualLabel = usualLabel
        self.usual = usual
        self.usualText = usualText
    }

    /// Bar widths as fractions of the longer bar (the longer is 1).
    public var fractions: (current: Double, usual: Double) {
        let m = max(current, usual)
        guard m > 0 else { return (0, 0) }
        return (max(0, current) / m, max(0, usual) / m)
    }
}

/// An insight in one plain sentence ("You slept 40 min more than usual this week."), with a small
/// visual that proves it: a two-bar comparison or a sparkline. Header in the category's hue.
public struct HighlightCard: View {
    public enum Visual: Sendable {
        case none
        case comparison(HighlightComparison)
        case trend([Double], Sparkline.Style)
    }

    let title: String
    let symbol: String
    let hue: DataHue
    let sentence: String
    let visual: Visual
    let action: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    public init(title: String, symbol: String, hue: DataHue, sentence: String, visual: Visual = .none, action: (() -> Void)? = nil) {
        self.title = title
        self.symbol = symbol
        self.hue = hue
        self.sentence = sentence
        self.visual = visual
        self.action = action
    }

    public var body: some View {
        DataCard(title: title, symbol: symbol, hue: hue, content: {
            VStack(alignment: .leading, spacing: 14) {
                Text(sentence)
                    .textFont(DataType.sentence)
                    .foregroundStyle(DataSurface.primary(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                switch visual {
                case .none: EmptyView()
                case .comparison(let c): HighlightBars(comparison: c, hue: hue)
                case .trend(let values, let style):
                    Sparkline(values, style: style, hue: hue).frame(height: 44)
                }
            }
        }, action: action)
    }
}

/// The two bars of a comparison, labels above values, widths in proportion. Fills on appear.
struct HighlightBars: View {
    let comparison: HighlightComparison
    let hue: DataHue
    @State private var appear: Double = 0
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dataStill) private var still
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let shown = DataAppear.shown(appear, reduceMotion: reduceMotion, still: still)
        let f = comparison.fractions
        VStack(alignment: .leading, spacing: 10) {
            bar(comparison.currentLabel, comparison.currentText, f.current * shown, hue.mark(scheme), strong: true)
            bar(comparison.usualLabel, comparison.usualText, f.usual * shown, DataHue.graphite.mark(scheme).opacity(scheme == .dark ? 0.5 : 0.4), strong: false)
        }
        .modifier(DataAppear(amount: $appear, animation: DataMotion.fill, delay: 0.1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(comparison.currentLabel) \(comparison.currentText), \(comparison.usualLabel) \(comparison.usualText)")
    }

    private func bar(_ label: String, _ value: String, _ fraction: Double, _ fill: Color, strong: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            // Accessibility sizes: the label goes under the value so "7 h 28 min" never splits.
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                                                      : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
            layout {
                Text(value).textFont(DataType.smallNumber)
                    .foregroundStyle(strong ? hue.ink(scheme) : DataSurface.primary(scheme))
                Text(label).textFont(DataType.caption).foregroundStyle(DataSurface.secondary(scheme))
            }
            GeometryReader { geo in
                Capsule().fill(fill).frame(width: max(8, geo.size.width * fraction))
            }
            .frame(height: 8)
        }
    }
}

#Preview("HighlightCard") {
    ScrollView {
        VStack(spacing: 12) {
            HighlightCard(title: "Sleep", symbol: "bed.double.fill", hue: .purple,
                          sentence: "You slept 40 min more than usual this week.",
                          visual: .comparison(HighlightComparison(currentLabel: "This week", current: 472, currentText: "7 h 52 min",
                                                                  usualLabel: "Usual", usual: 432, usualText: "7 h 12 min"))) {}
            HighlightCard(title: "Resting Heart Rate", symbol: "heart.fill", hue: .red,
                          sentence: "Your resting heart rate is trending down.",
                          visual: .trend([62, 61, 61, 60, 59, 59, 58], .line))
        }
        .padding(16)
    }
    .background(DataSurface.page(.light))
}
