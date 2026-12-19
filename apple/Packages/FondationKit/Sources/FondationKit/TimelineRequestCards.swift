import SwiftUI

// Cartes de demande de la timeline, libellés repris de T3 (Mac et iOS) :
// - FeedbackRequest : "Send this report to the … team?", "Include the conversation", Don't send / Send ;
// - HandoffRequest : "Move this thread to another machine?", "Machine to continue on", Not now / Move ;
// - LinkRequest : Decline / "Review link…" puis Back / "Use this link" ;
// - lignes de cycle de vie : "Forked from conversation" + "Open source conversation", sous-agent + "Open subagent".

struct TimelineCardChrome<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FondationPalette.surfaceCard(scheme))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(FondationPalette.hairline(scheme), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .accessibilityElement(children: .contain)
    }
}

struct TimelineCardButton: View {
    let title: String
    var primary = false
    var disabled = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 26)
                .foregroundStyle(primary ? Color.white : Color.primary)
                .background(primary ? FondationPalette.workingBlue : Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .accessibilityLabel(title)
    }
}

struct FeedbackRequestCard: View {
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var include = true

    var body: some View {
        TimelineCardChrome {
            Text("Send this report to the Fondation team?")
                .font(.system(size: 13, weight: .semibold))
            Text("This is everything that leaves your machine. Nothing is sent unless you press Send.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            if let p = item.kind.prompt, !p.isEmpty {
                Text(p)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                    .textSelection(.enabled)
            }
            if let r = item.kind.response {
                Text(r == "decline" ? "Not sent" : "Sent")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                Toggle(isOn: $include) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Include the conversation").font(.system(size: 13))
                        Text(include ? "The messages of this thread are attached." : "Only the report is sent.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .accessibilityLabel("Include the conversation")
                HStack(spacing: 8) {
                    Spacer()
                    TimelineCardButton(title: "Don't send") {
                        callbacks.onRequestAction(.feedback(requestId: item.kind.requestId ?? "", send: false, includeConversation: include))
                    }
                    TimelineCardButton(title: "Send", primary: true) {
                        callbacks.onRequestAction(.feedback(requestId: item.kind.requestId ?? "", send: true, includeConversation: include))
                    }
                }
            }
        }
    }
}

// HandoffRequestCard et LinkRequestCard : voir TimelineMachineCards.swift.

/// Ligne de cycle de vie T3 (`Ph`) : icône, libellé, détail, action à droite.
struct TimelineLifecycleRow: View {
    let icon: String
    let label: String
    var detail: String?
    var actionLabel: String?
    var action: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let actionLabel, let action {
                Button(actionLabel, action: action)
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(FondationPalette.workingBlue)
                    .accessibilityLabel(actionLabel)
            }
        }
        .padding(.vertical, 4)
    }
}
