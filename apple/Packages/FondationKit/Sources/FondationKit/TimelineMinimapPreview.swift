import SwiftUI

// Hover preview of the timeline minimap: a floating card to the right of the hovered tick, with the
// text of the message under the pointer. The card follows the pointer along the rail (spring), so
// moving the pointer scrubs through the conversation without the card flickering in and out.

public extension TimelineMinimapEntry {
    /// Text of a message on one line: whitespace and line breaks collapsed, leading Markdown markers
    /// removed, at most `limit` characters. Used for user messages, which read best whole.
    static func collapsed(_ text: String?, limit: Int = 240) -> String {
        let words = (text ?? "").split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let joined = words.joined(separator: " ")
        let stripped = joined.drop { "#>*-` ".contains($0) }.filter { $0 != "`" && $0 != "*" }
        return String(stripped.prefix(limit))
    }

    /// What VoiceOver reads for the tick.
    var accessibilityText: String {
        let text = preview.isEmpty ? "Untitled" : preview
        return switch kind {
        case .user: "Your message: \(text)"
        case .assistant: "Reply: \(text)"
        case .attention: "Needs your attention: \(text)"
        case .error: "Error: \(text)"
        case .work, .other: text
        }
    }
}

/// Card shown next to the hovered tick: dark surface, thin border, 15 pt text on up to two lines.
/// Replies are muted and carry the provider mark when the app supplies one.
struct TimelineMinimapPreviewCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineProviderLogo) private var logo
    let entry: TimelineMinimapEntry

    static let maxWidth: CGFloat = 360

    private var isReply: Bool { entry.kind == .assistant }
    private var isSecondary: Bool { entry.kind == .assistant || entry.kind == .work || entry.kind == .other }

    private var textColor: Color {
        switch entry.kind {
        case .attention: FondationPalette.terracotta
        case .error: FondationPalette.diffRed
        default: isSecondary ? FStyle.fgMuted(scheme) : FStyle.fg(scheme)
        }
    }

    private var surface: Color { scheme == .dark ? FStyle.hex(0x161616) : FStyle.hex(0xFFFFFF) }
    private var stroke: Color { scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.10) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if isReply, let driver = entry.driverKind, !driver.isEmpty {
                logo.make(driver, driver, 13)
                    .frame(width: 13, height: 13)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    .opacity(0.9)
            }
            Text(entry.preview.isEmpty ? "Untitled" : entry.preview)
                .font(.system(size: 15))
                .foregroundStyle(textColor)
                .lineLimit(2)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(stroke, lineWidth: 1))
        .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.14), radius: 12, y: 4)
        .accessibilityHidden(true)
    }
}

/// Places the preview card beside the rail, vertically centered on the hovered tick. The card keeps
/// the last tick while it fades out, and lands on the first tick without sliding when hover starts.
struct TimelineMinimapPreviewLayer: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let entries: [TimelineMinimapEntry]
    /// Index in `shown` of the hovered tick, nil when the pointer is off the rail.
    let hovered: Int?
    let shown: [Int]
    let pitch: CGFloat
    let railWidth: CGFloat
    @State private var pinned: Int?
    @State private var visible = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let k = pinned, shown.indices.contains(k) {
                TimelineMinimapPreviewCard(entry: entries[shown[k]])
                    .frame(width: TimelineMinimapPreviewCard.maxWidth, alignment: .leading)
                    .alignmentGuide(.top) { $0[VerticalAlignment.center] }
                    .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.86)) {
                        $0.offset(x: railWidth + 10, y: CGFloat(k) * pitch + pitch / 2)
                    }
                    .opacity(visible ? 1 : 0)
                    .scaleEffect(visible || reduceMotion ? 1 : 0.97, anchor: .leading)
            }
        }
        .frame(width: railWidth, height: CGFloat(shown.count) * pitch, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: hovered, initial: true) { old, new in
            guard let new else {
                withAnimation(.easeOut(duration: reduceMotion ? 0.08 : 0.14)) { visible = false }
                return
            }
            if !visible || old == nil {
                // Appear in place: no slide from the last hovered tick.
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { pinned = new }
                withAnimation(reduceMotion ? .easeOut(duration: 0.08) : .spring(response: 0.2, dampingFraction: 0.9)) { visible = true }
            } else {
                pinned = new
            }
        }
    }
}
