import SwiftUI

/// T3 iOS ThreadFeed.tsx : `AgentMessageFoldHeader` (message d'un autre agent, libellé = titre du thread
/// expéditeur, sinon "Agent") et `ThreadAutomationMessageRow` (message d'une tâche planifiée, "Automation"
/// puis le titre de la tâche ou la première ligne). Replié par défaut ; le toucher déplie le message, ses
/// liens ("Open thread", "Open automation") et ses actions. Sur Mac le message reste déplié (T3 web).
struct TimelineSenderFold: Equatable {
    enum Kind: Equatable { case agent, automation }
    let kind: Kind
    let label: String

    init?(sender: QueuedSenderDTO?) {
        #if os(iOS)
        guard let sender else { return nil }
        let named = sender.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch sender.attribution {
        case "agent": kind = .agent; label = named.isEmpty ? "Agent" : named
        case "automation": kind = .automation; label = named
        default: return nil
        }
        #else
        return nil
        #endif
    }

    /// T3 : `${label}: ${summary}` (agent), `Automation: ${summary}` (summary = titre de la tâche ou 1re ligne).
    func accessibilityLabel(summary: String) -> String {
        switch kind {
        case .agent: return "\(label): \(summary)"
        case .automation: return "Automation: \(label.isEmpty ? summary : label)"
        }
    }
}

struct TimelineSenderFoldHeader: View {
    let fold: TimelineSenderFold
    let summary: String
    @Binding var expanded: Bool

    var body: some View {
        Button {
            #if os(iOS)
            UISelectionFeedbackGenerator().selectionChanged()
            #endif
            withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: fold.kind == .agent ? "bubble.left.and.bubble.right" : "calendar.badge.clock")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                switch fold.kind {
                case .agent:
                    Text(fold.label).font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                        .layoutPriority(1)
                    Text(summary).font(.system(size: 14)).foregroundStyle(.primary).lineLimit(1)
                case .automation:
                    Text("Automation").font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                        .layoutPriority(1)
                    Text(fold.label.isEmpty ? summary : fold.label).font(.system(size: 14)).foregroundStyle(.primary).lineLimit(1)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(fold.accessibilityLabel(summary: summary))
        .accessibilityHint(expanded ? (fold.kind == .agent ? "Double tap to hide the message." : "Double tap to hide the prompt.")
                                    : (fold.kind == .agent ? "Double tap to show the message." : "Double tap to show the prompt."))
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}
