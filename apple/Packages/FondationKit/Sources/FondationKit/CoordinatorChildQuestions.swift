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

/// What became of an answer.
enum ChildAnswerResult: Equatable {
    /// The daemon has it.
    case sent
    /// It did not arrive, or the daemon refused it: the words of the card, nil when the store says it itself.
    case kept(String?)
}

/// The answers of a card. Each goes to the sub-agent that asked, whatever is on screen when it leaves.
@MainActor
enum ChildAnswer {
    static func send(_ text: String, to entry: ChildRequestEntry, question: UserInputQuestionDTO?, _ store: FondationStoreViewModel) async -> ChildAnswerResult {
        guard let rid = entry.item.kind.requestId else { return .kept(nil) }
        guard let question else { return await plain(text, entry, rid, store) }
        return result(await store.respondUserInput(threadId: entry.threadId, requestId: rid, answers: [question.id: .text(text)]))
    }

    static func send(_ answers: [String: UserInputAnswerDTO], to entry: ChildRequestEntry, _ store: FondationStoreViewModel) async -> ChildAnswerResult {
        guard let rid = entry.item.kind.requestId else { return .kept(nil) }
        guard isPlain(entry) else { return result(await store.respondUserInput(threadId: entry.threadId, requestId: rid, answers: answers)) }
        guard let answer = PendingUserInput.plainAnswer(answers, options: entry.item.kind.options ?? []) else { return .kept(nil) }
        return await plain(answer, entry, rid, store)
    }

    static func dismiss(_ entry: ChildRequestEntry, _ store: FondationStoreViewModel) async -> ChildAnswerResult {
        guard let rid = entry.item.kind.requestId else { return .kept(nil) }
        guard isPlain(entry) else { return result(await store.dismissUserInput(threadId: entry.threadId, requestId: rid)) }
        return await plain("", entry, rid, store)
    }

    static func isPlain(_ entry: ChildRequestEntry) -> Bool { (entry.item.kind.questions ?? []).isEmpty }

    /// A failure shows as the store's own notice.
    private static func plain(_ text: String, _ entry: ChildRequestEntry, _ rid: String, _ store: FondationStoreViewModel) async -> ChildAnswerResult {
        await store.respondUserInput(threadId: entry.threadId, requestId: rid, answer: text) ? .sent : .kept(nil)
    }

    private static func result(_ error: String?) -> ChildAnswerResult { error.map { .kept($0) } ?? .sent }
}

/// Who asks, and which of the requests that wait this one is.
struct ChildRequestHeader: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let place: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .textFont(14, weight: .bold)
                .foregroundStyle(FStyle.fg(scheme))
                .frame(maxWidth: .infinity, alignment: .leading)
            if let place {
                Text(place)
                    .textFont(13, weight: .medium)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .accessibilityLabel("Request \(place)")
                    .accessibilityIdentifier("fd.child.place")
            }
        }
    }
}

/// A sub-agent's question, as a row or as a form.
struct ChildQuestionView: View {
    let store: FondationStoreViewModel
    let entry: ChildRequestEntry
    var place: String?
    @Binding var text: String
    @Binding var drafts: [String: PendingUserInputDraft]
    let onEnd: (Bool) async -> Void

    var body: some View {
        switch ChildQuestion.of(entry.item) {
        case .row(let question)?:
            ChildQuestionRow(store: store, entry: entry, place: place, question: question, text: $text, onEnd: onEnd)
        case .form(let questions)?:
            ChildQuestionForm(store: store, entry: entry, place: place, questions: questions, drafts: $drafts, onEnd: onEnd)
        case nil: EmptyView()
        }
    }
}

private struct ChildQuestionForm: View {
    let store: FondationStoreViewModel
    let entry: ChildRequestEntry
    let place: String?
    let questions: [UserInputQuestionDTO]
    @Binding var drafts: [String: PendingUserInputDraft]
    /// Whether the daemon has the answer.
    let onEnd: (Bool) async -> Void
    @State private var active = 0
    @State private var responding = false
    @State private var error: String?

    #if os(macOS)
    private static let layout = QuestionFormLayout.mac
    #else
    private static let layout = QuestionFormLayout.phone
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ChildRequestHeader(title: ChildQuestionRow.asks(entry.title), place: place)
            if questions.count > 1 { QuestionStepTitle(count: questions.count, index: active, layout: Self.layout) }
            QuestionFormCard(questions: questions, drafts: $drafts, active: $active, layout: Self.layout,
                             responding: responding, error: error, dismissible: ChildAnswer.isPlain(entry) || entry.item.kind.dismissible == true,
                             onSubmit: { submit($0) }, onDismiss: { dismiss() })
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .e2eMarker("fd.child.form", value: entry.item.kind.requestId ?? "")
    }

    private func submit(_ answers: [String: UserInputAnswerDTO]) {
        run { await ChildAnswer.send(answers, to: entry, store) }
    }

    private func dismiss() {
        run { await ChildAnswer.dismiss(entry, store) }
    }

    /// One answer per request: a second tap before the redraw could send it twice.
    private func run(_ send: @escaping () async -> ChildAnswerResult) {
        guard !responding else { return }
        responding = true
        error = nil
        Task {
            let result = await send()
            if case .kept(let words) = result { error = words }
            await onEnd(result == .sent)
            responding = false
        }
    }
}

struct ChildQuestionRow: View {
    @Environment(\.colorScheme) private var scheme
    let store: FondationStoreViewModel
    let entry: ChildRequestEntry
    let place: String?
    let question: UserInputQuestionDTO?
    @Binding var text: String
    /// Whether the daemon has the answer.
    let onEnd: (Bool) async -> Void
    @State private var sending = false
    @State private var error: String?
    @FocusState private var focused: Bool

    static func asks(_ title: String) -> String { "\(AgentRunText.cleanTitle(title, role: nil)) asks" }

    private var item: TurnItem { entry.item }
    private var options: [UserInputOptionDTO] {
        question?.options ?? (item.kind.options ?? []).map { UserInputOptionDTO(label: $0, value: $0) }
    }
    private var takesText: Bool { question?.allowsCustomAnswer != false || options.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ChildRequestHeader(title: Self.asks(entry.title), place: place)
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
                        .fieldHeightFollowsTextSize()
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
                    .accessibilityLabel("Send answer to \(entry.title)")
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
        guard !a.isEmpty, !sending else { return }
        sending = true
        error = nil
        Task {
            let result = await ChildAnswer.send(a, to: entry, question: question, store)
            // Refused or never received (daemon stopped, connection lost): the answer stays for a retry.
            if case .kept(let words) = result { error = words } else { focused = false }
            await onEnd(result == .sent)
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
