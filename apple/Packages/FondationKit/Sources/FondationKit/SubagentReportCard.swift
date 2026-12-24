import SwiftUI
#if os(macOS)
import AppKit
#endif

// Coordinator chats, issue #12: when a sub-agent's turn ends, the daemon adds a `subagent_report`
// row to its parent chat: the agent's title, how it ended and a short summary of its last answer.
// The coordinator does not speak about it on its own (owner decision 3): this card is the result.
// Tapping it opens the agent's thread, where the full work is.

/// Reading of a sub-agent card kept in step by the daemon (#12).
public enum SubagentCardState {
    /// The daemon writes the run times on the card (or holds it waiting to start): the card is
    /// the truth. An older daemon leaves them out, and the child thread is read instead.
    /// A card opened as a chat ("Open as Chat") no longer follows it: its thread is read instead.
    public static func isLive(_ kind: TurnItemKindDTO) -> Bool {
        if kind.status == promoted { return false }
        // Only the daemon that keeps cards in step writes these three.
        if ["waiting_to_start", "waiting_for_slot", "paused"].contains(kind.status) { return true }
        return kind.startedAtMs != nil || kind.endedAtMs != nil
    }

    /// Card status of a sub-agent opened as a chat of its own.
    public static let promoted = "promoted"

    /// "Open as Chat" is offered while the card still follows its sub-agent.
    public static func canPromote(_ kind: TurnItemKindDTO) -> Bool {
        kind.childThreadId != nil && kind.status != promoted
    }

    /// What a waiting agent asks for, after "Waiting for you".
    public static func waitNote(_ pendingRequestKind: String?) -> String? {
        switch pendingRequestKind {
        case "user_input": return "Has a question"
        case "approval": return "Needs approval"
        case "secret": return "Needs a secret"
        case "feedback": return "Asks for feedback"
        default: return nil
        }
    }

    /// The report's ending words: "Done", "Failed", "Stopped".
    public static func outcomeLabel(_ outcome: String?) -> String {
        switch outcome {
        case "failed": return "Failed"
        case "cancelled": return "Stopped"
        default: return "Done"
        }
    }
}

struct SubagentReportCard: View {
    let item: TurnItem
    let onOpen: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @TextSize private var glyphWidth: CGFloat = 18
    #if os(iOS)
    @TextSize private var titleSize: CGFloat = 16
    @TextSize private var bodySize: CGFloat = 15
    #else
    @TextSize private var titleSize: CGFloat = 14
    @TextSize private var bodySize: CGFloat = 13.5
    #endif

    private var title: String { AgentRunText.cleanTitle(item.kind.title, role: nil) }
    private var outcome: String { SubagentCardState.outcomeLabel(item.kind.outcome) }
    private var summary: String { (item.kind.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The summary is the agent's own words: bold, code and links show as such, not as `**`.
    private var styledSummary: AttributedString {
        (try? AttributedString(markdown: summary, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(summary)
    }
    private var failed: Bool { item.kind.outcome == "failed" }

    var body: some View {
        // The accessibility text sizes leave no room beside the title: the ending goes under it, and
        // the summary takes the whole width.
        let large = typeSize.isAccessibilitySize
        return Button {
            if let cid = item.kind.childThreadId { onOpen(cid) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    glyph.frame(width: glyphWidth)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.system(size: titleSize, weight: .medium))
                            .foregroundStyle(FStyle.fg(scheme))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if large { ending }
                    }
                    Spacer(minLength: 8)
                    if !large { ending }
                    if item.kind.childThreadId != nil {
                        Image(systemName: "chevron.right")
                            .glyphFont(11, weight: .semibold)
                            .foregroundStyle(FStyle.textDim(scheme))
                    }
                }
                if !summary.isEmpty {
                    Text(styledSummary)
                        .font(.system(size: bodySize))
                        .foregroundStyle(FStyle.textMuted(scheme))
                        .lineLimit(5)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, large ? 0 : glyphWidth + 10)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(FStyle.fg(scheme).opacity(scheme == .dark ? 0.05 : 0.035)))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Agent result, \(title), \(outcome). \(summary)")
        .accessibilityHint(item.kind.childThreadId != nil ? "Opens this agent's chat." : "")
        .e2eMarker("fd.subagent.report", value: item.kind.outcome ?? "")
        .contextMenu {
            Button("Copy Result") { copy("\(title) · \(outcome)\n\(summary)") }
        }
    }

    private var ending: some View {
        Text(outcome)
            .font(.system(size: bodySize - 1.5))
            .foregroundStyle(failed ? FStyle.stop : FStyle.textMuted(scheme))
    }

    @ViewBuilder private var glyph: some View {
        switch item.kind.outcome {
        case "failed":
            Image(systemName: "exclamationmark.circle").foregroundStyle(FStyle.stop)
                .font(.system(size: titleSize - 2, weight: .medium))
        case "cancelled":
            Image(systemName: "stop.circle").foregroundStyle(FStyle.textDim(scheme))
                .font(.system(size: titleSize - 2))
        default:
            Image(systemName: "checkmark.circle").foregroundStyle(FStyle.textMuted(scheme))
                .font(.system(size: titleSize - 2))
        }
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
