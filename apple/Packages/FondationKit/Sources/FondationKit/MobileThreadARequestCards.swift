// [ios-threads A] Cartes de demande de l'app iOS, copiées de l'app native (apps/mobile) :
// FeedbackRequestCard.tsx (rapport, "Include the conversation", plan Show/Hide, Send / Don't send)
// et HandoffRequestCard.tsx (section Machine, "What agents here may do there", Move / Link and move,
// Not now, "This machine has no linked machines.", "The thread could not be moved.").
// Le Mac garde ses cartes (TimelineRequestCards.swift, TimelineMachineCards.swift).
#if os(iOS)
import SwiftUI

// MARK: - Section et rangée de choix (SettingsSection / ListChoiceRow)

struct MobileChoiceSection<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(MThread.secondaryFg(scheme))
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { content }
                .background(MThread.grouped(scheme), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

struct MobileChoiceRow: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    var description: String?
    let selected: Bool
    var separated = false
    var disabled = false
    let action: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if separated { Rectangle().fill(MThread.borderSubtle(scheme)).frame(height: 1).padding(.leading, 14) }
            Button(action: action) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label).font(.system(size: 15)).foregroundStyle(MThread.fg(scheme))
                        if let description, !description.isEmpty {
                            Text(description).font(.system(size: 12)).foregroundStyle(MThread.secondaryFg(scheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 8)
                    if selected {
                        Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(MThread.primaryText(scheme))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(MThreadPressStyle())
            .disabled(disabled)
            .opacity(disabled ? 0.5 : 1)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        }
    }
}

// MARK: - FeedbackRequestCard.tsx

/// Rapport de feedback de l'agent : en attente (carte complète) ou répondu (ligne repliable).
struct MobileFeedbackRequestCard: View {
    @Environment(\.colorScheme) private var scheme
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var open = false

    var body: some View {
        if let response = item.kind.response {
            VStack(alignment: .leading, spacing: 8) {
                Button { open.toggle() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: response == "decline" ? "minus" : "checkmark")
                            .font(.system(size: 13)).foregroundStyle(MThread.secondaryFg(scheme))
                        Text("Feedback for the Fondation team · \(response == "decline" ? "Not sent" : "Sent")")
                            .font(.system(size: 14)).foregroundStyle(MThread.secondaryFg(scheme)).lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(open ? "Expanded" : "Collapsed")
                if open {
                    MobileFeedbackPreview(preview: item.kind.preview, prompt: item.kind.prompt,
                                          trace: response == "send_with_conversation" ? item.kind.trace : nil)
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 12)
        } else {
            MobilePendingFeedbackRequest(item: item, callbacks: callbacks)
        }
    }
}

private struct MobilePendingFeedbackRequest: View {
    @Environment(\.colorScheme) private var scheme
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var includeConversation = false
    @State private var submitting = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Send this report to the Fondation team?")
                    .font(.system(size: 16, weight: .bold)).foregroundStyle(MThread.fg(scheme))
                Text("This is everything that leaves your machine. Nothing is sent unless you tap Send.")
                    .font(.system(size: 12)).foregroundStyle(MThread.secondaryFg(scheme))
            }
            if let trace = item.kind.trace {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Include the conversation").font(.system(size: 14)).foregroundStyle(MThread.fg(scheme))
                        Text(MobileFeedbackText.conversationHint(trace))
                            .font(.system(size: 12)).foregroundStyle(MThread.secondaryFg(scheme))
                    }
                    Spacer(minLength: 8)
                    Toggle("Include the conversation", isOn: $includeConversation)
                        .labelsHidden()
                        .disabled(submitting)
                        .accessibilityLabel("Include the conversation")
                }
            }
            MobileFeedbackPreview(preview: item.kind.preview, prompt: item.kind.prompt,
                                  trace: includeConversation ? item.kind.trace : nil)
            if let error {
                Text(error).font(.system(size: 14)).foregroundStyle(MThread.dangerFg(scheme))
                    .accessibilityAddTraits(.isStaticText)
            }
            MThreadButton(label: "Send", tone: .primary, disabled: submitting) { send(true) }
            MThreadButton(label: "Don't send", tone: .text, disabled: submitting) { send(false) }
        }
        .mThreadCard()
        .padding(.bottom, 12)
    }

    private func send(_ yes: Bool) {
        guard !submitting else { return }
        submitting = true
        error = nil
        let action = TimelineRequestAction.feedback(requestId: item.kind.requestId ?? "", send: yes,
                                                    includeConversation: includeConversation)
        Task { @MainActor in
            if let checked = callbacks.onRequestActionChecked {
                let failure = await checked(action)
                if let failure { error = failure.isEmpty ? "Could not send your answer. Try again." : failure }
            } else {
                callbacks.onRequestAction(action)
            }
            submitting = false
        }
    }
}

/// Champs du rapport puis plan de la conversation ("Outline of … · Show" / "Hide").
private struct MobileFeedbackPreview: View {
    @Environment(\.colorScheme) private var scheme
    let preview: FeedbackPreviewDTO?
    let prompt: String?
    let trace: FeedbackTraceDTO?
    @State private var outlineOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(MobileFeedbackText.fields(preview, prompt: prompt), id: \.0) { field in
                VStack(alignment: .leading, spacing: 2) {
                    Text(field.0).font(.system(size: 12)).foregroundStyle(MThread.secondaryFg(scheme))
                    Text(field.1).font(.system(size: 14)).foregroundStyle(MThread.fg(scheme)).textSelection(.enabled)
                }
            }
            if let trace {
                VStack(alignment: .leading, spacing: 4) {
                    Button { outlineOpen.toggle() } label: {
                        Text("\(MobileFeedbackText.traceSummary(trace)) · \(outlineOpen ? "Hide" : "Show")")
                            .font(.system(size: 12)).foregroundStyle(MThread.secondaryFg(scheme))
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(outlineOpen ? "Expanded" : "Collapsed")
                    if outlineOpen {
                        ForEach(Array(MobileFeedbackText.traceLines(trace).enumerated()), id: \.offset) { _, entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.line).font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(MThread.secondaryFg(scheme))
                                if let text = entry.text {
                                    Text(text).font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(MThread.fg(scheme)).textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Textes de feedbackRequest.ts (client-runtime).
enum MobileFeedbackText {
    static func kindLabel(_ kind: String) -> String {
        switch kind {
        case "bug": "Bug"
        case "confusing": "Confusing"
        case "missing_capability": "Missing capability"
        case "wrong_docs": "Wrong docs"
        default: "Other"
        }
    }

    /// Champs dans l'ordre de lecture, les vides omis. Sans rapport structuré : le texte de l'agent.
    static func fields(_ p: FeedbackPreviewDTO?, prompt: String?) -> [(String, String)] {
        guard let p else {
            if let prompt, !prompt.isEmpty { return [("About", prompt)] }
            return []
        }
        return [("Kind", kindLabel(p.kind)), ("About", p.subject ?? ""), ("Expected", p.expected ?? ""),
                ("Happened", p.actual ?? ""), ("Did instead", p.workaround ?? "")].filter { !$0.1.isEmpty }
    }

    /// Tours comptés depuis le plus ancien qui porte du texte.
    static func textSpan(_ t: FeedbackTraceDTO) -> Int {
        let turns = (t.entries ?? []).filter { $0.text != nil }.map { Int($0.turn ?? 0) }
        guard let oldest = turns.min() else { return 0 }
        return Int(t.turns) - oldest + 1
    }

    static func traceSummary(_ t: FeedbackTraceDTO) -> String {
        let turns = Int(t.turns), text = textSpan(t)
        let a = turns == 1 ? "1 recent turn" : "\(turns) recent turns"
        let b = text == 0 ? "no message text" : (text == 1 ? "message text of the last turn" : "message text of the last \(text) turns")
        return "Outline of \(a), \(b)\(t.truncated == true ? ", shortened to fit" : "")"
    }

    static func conversationHint(_ t: FeedbackTraceDTO) -> String {
        let text = textSpan(t)
        return "Adds the text of your messages and the agent's replies in the last \(text == 1 ? "turn" : "\(text) turns")."
    }

    static func traceLines(_ t: FeedbackTraceDTO) -> [(line: String, text: String?)] {
        (t.entries ?? []).map { e in
            let what: String
            if e.type == "tool" {
                let secs = e.durationMs.map { ms in
                    String(format: ms < 10_000 ? "%.1f s" : "%.0f s", Double(ms) / 1000)
                }
                what = [e.tool ?? "tool", e.outcome, secs].compactMap { $0 }.joined(separator: " · ")
            } else {
                let n = Int(e.length ?? 0)
                what = "\(e.type == "user" ? "You" : "Agent") · \(n) \(n == 1 ? "character" : "characters")"
            }
            return ("Turn \(e.turn ?? 0) · \(what)", e.text)
        }
    }
}

// MARK: - HandoffRequestCard.tsx

struct MobileHandoffRequestCard: View {
    @Environment(\.colorScheme) private var scheme
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var picked: String?
    @State private var access: LinkAccessLevel = .supervised
    @State private var busy: String?
    @State private var error: String?

    private var status: String { item.kind.status ?? "pending" }
    private var candidates: [HandoffCandidate] {
        let list = item.kind.candidates ?? []
        if !list.isEmpty { return list }
        guard let t = item.kind.targetEnvId, !t.isEmpty else { return [] }
        return [HandoffCandidate(environmentId: t, label: t, linked: true, hasProject: true, canClone: false)]
    }
    private var linked: [HandoffCandidate] { candidates.filter(\.linked) }
    private var linkable: [HandoffCandidate] { candidates.filter { !$0.linked } }
    private var target: HandoffCandidate? {
        let id = picked ?? item.kind.targetEnvId
        return candidates.first { $0.environmentId == id && $0.selectable }
    }

    var body: some View {
        if status == "pending" { pending } else { answered }
    }

    private var answered: some View {
        HStack(spacing: 8) {
            Image(systemName: status == "declined" ? "minus" : "arrow.right")
                .font(.system(size: 13)).foregroundStyle(MThread.secondaryFg(scheme))
            Text(status == "declined" ? "Not moved"
                 : "Moving to \(label(of: status.replacingOccurrences(of: "accepted:", with: "")))")
                .font(.system(size: 14)).foregroundStyle(MThread.secondaryFg(scheme))
            Spacer(minLength: 0)
        }
        .frame(minHeight: 36)
        .padding(.horizontal, 4)
        .padding(.bottom, 12)
    }

    private func label(of env: String) -> String { candidates.first { $0.environmentId == env }?.label ?? env }

    private var pending: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Move this thread to another machine?")
                    .font(.system(size: 16, weight: .bold)).foregroundStyle(MThread.fg(scheme))
                Text(candidates.isEmpty
                     ? "This machine has no linked machines."
                     : "It moves with its conversation and its code, uncommitted changes included. This copy becomes read-only.")
                    .font(.system(size: 12)).foregroundStyle(MThread.secondaryFg(scheme))
            }
            if let error {
                Text(error).font(.system(size: 14)).foregroundStyle(MThread.dangerFg(scheme))
            }
            if !candidates.isEmpty {
                MobileChoiceSection(title: "Machine") {
                    ForEach(Array(linked.enumerated()), id: \.element.id) { i, c in
                        MobileChoiceRow(label: c.label, description: c.reason,
                                        selected: target?.environmentId == c.environmentId,
                                        separated: i > 0, disabled: busy != nil || !c.selectable) {
                            picked = c.environmentId
                        }
                    }
                    ForEach(Array(linkable.enumerated()), id: \.element.id) { i, c in
                        MobileChoiceRow(label: c.label, description: "Not linked yet",
                                        selected: target?.environmentId == c.environmentId,
                                        separated: linked.count + i > 0, disabled: busy != nil) {
                            picked = c.environmentId
                        }
                    }
                }
            }
            if let t = target, !t.linked {
                Text("This machine is not linked to \(t.label) yet. Moving the thread links them first, with a code this device creates there. Choose what agents here may do there.")
                    .font(.system(size: 12)).foregroundStyle(MThread.secondaryFg(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                MobileChoiceSection(title: "What agents here may do there") {
                    // Un fil ne se déplace pas par un lien en lecture seule.
                    ForEach(Array(LinkAccessLevel.options(forWriting: true).enumerated()), id: \.element.id) { i, a in
                        MobileChoiceRow(label: a.label, description: a.detail, selected: a == access,
                                        separated: i > 0, disabled: busy != nil) { access = a }
                    }
                }
            }
            if let t = target, t.canClone && !t.hasProject {
                Text("No project is available on this machine.")
                    .font(.system(size: 12)).foregroundStyle(MThread.secondaryFg(scheme))
            }
            let action = HandoffMoveAction.for(target)
            // Agit sur une autre machine : les robots de preuve ne le pressent qu'avec le crochet
            // FONDATION_TEST_HANDOFF_FAIL du démon (aucun déplacement).
            MThreadButton(label: action.title, tone: .primary, disabled: busy != nil || target == nil) {
                answer("move", .handoff(requestId: item.kind.requestId ?? "", action: action.rawValue,
                                        targetEnvId: target?.environmentId))
            }
            MThreadButton(label: "Not now", tone: .text, disabled: busy != nil) {
                answer("decline", .handoff(requestId: item.kind.requestId ?? "", action: "decline", targetEnvId: nil))
            }
        }
        .mThreadCard()
        .padding(.bottom, 12)
    }

    private func answer(_ key: String, _ action: TimelineRequestAction) {
        guard busy == nil else { return }
        busy = key
        error = nil
        Task { @MainActor in
            if let checked = callbacks.onRequestActionChecked {
                let failure = await checked(action)
                if let failure { error = failure.isEmpty ? "The thread could not be moved." : failure }
            } else {
                callbacks.onRequestAction(action)
            }
            busy = nil
        }
    }
}
#endif
