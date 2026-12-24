import FondationWidgetCore
import LocalAuthentication
import SwiftUI

// #2: the content of ApprovalCard when it asks to use a saved password. Same header, surface and
// buttons as every approval. A locked password manager asks on the same card to be unlocked. The daemon's lines are text, not a command: no monospaced font, no
// copy button. The answers are those of the request: once and a refusal until they are known.

struct SecretApprovalContent: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store
    @Environment(\.requestCardPlace) private var place
    let requestId: String
    let subject: ApprovalSubject
    let bot: Bot?
    let title: String
    let detail: String?
    let notice: String?
    let footnote: String?
    let disabled: Bool
    let onAnswer: (ApprovalAnswer) -> Void

    private var card: PendingSecretApproval? { SecretApprovals.shared.cards[requestId] }

    var body: some View {
        RequestCardStack {
            let lines = SecretApprovalDetail(detail)
            // The item and where it goes: on a panel, on screen as soon as the card opens.
            VStack(alignment: .leading, spacing: 12) {
                ApprovalCardHeader(bot: bot, systemImage: SecretApprovalID.isUnlock(requestId) ? "lock" : "key", headline: title, subtitle: nil, source: nil)
                if place != nil, !lines.site.isEmpty { SecretApprovalLines(lines: lines.site, reason: nil) }
            }
            // On a panel the title stops growing there, so that the item and the site fit on a small screen.
            .dynamicTypeSize(...(place == nil ? DynamicTypeSize.accessibility5 : .accessibility2))
            .requestCardLead()
            SecretApprovalLines(lines: place == nil ? lines.lines : lines.others, reason: lines.reason)
            if let notice { note(notice) }
            if place != nil { lastNote }
        } actions: {
            ApprovalActions(subject: subject, requestId: requestId, choices: card?.choices, alwaysScope: card.map(SecretApprovalWords.alwaysScope), allowsNote: false,
                            disabled: disabled, onAnswer: onAnswer)
                .padding(.top, 2)
            if place == nil { lastNote }
        }
        .modifier(ApprovalCardSurface())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(ApprovalWords.header): \(title)")
        .task(id: requestId) {
            guard let base = store?.baseURL ?? DeviceConnectorService.shared.baseURL else { return }
            await SecretApprovals.shared.load(requestId, base)
        }
    }

    /// Under the buttons, or with what scrolls on a panel.
    @ViewBuilder private var lastNote: some View {
        if let footnote {
            note(footnote)
        } else if let card, card.choices.contains(.always) {
            note(SecretApprovalWords.alwaysCovers(card))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).textFont(ApprovalMetrics.small).foregroundStyle(FStyle.fgMuted(scheme))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// `Vault: Private`, one per line, then the agent's reason in quotation marks.
struct SecretApprovalLines: View {
    @Environment(\.colorScheme) private var scheme
    let lines: [SecretApprovalDetail.Line]
    let reason: String?

    init(lines: [SecretApprovalDetail.Line], reason: String?) {
        self.lines = lines
        self.reason = reason
    }
    init(detail: SecretApprovalDetail) { self.init(lines: detail.lines, reason: detail.reason) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in row(line.label, line.value) }
            if let reason { row(SecretApprovalDetail.reasonLabel, "“\(reason)”") }
        }
        .textFont(ApprovalMetrics.subtitle)
    }

    private func row(_ label: String, _ value: String) -> some View {
        let name = Text(verbatim: label.isEmpty ? "" : "\(label): ").foregroundStyle(FStyle.fgMuted(scheme))
        return Text("\(name)\(Text(verbatim: value))")
            .foregroundStyle(FStyle.fg(scheme))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if !os(macOS)
/// The person holding the device confirms with Face ID, Touch ID or its passcode before a lasting
/// grant. The Mac has its own (HelperEventGuard.swift).
@MainActor
public enum OwnerAuthentication {
    public static func confirm(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return false }
        // iOS shows the reason as a sentence of its own.
        let sentence = reason.prefix(1).uppercased() + reason.dropFirst()
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: sentence)) ?? false
    }
}
#endif
