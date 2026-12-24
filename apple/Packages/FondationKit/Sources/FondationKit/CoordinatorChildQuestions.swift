// Coordinator chats, issue #12: a sub-agent's question shows above the parent chat's composer,
// next to its approvals ("Fix login tests asks"), and is answered in place: an option, or a typed
// answer sent with the round send button. Claude and Codex always send a list of questions: one
// simple choice is the same row, and the rest is the form of the chat (QuestionFormCard). A secret
// or a feedback request still opens the agent's own chat. The same row on the Mac, iPhone and iPad.
import SwiftUI

/// How a sub-agent's question is answered in the parent chat.
enum ChildQuestion: Equatable {
    /// One tap on an option, or a typed answer. `question`: sent by its id, nil for a plain question.
    case row(question: UserInputQuestionDTO?)
    /// Several questions, several choices, or options that need their description to be chosen.
    case form([UserInputQuestionDTO])

    static func of(_ item: TurnItem) -> ChildQuestion? {
        guard item.kind.type == "user_input_request", item.kind.answer == nil, item.kind.requestId != nil else { return nil }
        let questions = item.kind.questions ?? []
        guard let one = questions.first else {
            guard item.kind.multiSelect == true else { return .row(question: nil) }
            return .form([PendingUserInput.plainQuestion(prompt: item.kind.prompt ?? "", options: item.kind.options ?? [], multiSelect: true)])
        }
        let simple = questions.count == 1 && !one.multiSelect && one.initialAnswer == nil
            && one.options.allSatisfy { $0.shownDescription == nil && $0.preview == nil }
        return simple ? .row(question: one) : .form(questions)
    }
}

/// A sub-agent's question, as a row or as a form.
struct ChildQuestionView: View {
    let store: FondationStoreViewModel
    let entry: ChildRequestEntry
    let onDone: () async -> Void

    var body: some View {
        switch ChildQuestion.of(entry.item) {
        case .row(let question)?:
            ChildQuestionRow(store: store, threadId: entry.threadId, title: entry.title, item: entry.item,
                             question: question, onDone: onDone)
        case .form(let questions)?:
            ChildQuestionForm(store: store, entry: entry, questions: questions, onDone: onDone)
        case nil: EmptyView()
        }
    }
}

private struct ChildQuestionForm: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let entry: ChildRequestEntry
    let questions: [UserInputQuestionDTO]
    let onDone: () async -> Void
    @State private var drafts: [String: PendingUserInputDraft] = [:]
    @State private var active = 0
    @State private var responding = false
    @State private var error: String?

    #if os(macOS)
    private static let layout = QuestionFormLayout.mac
    #else
    private static let layout = QuestionFormLayout.phone
    #endif

    private var plain: Bool { (entry.item.kind.questions ?? []).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ChildQuestionRow.asks(entry.title))
                .textFont(14, weight: .bold)
                .foregroundStyle(FStyle.fg(scheme))
            if questions.count > 1 { QuestionStepTitle(count: questions.count, index: active, layout: Self.layout) }
            QuestionFormCard(questions: questions, drafts: $drafts, active: $active, layout: Self.layout,
                             responding: responding, error: error, dismissible: plain || entry.item.kind.dismissible == true,
                             onSubmit: { submit($0) }, onDismiss: { dismiss() })
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .e2eMarker("fd.child.form", value: entry.item.kind.requestId ?? "")
    }

    private func submit(_ answers: [String: UserInputAnswerDTO]) {
        run { rid in
            guard plain else { return await store.respondUserInput(threadId: entry.threadId, requestId: rid, answers: answers) }
            guard let answer = PendingUserInput.plainAnswer(answers, options: entry.item.kind.options ?? []) else { return nil }
            // A failure shows as the store's own notice.
            _ = await store.respondUserInput(threadId: entry.threadId, requestId: rid, answer: answer)
            return nil
        }
    }

    private func dismiss() {
        run { rid in
            guard plain else { return await store.dismissUserInput(threadId: entry.threadId, requestId: rid) }
            _ = await store.respondUserInput(threadId: entry.threadId, requestId: rid, answer: "")
            return nil
        }
    }

    /// One answer per request: a second tap before the redraw could send it twice.
    private func run(_ send: @escaping (String) async -> String?) {
        guard !responding, let rid = entry.item.kind.requestId else { return }
        responding = true
        error = nil
        Task {
            error = await send(rid)
            await onDone()
            responding = false
        }
    }
}

struct ChildQuestionRow: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let threadId: String
    let title: String
    let item: TurnItem
    var question: UserInputQuestionDTO?
    let onDone: () async -> Void
    @State private var text = ""
    @State private var sending = false
    @State private var error: String?
    @FocusState private var focused: Bool

    static func asks(_ title: String) -> String { "\(AgentRunText.cleanTitle(title, role: nil)) asks" }

    private var options: [UserInputOptionDTO] {
        question?.options ?? (item.kind.options ?? []).map { UserInputOptionDTO(label: $0, value: $0) }
    }
    private var takesText: Bool { question?.allowsCustomAnswer != false || options.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.asks(title))
                .textFont(14, weight: .bold)
                .foregroundStyle(FStyle.fg(scheme))
            Text(question?.question ?? item.kind.prompt ?? "")
                .textFont(15)
                .foregroundStyle(FStyle.fg(scheme))
                .fixedSize(horizontal: false, vertical: true)
            if !options.isEmpty {
                VStack(spacing: 6) {
                    ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                        Button { send(option.answerValue) } label: {
                            Text(option.label)
                                .textFont(15, weight: .medium)
                                .padding(.vertical, 8) // two lines of large text keep off the edge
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
            if takesText {
                HStack(spacing: 8) {
                    TextField(options.isEmpty ? "Answer" : "Or type an answer", text: $text, axis: .vertical)
                        .textFont(15)
                        .textFieldStyle(.plain)
                        .lineLimit(1...4)
                        .focused($focused)
                        .submitLabel(.send)
                        .onSubmit { send(text) }
                        .padding(.horizontal, 14).padding(.vertical, 11)
                        .background(FStyle.fg(scheme).opacity(scheme == .dark ? 0.08 : 0.05), in: Capsule())
                        .accessibilityIdentifier("fd.child.question.field")
                    Button { send(text) } label: {
                        Image(systemName: "arrow.up")
                            .glyphFont(16, weight: .semibold)
                            .frame(width: 44, height: 44)
                            .modifier(ChildQuestionGlass())
                    }
                    .buttonStyle(.plain)
                    .disabled(sending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel("Send answer to \(title)")
                    .accessibilityIdentifier("fd.child.question.send")
                }
            }
            if let error {
                Text(error).textFont(13).foregroundStyle(FStyle.stop).fixedSize(horizontal: false, vertical: true)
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
        error = nil
        Task {
            let sent: Bool
            if let question {
                error = await store.respondUserInput(threadId: threadId, requestId: rid, answers: [question.id: .text(a)])
                sent = error == nil
            } else {
                sent = await store.respondUserInput(threadId: threadId, requestId: rid, answer: a)
            }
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
