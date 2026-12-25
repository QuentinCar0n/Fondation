import SwiftUI

/// A segmented picker whose text follows the person's text size:
///
///     FSegmentedPicker("Visibility", selection: $isPublic) {
///         Text("Private").tag(false)
///         Text("Public").tag(true)
///     }
///
/// iPhone and iPad: the system's control. The Mac: drawn in SwiftUI with the look of the native one,
/// because the native one keeps its text at 13 points and is an AppKit control: dozens of them in one
/// long page made every scrolled frame slow (design/perf/settings-scroll-2026-12-20.md). Same size and
/// widths, selected segment in the tint (gray when the window is not key), separators, press, keyboard
/// focus ring and arrow keys (Full Keyboard Access), and a tab group for VoiceOver.
public struct FSegmentedPicker<Value: Hashable, Options: View>: View {
    private let title: Text
    @Binding private var selection: Value
    private let width: CGFloat?
    private let showsTitle: Bool
    private let symbols: Bool
    private let options: Options
    private var points = TextPoints()

    /// `width`: width on the Mac at the default text size, nil for the width of the segments.
    /// `showsTitle`: the title is drawn before the segments on the Mac. VoiceOver always reads it.
    /// `symbols`: the options are symbols, in narrower segments.
    public init(_ title: LocalizedStringKey, selection: Binding<Value>, width: CGFloat? = nil, showsTitle: Bool = false,
                symbols: Bool = false, @ViewBuilder options: () -> Options) {
        self.init(title: Text(title), selection: selection, width: width, showsTitle: showsTitle, symbols: symbols, options: options)
    }

    @_disfavoredOverload
    public init(_ title: String, selection: Binding<Value>, @ViewBuilder options: () -> Options) {
        self.init(title: Text(title), selection: selection, width: nil, showsTitle: false, symbols: false, options: options)
    }

    private init(title: Text, selection: Binding<Value>, width: CGFloat?, showsTitle: Bool, symbols: Bool, options: () -> Options) {
        self.title = title
        _selection = selection
        self.width = width
        self.showsTitle = showsTitle
        self.symbols = symbols
        self.options = options()
    }

    public var body: some View {
        #if os(macOS)
        HStack(spacing: 8) {
            if showsTitle { title.textFont(13).accessibilityHidden(true) }
            Group(subviews: options) { views in
                MacSegments(title: title, selection: $selection, views: views, padding: symbols ? 5 : 12)
            }
            .frame(width: width.map { points($0) })
        }
        #else
        Picker(selection: $selection) { options } label: { title }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel(title)
        #endif
    }
}

/// Widths of the segments, as the native control takes them: all as wide as the widest one, or each
/// one its own width when that does not fit. Never stretched.
enum SegmentWidths {
    static func fit(_ ideal: [CGFloat], in available: CGFloat?) -> [CGFloat] {
        let widest = ideal.max() ?? 0
        guard let available, widest * CGFloat(ideal.count) > available + 0.5 else { return ideal.map { _ in widest } }
        return ideal
    }

    /// The option next to `value`, in the direction of an arrow key. Nil at the end.
    static func neighbour<Value: Equatable>(of value: Value, in values: [Value], step: Int) -> Value? {
        guard let i = values.firstIndex(of: value), values.indices.contains(i + step) else { return nil }
        return values[i + step]
    }
}

#if os(macOS)
private struct MacSegments<Value: Hashable>: View {
    let title: Text
    @Binding var selection: Value
    let views: SubviewsCollection
    let padding: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlActiveState) private var activeState
    @FocusState private var focused: Bool

    private var key: Bool { activeState == .key || activeState == .active }
    private var values: [Value?] { views.map { $0.containerValues.tag(for: Value.self) } }

    var body: some View {
        let values = values
        SegmentsLayout {
            ForEach(Array(views.enumerated()), id: \.element.id) { i, view in
                let selected = values[i] == selection
                Button { if let v = values[i] { selection = v } } label: { segment(view, selected: selected) }
                    .buttonStyle(SegmentButtonStyle(selected: selected, key: key, scheme: scheme))
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                    .overlay(alignment: .leading) {
                        // Thin line between two segments, hidden next to the selected one (as natively).
                        if i > 0, !selected, values[i - 1] != selection {
                            Rectangle().fill(SegmentMetrics.separator(scheme))
                                .frame(width: 1, height: SegmentMetrics.separatorHeight)
                                .offset(x: -0.5)
                                .accessibilityHidden(true)
                        }
                    }
            }
        }
        .background(SegmentMetrics.shape.fill(SegmentMetrics.track(scheme)))
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: SegmentMetrics.radius + SegmentMetrics.ringOutset, style: .continuous)
                    .inset(by: -SegmentMetrics.ringOutset)
                    .stroke(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: SegmentMetrics.ringWidth)
            }
        }
        .opacity(enabled ? 1 : 0.5)
        .focusable(NSApplication.shared.isFullKeyboardAccessEnabled)
        .focusEffectDisabled()
        .focused($focused)
        .onMoveCommand { dir in
            let step = dir == .left ? -1 : dir == .right ? 1 : 0
            if step != 0, let next = SegmentWidths.neighbour(of: selection, in: values.compactMap { $0 }, step: step) { selection = next }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
        .accessibilityLabel(title)
    }

    private func segment(_ view: Subview, selected: Bool) -> some View {
        view
            .foregroundStyle(selected && key ? Color.white : SegmentMetrics.text(scheme))
            .textFont(SegmentMetrics.fontSize)
            .lineLimit(1)
            .padding(.horizontal, padding)
            .frame(maxWidth: .infinity)
            .frame(height: SegmentMetrics.height)
            .contentShape(Rectangle())
    }
}

private struct SegmentsLayout: Layout {
    private func widths(_ subviews: Subviews, in available: CGFloat?) -> [CGFloat] {
        SegmentWidths.fit(subviews.map { $0.sizeThatFits(.unspecified).width }, in: available)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: widths(subviews, in: proposal.width).reduce(0, +), height: SegmentMetrics.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (view, width) in zip(subviews, widths(subviews, in: bounds.width)) {
            view.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}

/// Sizes and colors read off the native control (regular size, macOS 26).
private enum SegmentMetrics {
    static let height: CGFloat = 24
    static let radius: CGFloat = 5.5
    static let fontSize: CGFloat = 13
    static let separatorHeight: CGFloat = 14
    static let ringOutset: CGFloat = 1
    static let ringWidth: CGFloat = 3
    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }
    static func track(_ s: ColorScheme) -> Color { s == .dark ? Color.white.opacity(0.075) : Color.black.opacity(0.077) }
    /// Selected segment when the window is not key, and a pressed segment.
    static func selectedInactive(_ s: ColorScheme) -> Color { s == .dark ? Color.white.opacity(0.128) : Color.black.opacity(0.123) }
    static func hover(_ s: ColorScheme) -> Color { s == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.035) }
    static func separator(_ s: ColorScheme) -> Color { s == .dark ? Color.white.opacity(0.26) : Color.black.opacity(0.237) }
    static func text(_ s: ColorScheme) -> Color { s == .dark ? Color.white.opacity(0.85) : Color.black.opacity(0.85) }
}

/// Fill of one segment: tint when selected (gray when the window is not key), press and hover.
private struct SegmentButtonStyle: ButtonStyle {
    let selected: Bool
    let key: Bool
    let scheme: ColorScheme

    func makeBody(configuration: Configuration) -> some View {
        Fill(configuration: configuration, selected: selected, key: key, scheme: scheme)
    }

    private struct Fill: View {
        let configuration: Configuration
        let selected: Bool
        let key: Bool
        let scheme: ColorScheme
        @State private var hover = false

        var body: some View {
            configuration.label
                .background {
                    if selected {
                        if key { SegmentMetrics.shape.fill(.tint) } else { SegmentMetrics.shape.fill(SegmentMetrics.selectedInactive(scheme)) }
                    } else if configuration.isPressed {
                        SegmentMetrics.shape.fill(SegmentMetrics.selectedInactive(scheme))
                    } else if hover {
                        SegmentMetrics.shape.fill(SegmentMetrics.hover(scheme))
                    }
                }
                .onHover { hover = $0 }
        }
    }
}
#endif
