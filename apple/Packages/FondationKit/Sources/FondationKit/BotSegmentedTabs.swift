import SwiftUI

// [bots] The tabs of a bot's page (Chat, Today, Screen, Journal on iPhone; Today, Screen, Journal
// on the Mac), Wave 2 of docs/design/2026-12-19-bots-review.md: one solid control on both
// platforms instead of the glassy system chips. A solid inset track, the chosen tab a card-coloured
// capsule with a hairline that slides between tabs, a "Needs you" count as a small amber badge.
// A segment can be disabled (the Workspace band's "Virtual machine" when no VM can run).

/// One tab of the control.
public struct BotSegment<ID: Hashable>: Identifiable {
    public let id: ID
    public let title: String
    /// Items waiting for the user, shown as a badge (0 hides it).
    public let badge: Int
    /// False: shown dimmed, not tappable, read as dimmed by VoiceOver (a choice this device or
    /// this bot cannot take right now).
    public let enabled: Bool
    /// Accessibility identifier of the segment (UI tests target it when titles repeat elsewhere).
    public let identifier: String?
    public init(id: ID, title: String, badge: Int = 0, enabled: Bool = true, identifier: String? = nil) {
        self.id = id
        self.title = title
        self.badge = badge
        self.enabled = enabled
        self.identifier = identifier
    }
}

public struct BotSegmentedTabs<ID: Hashable>: View {
    let segments: [BotSegment<ID>]
    let selection: ID?
    let select: (ID) -> Void
    @Namespace private var thumb
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - selection: the chosen tab, or nil when none is (the Mac closes its inspector).
    /// - select: called with the tapped tab, also when it is already the chosen one.
    public init(_ segments: [BotSegment<ID>], selection: ID?, select: @escaping (ID) -> Void) {
        self.segments = segments
        self.selection = selection
        self.select = select
    }

    #if os(macOS)
    private let height: CGFloat = 26
    private let font = TextFont(12, weight: .medium)
    private let pad: CGFloat = 12
    #else
    private let height: CGFloat = 36
    private let font = TextFont.native(.system(.subheadline, weight: .semibold))
    private let pad: CGFloat = 8
    #endif

    public var body: some View {
        HStack(spacing: 0) {
            ForEach(segments) { s in segment(s) }
        }
        .padding(2)
        .background(Capsule(style: .continuous).fill(DataSurface.inset(scheme)))
        .overlay(Capsule(style: .continuous).strokeBorder(DataSurface.hairline(scheme), lineWidth: 0.5))
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: selection)
        // Four labels share one row: past xxLarge they truncated to "Ch...". Like the system
        // segmented control, the labels stop growing there and a long press shows them large.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private func segment(_ s: BotSegment<ID>) -> some View {
        let on = s.id == selection
        return Button { select(s.id) } label: {
            HStack(spacing: 5) {
                Text(s.title)
                    .textFont(font)
                    .foregroundStyle(BotSegmentLook.text(on: on, enabled: s.enabled, scheme))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if s.badge > 0 {
                    Text("\(s.badge)")
                        .textFont(.style(.caption2, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Capsule().fill(BotStyle.amber))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, pad)
            .frame(maxWidth: .infinity, minHeight: height - 4)
            .background {
                if on {
                    // Raised above the track: the card in light, one solid step lighter in dark.
                    Capsule(style: .continuous)
                        .fill(scheme == .dark ? FStyle.hex(0x48484C) : DataSurface.card(scheme))
                        .overlay(Capsule(style: .continuous).strokeBorder(DataSurface.hairline(scheme), lineWidth: 0.5))
                        .matchedGeometryEffect(id: "thumb", in: thumb)
                }
            }
            .contentShape(Capsule())
            #if !os(macOS)
            // iPhone: a 44 pt touch target laid out at the segment's 32 pt, so the track keeps its size.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .padding(.vertical, -6)
            #endif
        }
        .buttonStyle(.plain)
        .disabled(!s.enabled)
        #if os(iOS)
        .accessibilityShowsLargeContentViewer { Text(s.title) }
        #endif
        .accessibilityLabel(s.badge > 0 ? "\(s.title), \(s.badge) need you" : s.title)
        .accessibilityAddTraits(on ? [.isSelected, .isButton] : .isButton)
        .modifier(SegmentIdentifier(id: s.identifier))
    }
}

private struct SegmentIdentifier: ViewModifier {
    let id: String?
    func body(content: Content) -> some View {
        if let id { content.accessibilityIdentifier(id) } else { content }
    }
}

/// Label colour of a segment: primary when chosen, secondary otherwise, tertiary when disabled
/// (a disabled control is exempt from the text contrast minimum; it still reads as a word).
enum BotSegmentLook {
    static func text(on: Bool, enabled: Bool, _ scheme: ColorScheme) -> Color {
        if !enabled { return DataSurface.tertiary(scheme) }
        return on ? DataSurface.primary(scheme) : DataSurface.secondary(scheme)
    }
}
