import SwiftUI

/// The solid card every data screen is built from: a header (icon and title in the category ink,
/// a right-aligned timestamp, a chevron when the card opens something), then the content.
///
/// Solid fill, 0.5 pt hairline, no blur, no shadow. Tappable when `action` is set (the whole card
/// is the target, with a pressed state and, on the Mac, a hover state).
///
/// ```swift
/// DataCard(title: "Steps", symbol: "figure.walk", hue: .orange, timestamp: "9:41") {
///     MetricTile(value: 8412, unit: "steps", delta: DataDelta(current: 8412, usual: 7600))
/// } action: { open(.steps) }
/// ```
public struct DataCard<Content: View>: View {
    let title: String?
    let symbol: String?
    let hue: DataHue
    let timestamp: String?
    let padding: CGFloat
    let action: (() -> Void)?
    let content: Content
    @Environment(\.colorScheme) private var scheme

    public init(title: String? = nil, symbol: String? = nil, hue: DataHue = .graphite, timestamp: String? = nil,
                padding: CGFloat = DataMetrics.cardPadding,
                @ViewBuilder content: () -> Content, action: (() -> Void)? = nil) {
        self.title = title
        self.symbol = symbol
        self.hue = hue
        self.timestamp = timestamp
        self.padding = padding
        self.action = action
        self.content = content()
    }

    public var body: some View {
        if let action {
            Button(action: action) { card(chevron: true) }
                .buttonStyle(DataCardPressStyle())
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
        } else {
            card(chevron: false)
        }
    }

    private func card(chevron: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if title != nil || timestamp != nil || chevron {
                DataCardHeader(title: title, symbol: symbol, hue: hue, timestamp: timestamp, chevron: chevron)
            }
            content
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dataCardSurface(scheme)
        .contentShape(RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous))
    }
}

/// When a card header stacks its timestamp under the title, tested.
public enum DataCardHeaderLayout {
    /// Accessibility sizes always stack (and the title wraps); smaller sizes stack only when the
    /// title and the timestamp do not fit on one line.
    public static func alwaysStacks(_ size: DynamicTypeSize) -> Bool { size.isAccessibilitySize }
}

/// The header row of a card (also usable alone above custom content).
public struct DataCardHeader: View {
    let title: String?
    let symbol: String?
    let hue: DataHue
    let timestamp: String?
    let chevron: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(title: String?, symbol: String? = nil, hue: DataHue = .graphite, timestamp: String? = nil, chevron: Bool = false) {
        self.title = title
        self.symbol = symbol
        self.hue = hue
        self.timestamp = timestamp
        self.chevron = chevron
    }

    public var body: some View {
        // Accessibility sizes: the title wraps and the timestamp moves under it. Below them the
        // timestamp stays on the title's line while both fit whole; when they do not (large text,
        // a long title), it moves under the title, which wraps instead of truncating.
        if DataCardHeaderLayout.alwaysStacks(typeSize) {
            stacked
        } else if timestamp != nil {
            ViewThatFits(in: .horizontal) {
                row(timestamp: timestamp, fixed: true)
                stacked
            }
        } else {
            row(timestamp: nil, fixed: false)
        }
    }

    /// Icon, title, then the trailing timestamp and chevron. `fixed`: the title takes its whole
    /// width (ViewThatFits then knows when the line does not fit).
    private func row(timestamp: String?, fixed: Bool, wraps: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let symbol {
                Image(systemName: symbol)
                    .textFont(DataType.cardTitle)
                    .foregroundStyle(hue.ink(scheme))
                    .accessibilityHidden(true)
            }
            if let title {
                Text(title)
                    .textFont(DataType.cardTitle)
                    .foregroundStyle(hue.ink(scheme))
                    .lineLimit(wraps ? 3 : 1)
                    .fixedSize(horizontal: fixed, vertical: wraps)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 8)
            if let timestamp { stamp(timestamp) }
            if chevron {
                Image(systemName: "chevron.right")
                    .textFont(.style(.footnote, weight: .semibold))
                    .foregroundStyle(DataSurface.tertiary(scheme))
                    .accessibilityHidden(true)
            }
        }
    }

    /// The timestamp under the title, which wraps instead of truncating.
    private var stacked: some View {
        VStack(alignment: .leading, spacing: 2) {
            row(timestamp: nil, fixed: false, wraps: true)
            if let timestamp { stamp(timestamp) }
        }
    }

    private func stamp(_ text: String) -> some View {
        Text(text)
            .textFont(DataType.caption)
            .foregroundStyle(DataSurface.secondary(scheme))
            .lineLimit(1)
    }
}

public extension View {
    /// The card surface alone: solid fill, hairline, continuous corners.
    func dataCardSurface(_ scheme: ColorScheme, radius: CGFloat = DataMetrics.cardRadius) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(shape.fill(DataSurface.card(scheme)))
            .overlay(shape.strokeBorder(DataSurface.hairline(scheme), lineWidth: 0.5))
    }

    /// A well inside a card (stat cells, nested lists).
    func dataInsetSurface(_ scheme: ColorScheme, radius: CGFloat = DataMetrics.insetRadius) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(DataSurface.inset(scheme)))
    }
}

/// Pressed: a slight scale and dim. Hover (Mac): the hairline darkens a little.
public struct DataCardPressStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        DataCardPressBody(configuration: configuration)
    }
}

private struct DataCardPressBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .overlay(
                RoundedRectangle(cornerRadius: DataMetrics.cardRadius, style: .continuous)
                    .fill(DataSurface.primary(scheme).opacity(configuration.isPressed ? 0.06 : hover ? 0.025 : 0))
                    .allowsHitTesting(false)
            )
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(.snappy(duration: 0.14), value: configuration.isPressed)
            .onHover { hover = $0 }
    }
}

#Preview("DataCard") {
    ScrollView {
        VStack(spacing: 12) {
            DataCard(title: "Steps", symbol: "figure.walk", hue: .orange, timestamp: "9:41") {
                MetricTile(value: 8412, unit: "steps", delta: DataDelta(current: 8412, usual: 7650), deltaLabel: "vs usual")
            } action: {}
            DataCard(title: "Resting Heart Rate", symbol: "heart.fill", hue: .red, timestamp: "Yesterday") {
                MetricTile(value: 58, unit: "bpm", delta: DataDelta(current: 58, usual: 61, higherIsBetter: false))
            }
        }
        .padding(16)
    }
    .background(DataSurface.page(.light))
}
