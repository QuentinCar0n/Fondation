import FondationKit
import AppKit
import SwiftUI

/// Segmented control (2 or 3 short options), drawn in SwiftUI with the look of the native one: a
/// native segmented Picker is an AppKit control, and dozens of them in one long page made every
/// scrolled frame slow (design/perf/settings-scroll-2026-12-20.md). Same size, equal segments,
/// selected segment in the tint (gray when the window is not key), separators, press, keyboard
/// focus ring and arrow keys (Full Keyboard Access), and a tab group for VoiceOver.
struct SSegmented: View {
    @Binding var value: String
    let options: [(String, String)]
    var label: String = ""
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlActiveState) private var activeState
    @FocusState private var focused: Bool

    private var key: Bool { activeState == .key || activeState == .active }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.element.0) { i, o in
                let selected = o.0 == value
                if i > 0 {
                    // Thin line between two segments, hidden next to the selected one (as natively).
                    Color.clear.frame(width: 0, height: SSegmentMetrics.height).overlay {
                        Rectangle().fill(SSegmentMetrics.separator(scheme))
                            .frame(width: 1, height: SSegmentMetrics.separatorHeight)
                            .opacity(selected || options[i - 1].0 == value ? 0 : 1)
                    }
                    .accessibilityHidden(true)
                }
                Button { value = o.0 } label: { segment(o.1, selected: selected) }
                    .buttonStyle(SSegmentButtonStyle(selected: selected, key: key, scheme: scheme))
                    .accessibilityLabel(o.1)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .background(SSegmentMetrics.shape.fill(SSegmentMetrics.track(scheme)))
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: SSegmentMetrics.radius + SSegmentMetrics.ringOutset, style: .continuous)
                    .inset(by: -SSegmentMetrics.ringOutset)
                    .stroke(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: SSegmentMetrics.ringWidth)
            }
        }
        .opacity(enabled ? 1 : 0.5)
        .fixedSize()
        .focusable(NSApplication.shared.isFullKeyboardAccessEnabled)
        .focusEffectDisabled()
        .focused($focused)
        .onMoveCommand { dir in
            guard let i = options.firstIndex(where: { $0.0 == value }) else { return }
            switch dir {
            case .left where i > 0: value = options[i - 1].0
            case .right where i < options.count - 1: value = options[i + 1].0
            default: break
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
        .accessibilityLabel(label)
    }

    /// One segment: as wide as the widest label (equal segments, as natively).
    private func segment(_ title: String, selected: Bool) -> some View {
        ZStack {
            ForEach(options, id: \.0) { o in Text(o.1).hidden() }
            Text(title)
                .foregroundStyle(selected && key ? Color.white : SSegmentMetrics.text(scheme))
        }
        .textFont(SSegmentMetrics.fontSize)
        .lineLimit(1)
        .padding(.horizontal, SSegmentMetrics.hPadding)
        .frame(height: SSegmentMetrics.height)
        .contentShape(Rectangle())
    }
}

/// Sizes and colors of `SSegmented`, read off the native control (regular size, macOS 26).
enum SSegmentMetrics {
    static let height: CGFloat = 24
    static let radius: CGFloat = 5.5
    static let hPadding: CGFloat = 12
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
struct SSegmentButtonStyle: ButtonStyle {
    let selected: Bool
    let key: Bool
    let scheme: ColorScheme
    func makeBody(configuration: Configuration) -> some View {
        SSegmentBody(configuration: configuration, selected: selected, key: key, scheme: scheme)
    }
    private struct SSegmentBody: View {
        let configuration: Configuration
        let selected: Bool
        let key: Bool
        let scheme: ColorScheme
        @State private var hover = false
        var body: some View {
            configuration.label
                .background {
                    if selected {
                        if key { SSegmentMetrics.shape.fill(.tint) } else { SSegmentMetrics.shape.fill(SSegmentMetrics.selectedInactive(scheme)) }
                    } else if configuration.isPressed {
                        SSegmentMetrics.shape.fill(SSegmentMetrics.selectedInactive(scheme))
                    } else if hover {
                        SSegmentMetrics.shape.fill(SSegmentMetrics.hover(scheme))
                    }
                }
                .onHover { hover = $0 }
        }
    }
}
