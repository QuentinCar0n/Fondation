import FondationWidgetCore
import SwiftUI

// A `chat_updates` item of the main chat (#28): one line per chat that needs the person, stopped,
// failed or finished. The line opens the chat. A decision that waits is answered above the composer
// (MainChatRequests.swift): a card in an entry left the screen with the next news.

struct MainChatUpdatesRow: View {
    let item: TurnItem
    let callbacks: TurnItemCallbacks

    var body: some View {
        let updates = item.kind.updates?.all ?? []
        let named = MainChatWords.sameTitle(updates.map { ($0.threadId, $0.title) })
        VStack(alignment: .leading, spacing: 2) {
            ForEach(updates) { update in
                MainChatUpdateView(update: update, namesProject: named.contains(update.title),
                                   onOpen: { callbacks.onOpenChildThread(update.threadId) })
            }
            if let more = item.kind.more, more > 0 {
                MainChatLiveButton { Text("\(more) more") }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .e2eMarker("fd.mainChat.updates", value: item.id)
    }
}

private struct MainChatUpdateView: View {
    let update: ChatUpdateDTO
    let namesProject: Bool
    let onOpen: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            MainChatLine(status: update.status, title: update.title, project: namesProject ? update.projectName : nil,
                         detail: update.words, dim: update.clearedAtMs != nil, spoken: spoken, action: onOpen)
                .accessibilityIdentifier("fd.mainChat.update")
            MainChatRefs(refs: update.refs, threadId: update.threadId)
        }
    }

    private var spoken: String {
        [update.title, update.projectName, update.spokenState, update.words ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

extension ChatUpdateDTO {
    var status: FStatus {
        if happened == .needsDecision || happened == .blocked, clearedAtMs != nil { return .done }
        return switch happened {
        case .needsDecision: .needsYou
        case .blocked: .paused
        case .failed: .failed
        case .finished: .done
        case .other: .idle
        }
    }

    var spokenState: String {
        if clearedAtMs != nil { return "Done" }
        return switch happened {
        case .needsDecision: "Needs you"
        case .blocked: "Blocked"
        case .failed: "Failed"
        case .finished: "Finished"
        case .other: ""
        }
    }

    /// What the line says after the name of the chat.
    var words: String? {
        if let decision { return MainChatWords.ask(decision) }
        if happened == .blocked, clearedAtMs == nil, let resetAtMs { return MainChatWords.resets(resetAtMs) }
        if happened == .failed { return MainChatWords.failure(detail) }
        return detail.flatMap { $0.isEmpty ? nil : Self.unmarked($0) }
    }

    /// The start of an answer on one line: its bold and code marks would show as stars and ticks.
    static func unmarked(_ text: String) -> String {
        text.replacing(/\*\*(.+?)\*\*/) { $0.output.1 }.replacing(/`([^`]+)`/) { $0.output.1 }
    }
}

extension MainChatWords {
    /// Why a chat failed, on one line. The daemon cuts long details: what is left of a JSON body says nothing.
    static func failure(_ detail: String?) -> String? {
        guard let said = HumanErrors.cause(from: detail ?? "") else { return nil }
        return said.hasPrefix("{") || said.hasPrefix("[") ? "The provider returned an error." : said
    }

    /// The question, and what it is about when that is a command.
    static func ask(_ decision: ChatDecisionDTO) -> String? {
        let text = SecretApprovalID.matches(decision.requestId) ? SecretApprovalWords.short(decision.question)
            : decision.command ?? decision.question
        return text.isEmpty ? nil : text
    }

    static func resets(_ ms: Int64) -> String {
        "Resets \(TimestampFormat.current.time(Date(timeIntervalSince1970: Double(ms) / 1000)))"
    }

    /// Titles two different chats have: their line then names the project too.
    static func sameTitle(_ chats: [(id: String, title: String)]) -> Set<String> {
        let ids = Dictionary(grouping: chats, by: \.title).mapValues { Set($0.map(\.id)).count }
        return Set(ids.filter { $0.value > 1 }.keys)
    }
}

/// One line for one chat: its state by shape and color, its name, what it says. All of it is another
/// chat's text: shown as it is, no Markdown, no links.
struct MainChatLine: View {
    let status: FStatus?
    let title: String
    var project: String?
    var detail: String?
    var dim = false
    var trailing: String?
    let spoken: String
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    #if os(iOS)
    @TextSize private var size: CGFloat = 16
    private static let height: CGFloat = 44
    #else
    @TextSize private var size: CGFloat = 14
    private static let height: CGFloat = 32
    #endif

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let status {
                    Image(systemName: status.symbol)
                        .font(.system(size: size - 2, weight: .medium))
                        .foregroundStyle(dim ? FStyle.textDim(scheme) : status.color)
                        .frame(width: size + 4)
                }
                text
                    .lineLimit(typeSize.isAccessibilitySize ? 4 : 1)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let trailing {
                    Text(trailing)
                        .font(.system(size: size - 2)).monospacedDigit()
                        .foregroundStyle(FStyle.textDim(scheme))
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            .padding(.vertical, 6)
            .frame(minHeight: Self.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .accessibilityHint("Opens the chat")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
    }

    private var text: Text {
        let name = Text(verbatim: title).fontWeight(.medium).foregroundStyle(dim ? FStyle.textMuted(scheme) : FStyle.fg(scheme))
        let rest = [project, detail].compactMap { $0 }.filter { !$0.isEmpty }
        guard !rest.isEmpty else { return name.font(.system(size: size)) }
        let more = Text(verbatim: rest.joined(separator: ", ")).foregroundStyle(FStyle.textMuted(scheme))
        return Text("\(name)  \(more)").font(.system(size: size))
    }
}

extension EnvironmentValues {
    /// The request sits in a panel that has the surface, the edges and the button to fold it: its card
    /// takes the whole width and draws no frame of its own.
    @Entry var requestCardFills = false
}

/// The frame of a request card in its own chat. In a panel (`requestCardFills`) the panel is the frame.
struct RequestCardFrame: ViewModifier {
    let padding: CGFloat
    let border: Color
    var lineWidth: CGFloat = 1
    @Environment(\.colorScheme) private var scheme
    @Environment(\.requestCardFills) private var fills

    @ViewBuilder func body(content: Content) -> some View {
        if fills {
            content.frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            content
                .padding(padding)
                .background(FondationPalette.surfaceCard(scheme))
                .overlay(shape.strokeBorder(border, lineWidth: lineWidth))
                .clipShape(shape)
        }
    }
}

/// The request of another chat, drawn by the card its own chat uses. The answer goes to that chat.
struct MainChatRequestCard: View {
    let item: TurnItem
    let store: FondationStoreViewModel

    var body: some View {
        Group {
            #if os(macOS)
            if item.kind.type == "user_input_request" {
                MainChatQuestionForm(item: item, store: store)
            } else {
                card
            }
            #else
            if item.kind.type == "proposed_plan" {
                MainChatPlanCard(item: item, callbacks: Self.callbacks(store, threadId: item.threadId))
            } else {
                card
            }
            #endif
        }
        .environment(\.requestCardFills, true)
    }

    private var card: some View {
        TurnItemRow(item: item, callbacks: Self.callbacks(store, threadId: item.threadId))
    }

    static func callbacks(_ store: FondationStoreViewModel, threadId: String) -> TurnItemCallbacks {
        TurnItemCallbacks(
            onApprove: { id, mode, note in
                #if os(iOS)
                Haptics.play(.approval(mode: mode))
                #endif
                Task { await store.respondApproval(threadId: threadId, requestId: id, mode: mode, feedback: note) }
            },
            onAnswerQuestion: { id, answer in Task { await store.respondUserInput(threadId: threadId, requestId: id, answer: answer) } },
            onApprovePlan: { id, approved, note in Task { await store.approvePlan(threadId: threadId, itemId: id, approved: approved, feedback: note) } },
            onOpenChildThread: { MainChatCenter.shared.openChat($0) },
            onRequestAction: { action in Task { await store.respond(to: action, threadId: threadId) } },
            onRequestActionChecked: { await store.respondChecked(to: $0, threadId: threadId) }
        )
    }
}

#if os(iOS)
/// A plan of another chat on iPhone and iPad, where a chat's own plan is answered from its composer:
/// the plan with the two answers of the Mac's card.
struct MainChatPlanCard: View {
    let item: TurnItem
    let callbacks: TurnItemCallbacks
    @State private var sent = false
    @Environment(\.colorScheme) private var scheme

    private var markdown: String { item.kind.markdown ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(MobilePlanText.title(markdown) ?? item.kind.title ?? "Proposed plan")
                .textFont(16, weight: .bold)
                .foregroundStyle(MThread.fg(scheme))
                .accessibilityAddTraits(.isHeader)
            MarkdownView(MobilePlanText.stripTitle(markdown), textSize: 15, onOpenFile: callbacks.onOpenFile)
            HStack(spacing: 8) {
                MThreadButton(label: "Revise", disabled: sent) { answer(false) }
                    .accessibilityIdentifier("fd.plan.revise")
                MThreadButton(label: "Approve and run", tone: .primary, disabled: sent) { answer(true) }
                    .accessibilityIdentifier("fd.plan.approve")
            }
        }
        .mThreadCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fd.plan.card") // E2E contract
    }

    private func answer(_ approved: Bool) {
        guard !sent else { return }
        sent = true
        callbacks.onApprovePlan(item.id, approved, approved ? nil : "Adjust the plan")
    }
}
#endif

#if os(macOS)
/// A question of another chat on the Mac, where a chat's own questions sit in its composer's drawer:
/// the same form, on the panel.
struct MainChatQuestionForm: View {
    let item: TurnItem
    let store: FondationStoreViewModel
    @State private var drafts: [String: PendingUserInputDraft] = [:]
    @State private var active = 0
    @State private var responding = false
    @State private var error: String?

    private var plain: Bool { (item.kind.questions ?? []).isEmpty }
    private var questions: [UserInputQuestionDTO] {
        guard plain else { return item.kind.questions ?? [] }
        return [PendingUserInput.plainQuestion(prompt: item.kind.prompt ?? "", options: item.kind.options ?? [],
                                               multiSelect: item.kind.multiSelect == true)]
    }

    var body: some View {
        QuestionFormCard(questions: questions, drafts: $drafts, active: $active, layout: .mac,
                         responding: responding, error: error, dismissible: plain || item.kind.dismissible == true,
                         onSubmit: { submit($0) }, onDismiss: { dismiss() })
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .e2eMarker("fd.question.card", value: item.kind.requestId ?? "")
    }

    private func submit(_ answers: [String: UserInputAnswerDTO]) {
        let text = plain ? PendingUserInput.plainAnswer(answers, options: item.kind.options ?? []) : nil
        if plain, text == nil { return }
        send { id in
            if let text { return await store.respondUserInput(threadId: item.threadId, requestId: id, answer: text) ? nil : "Could not submit answers." }
            return await store.respondUserInput(threadId: item.threadId, requestId: id, answers: answers)
        }
    }

    private func dismiss() {
        send { id in
            if plain { return await store.respondUserInput(threadId: item.threadId, requestId: id, answer: "") ? nil : "Could not submit answers." }
            return await store.dismissUserInput(threadId: item.threadId, requestId: id)
        }
    }

    /// One answer per request. The daemon then clears the entry and the card leaves with it.
    private func send(_ answer: @escaping (String) async -> String?) {
        guard !responding, let id = item.kind.requestId else { return }
        responding = true
        error = nil
        Task {
            error = await answer(id)
            if error != nil { responding = false }
        }
    }
}
#endif

/// Files and pages the finished turn made, on the cards of their own chat. Nothing is copied.
private struct MainChatRefs: View {
    let refs: [ChatRefDTO]
    let threadId: String
    @Environment(\.timelineStore) private var store

    var body: some View {
        let host = store?.baseURL ?? URL(string: "http://127.0.0.1:0")!
        ForEach(refs.filter { !$0.media.isEmpty }) { ref in
            MediaCards(files: ref.media.compactMap { MediaFile($0, base: host) }, name: ref.title, id: ref.itemId)
                .padding(.leading, 26)
                .accessibilityElement(children: .contain)
                .e2eMarker("fd.message.media", value: ref.itemId)
        }
        MainChatArtifacts(refs: refs.filter { $0.artifact != nil }, threadId: threadId)
    }
}
