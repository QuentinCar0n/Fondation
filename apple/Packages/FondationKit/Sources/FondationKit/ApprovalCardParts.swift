import SwiftUI
import FondationWidgetCore

// [CORE-1] Pieces of the approval card: the plain-words header, the amber risk line, the
// monospace target that expands, and the solid surface. ApprovalCard.swift assembles them;
// ApprovalActions.swift holds the buttons.

/// Sizes that differ between the Mac (fixed, compact) and iOS (Dynamic Type roles).
enum ApprovalMetrics {
    #if os(macOS)
    static let headline = TextFont(13, weight: .semibold)
    static let subtitle = TextFont(12)
    static let mono = TextFont(12, design: .monospaced)
    static let small = TextFont(11.5)
    static let symbol = TextFont(12, weight: .medium)
    static let tile: CGFloat = 24
    static let padding: CGFloat = 12
    static let radius: CGFloat = 12
    #else
    static let headline = TextFont.native(.subheadline.weight(.semibold))
    static let subtitle = TextFont.native(.footnote)
    static let mono = TextFont.native(.system(.footnote, design: .monospaced))
    static let small = TextFont.native(.footnote)
    static let symbol = TextFont.native(.system(.footnote, weight: .medium))
    static let tile: CGFloat = 28
    static let padding: CGFloat = 16
    static let radius: CGFloat = 20
    #endif
}

/// The header: a quiet symbol tile (or the bot's face), one line of plain words, the source on
/// the right, and the provider's own title under it when it says more.
struct ApprovalCardHeader: View {
    @Environment(\.colorScheme) private var scheme
    let bot: Bot?
    let systemImage: String
    let headline: String
    let subtitle: String?
    let source: String?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let bot {
                    BotAvatar(bot: bot, size: ApprovalMetrics.tile)
                } else {
                    Image(systemName: systemImage)
                        .textFont(ApprovalMetrics.symbol)
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge) // stays in its tile
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .frame(width: ApprovalMetrics.tile, height: ApprovalMetrics.tile)
                        .background(Color.primary.opacity(scheme == .dark ? 0.08 : 0.05),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(headline)
                        .textFont(ApprovalMetrics.headline)
                        .foregroundStyle(FStyle.fg(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let source {
                        Text(source).textFont(ApprovalMetrics.small).foregroundStyle(FStyle.fgMuted(scheme))
                            .lineLimit(1).truncationMode(.tail)
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .textFont(ApprovalMetrics.subtitle)
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .lineLimit(6)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minHeight: ApprovalMetrics.tile)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The only amber of an open card, and only when the request is destructive or reaches outside
/// the project.
struct ApprovalRiskLine: View {
    let risk: ApprovalSummary.Risk

    var body: some View {
        Label {
            Text(risk.label)
        } icon: {
            Image(systemName: risk.systemImage).imageScale(.small)
        }
        .textFont(ApprovalMetrics.small).fontWeight(.medium)
        .foregroundStyle(FTone.needsYou.color)
        .accessibilityLabel("Warning: \(risk.label)")
    }
}

/// The command or path of a card: monospace in a quiet inset. A text that does not fit in the first
/// lines shows them and a "Show all" toggle; past `ApprovalTextCut.length` the middle is cut with a notice.
struct ApprovalCommandBox: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    @State private var expanded = false

    /// Lines shown before "Show all".
    static let collapsedLines = 4
    /// No box is wide enough for more than this in its first lines: such a text folds without a measure.
    static let measured = 4_000

    var body: some View {
        let cut = ApprovalTextCut.cut(text)
        Group {
            if cut.hidden > 0 || cut.head.utf8.count > Self.measured {
                folding(cut)
            } else {
                // Chosen by the layout itself, so the first frame is already the right one.
                FirstLinesLayout {
                    folded(cut.head).hidden()
                    ViewThatFits(in: .vertical) {
                        line(cut.head).fixedSize(horizontal: false, vertical: true)
                        folding(cut)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(scheme == .dark ? 0.07 : 0.045),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func folded(_ s: String) -> some View {
        line(s).lineLimit(Self.collapsedLines).truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func folding(_ cut: (head: String, tail: String, hidden: Int)) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !expanded {
                folded(cut.head)
            } else {
                scrolling(cut.head, fromEnd: false)
                if cut.hidden > 0 {
                    Text(ApprovalTextCut.notice(hidden: cut.hidden))
                        .textFont(ApprovalMetrics.small).foregroundStyle(FTone.needsYou.color)
                    scrolling(cut.tail, fromEnd: true)
                }
            }
            Button(expanded ? "Show less" : "Show all") {
                withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() }
            }
            .buttonStyle(.plain)
            .textFont(ApprovalMetrics.small).fontWeight(.medium)
            .foregroundStyle(FStyle.fgMuted(scheme))
            #if os(iOS)
            // 44 pt target around a quiet line.
            .frame(minHeight: 44)
            .padding(.vertical, -10)
            #else
            .frame(minHeight: 24)
            #endif
            .contentShape(Rectangle())
            .accessibilityHint(expanded ? "Shows the first lines only" : "Shows the full text")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func line(_ s: String) -> some View {
        Text(s)
            .textFont(ApprovalMetrics.mono)
            // The iOS root sets `.fontDesign` (Settings > Font), which wins over the text-style
            // font's own design: say monospaced here too.
            .fontDesign(.monospaced)
            .lineSpacing(2)
            .foregroundStyle(FStyle.fg(scheme))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func scrolling(_ s: String, fromEnd: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                line(s)
                Color.clear.frame(height: 1).id("end")
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { if fromEnd { proxy.scrollTo("end", anchor: .bottom) } }
        }
    }
}

/// Offers the second view the height of the first one, a hidden copy of the first lines.
private struct FirstLinesLayout: Layout {
    private func offer(_ width: CGFloat?, _ subviews: Subviews) -> ProposedViewSize {
        // Half a point more: the same lines never miss their own height by a rounding.
        ProposedViewSize(width: width, height: subviews[0].sizeThatFits(.init(width: width, height: nil)).height + 0.5)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[1].sizeThatFits(offer(proposal.width, subviews))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let offer = offer(bounds.width, subviews)
        subviews[0].place(at: bounds.origin, proposal: offer)
        subviews[1].place(at: bounds.origin, proposal: offer)
    }
}

/// The card surface: solid (reading matters here, no blur), one hairline, no shadow.
struct ApprovalCardSurface: ViewModifier {
    var padding = ApprovalMetrics.padding
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale
    @Environment(\.requestCardFills) private var fills

    /// One pixel at least: on a 1x screen a thinner line has no left and no top edge.
    private var lineWidth: CGFloat { contrast == .increased ? 1 : max(0.5, 1 / displayScale) }

    private var fill: Color {
        if FondationThemeStore.shared.palette(scheme) != nil { return FStyle.cardBg(scheme) }
        return scheme == .dark ? FStyle.hex(0x1C1C1E) : FStyle.hex(0xFFFFFF)
    }

    private var stroke: Color {
        if contrast == .increased { return Color.primary.opacity(0.45) }
        if FondationThemeStore.shared.palette(scheme) != nil { return FStyle.cardBorder(scheme) }
        return scheme == .dark ? Color.white.opacity(0.08) : FStyle.border(scheme)
    }

    @ViewBuilder func body(content: Content) -> some View {
        if fills {
            content.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let shape = RoundedRectangle(cornerRadius: ApprovalMetrics.radius, style: .continuous)
            content
                .padding(padding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fill, in: shape)
                .overlay(shape.strokeBorder(stroke, lineWidth: lineWidth))
        }
    }
}
