// Question card of the iPhone / iPad timeline, for one question or several (Claude
// `AskUserQuestion`, Codex `requestUserInput`, a plain question of the agent): a header with the step,
// fold and Stop, then the shared `QuestionFormCard`, one question at a time. Once settled, a form
// becomes `QuestionFormSummary`.
#if os(iOS)
import SwiftUI
import UIKit

struct MobileUserInputFormCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store
    @Environment(\.timelineCanOperateThread) private var canOperate
    @Environment(\.questionAnswerField) private var answerField // [wave19] QuestionAttachments
    @Environment(\.requestCardFills) private var fills
    @TextSize private var promptSize: CGFloat = 16
    let item: TurnItem
    var callbacks = TurnItemCallbacks()
    @State private var drafts: [String: PendingUserInputDraft] = [:]
    @State private var active = 0
    @State private var collapsed = false
    @State private var responding = false
    @State private var error: String?

    /// A plain question (prompt and options, no `questions`) reads as a form of one question.
    private var plain: Bool { (item.kind.questions ?? []).isEmpty }
    private var questions: [UserInputQuestionDTO] {
        guard plain else { return item.kind.questions ?? [] }
        return [PendingUserInput.plainQuestion(prompt: item.kind.prompt ?? "", options: item.kind.options ?? [],
                                               multiSelect: item.kind.multiSelect == true)]
    }
    /// A plain question of several lines (a list, code) is drawn as a message; one line is the title.
    private var longPrompt: String? { item.kind.prompt.flatMap { plain && $0.contains("\n") ? $0 : nil } }
    private var stepText: String { QuestionStepTitle.text(count: questions.count, index: active) }
    private var uploading: Bool { plain && item.kind.requestId.map { QuestionAnswerAttachments.shared.isUploading($0) } ?? false }

    var body: some View {
        if item.kind.answer != nil {
            history.onAppear { AnswerDraftStore.shared.drop(item.kind.requestId) }
        } else if collapsed {
            collapsedBar
        } else {
            card
                // E2E contract (scripts/e2e-user/CONTRACT.md): pending question card.
                .accessibilityElement(children: .contain)
                .e2eMarker("fd.question.card", value: item.kind.requestId ?? "")
                // Half-written answers survive leaving the chat and a kill (#16).
                .onAppear { if drafts.isEmpty { drafts = AnswerDraftStore.shared.answers(item.kind.requestId) } }
                .onChange(of: drafts) { _, now in AnswerDraftStore.shared.keep(item.kind.requestId, now) }
        }
    }

    // MARK: Historique (QuestionAnswerHistory)

    /// Compact read-only record: header, question and the answer given (or Skipped / Closed).
    private var history: some View {
        QuestionFormSummary(item: item, layout: .phone)
    }

    // MARK: Folded bar

    private var collapsedBar: some View {
        HStack(spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.2)) { collapsed = false } } label: {
                HStack(spacing: 8) {
                    QuestionStepTitle(count: questions.count, index: active, layout: .phone)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up").font(.footnote.weight(.semibold))
                        .foregroundStyle(MThread.secondaryFg(scheme))
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(MThreadPressStyle())
            .accessibilityLabel("Show \(stepText.lowercased())")
            stopButton
        }
        .padding(.leading, 16)
        .padding(.trailing, 2)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(MThread.border(scheme), lineWidth: 1))
    }

    /// `stopButton` (ControlPill danger) : arrête le fil depuis la carte.
    @ViewBuilder private var stopButton: some View {
        if hasTurn { stop }
    }

    private var hasTurn: Bool {
        guard let page = store?.currentPage, page.thread.id == item.threadId else { return true }
        return page.thread.questionHasTurn
    }

    private var stop: some View {
        Button {
            guard let store else { return }
            let tid = item.threadId
            Task { await store.cancelRun(threadId: tid) }
        } label: {
            Image(systemName: "stop.fill").font(.footnote)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge) // stays in its circle
                .foregroundStyle(MThread.dangerFg(scheme))
                .frame(width: 32, height: 32)
                .background(MThread.danger(scheme), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(MThreadPressStyle())
        .disabled(!canOperate)
        .accessibilityLabel("Stop")
    }

    // MARK: Card

    private var card: some View {
        let live = MobileThreadCards.isLive(item, store)
        return VStack(alignment: .leading, spacing: 8) {
            if !live { MobileRequestGoneNotice() }
            if !fills {
                header
            } else if questions.count > 1 { // the panel folds it, and Stop is in the chat its title opens
                QuestionStepTitle(count: questions.count, index: active, layout: .phone)
            }

            QuestionFormCard(questions: questions, drafts: $drafts, active: $active, layout: .phone,
                             locked: !live || !canOperate || uploading, responding: responding, error: error,
                             dismissible: plain || item.kind.dismissible == true,
                             prompt: longPrompt.map { AnyView(MarkdownView($0, fontSize: promptSize)) },
                             answerField: freeField,
                             onSubmit: { submit($0) }, onDismiss: { dismiss() })
        }
        // A form waits for the daemon's reply itself; a plain answer goes through the app's action.
        .modifier(MThreadRespondingUnlock(responding: plain ? $responding : .constant(false), requestId: plain ? item.kind.requestId : nil, store: store))
        .mThreadCard()
    }

    private var header: some View {
        HStack(spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.2)) { collapsed = true } } label: {
                HStack(spacing: 8) {
                    QuestionStepTitle(count: questions.count, index: active, layout: .phone)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge) // stays in its circle
                        .foregroundStyle(MThread.secondaryFg(scheme))
                        .frame(width: 32, height: 32)
                        .background(MThread.grouped(scheme), in: Circle())
                        .frame(width: 44, height: 44)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(MThreadPressStyle())
            .accessibilityLabel("Hide \(stepText.lowercased())")
            stopButton
        }
        .padding(.trailing, -6)
    }

    /// The app's field with attachments: a plain question sends files with its answer, a form does not.
    private var freeField: (@MainActor (Binding<String>, Bool) -> AnyView)? {
        guard plain, let answerField, let requestId = item.kind.requestId else { return nil }
        let placeholder = QuestionFormCard.freeAnswerPlaceholder(questions[0])
        return { text, disabled in answerField(requestId, placeholder, text, disabled) }
    }

    /// One answer per request: a second tap before the redraw could send it twice (QU1).
    private func submit(_ answers: [String: UserInputAnswerDTO]) {
        guard !responding, let reqId = item.kind.requestId else { return }
        if plain {
            guard let answer = PendingUserInput.plainAnswer(answers, options: item.kind.options ?? []) else { return }
            Haptics.success()
            responding = true
            callbacks.onAnswerQuestion(reqId, answer)
            return
        }
        guard let store else { return }
        Haptics.success()
        responding = true
        error = nil
        Task { @MainActor in
            error = await store.respondUserInput(threadId: item.threadId, requestId: reqId, answers: answers)
            responding = false
        }
    }

    private func dismiss() {
        guard !responding, let reqId = item.kind.requestId else { return }
        if plain {
            responding = true
            callbacks.onAnswerQuestion(reqId, "")
            return
        }
        guard let store else { return }
        responding = true
        Task { @MainActor in
            error = await store.dismissUserInput(threadId: item.threadId, requestId: reqId)
            responding = false
        }
    }
}
#endif
