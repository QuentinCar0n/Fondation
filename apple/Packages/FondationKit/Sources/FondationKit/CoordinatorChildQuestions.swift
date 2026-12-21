// Coordinator chats, issue #12: a sub-agent's question shows above the parent chat's composer,
// next to its approvals ("Fix login tests asks"), and is answered in place: an option, or a typed
// answer sent with the round send button. A form of several questions, a secret or a feedback
// request still opens the agent's own chat (the "needs input" pill). The same row on the Mac and on
// iPhone and iPad.
import SwiftUI

struct ChildQuestionRow: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let threadId: String
    let title: String
    let item: TurnItem
    let onDone: () async -> Void
    @State private var text = ""
    @State private var sending = false
    @FocusState private var focused: Bool

    /// One question, with or without options: answered here. Forms keep their own screen.
    static func answersInline(_ item: TurnItem) -> Bool {
        item.kind.type == "user_input_request" && (item.kind.questions ?? []).isEmpty
            && item.kind.answer == nil && item.kind.requestId != nil
    }

    private var options: [String] { item.kind.options ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(AgentRunText.cleanTitle(title, role: nil)) asks")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(FStyle.fg(scheme))
            Text(item.kind.prompt ?? "")
                .font(.system(size: 15))
                .foregroundStyle(FStyle.fg(scheme))
                .fixedSize(horizontal: false, vertical: true)
            if !options.isEmpty, item.kind.multiSelect != true {
                VStack(spacing: 6) {
                    ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                        Button { send(option) } label: {
                            Text(option)
                                .font(.system(size: 15, weight: .medium))
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .padding(.horizontal, 14)
                                .background(FStyle.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.05),
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(sending)
                        .accessibilityIdentifier("fd.child.question.option")
                    }
                }
            }
            HStack(spacing: 8) {
                TextField(options.isEmpty ? "Answer" : "Or type an answer", text: $text, axis: .vertical)
                    .font(.system(size: 15))
                    .lineLimit(1...4)
                    .focused($focused)
                    .submitLabel(.send)
                    .onSubmit { send(text) }
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .background(FStyle.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.05), in: Capsule())
                    .accessibilityIdentifier("fd.child.question.field")
                Button { send(text) } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .modifier(ChildQuestionGlass())
                }
                .buttonStyle(.plain)
                .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send answer to \(title)")
                .accessibilityIdentifier("fd.child.question.send")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .e2eMarker("fd.child.question", value: item.kind.requestId ?? "")
    }

    private func send(_ answer: String) {
        let a = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !sending, let rid = item.kind.requestId else { return }
        sending = true
        Task {
            let sent = await store.respondUserInput(threadId: threadId, requestId: rid, answer: a)
            // Refused or never received (daemon stopped, connection lost): the answer stays for a retry.
            if sent {
                text = ""
                focused = false
            }
            await onDone()
            sending = false
        }
    }
}

/// Round Liquid Glass button (iOS 26), a material before.
private struct ChildQuestionGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(.regularMaterial, in: Circle())
        }
    }
}
