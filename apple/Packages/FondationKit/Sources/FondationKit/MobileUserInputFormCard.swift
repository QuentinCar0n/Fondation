// Demande à plusieurs questions (Claude
// `AskUserQuestion`, Codex `requestUserInput`) : en-tête repliable et Stop, puis le questionnaire
// partagé `QuestionFormCard` (une section par question, options radio ou cases, aperçu, champ
// "Other", Skip et Submit). Une fois réglée, la carte devient `QuestionFormSummary`.
#if os(iOS)
import SwiftUI
import UIKit

struct MobileUserInputFormCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store
    @Environment(\.timelineCanOperateThread) private var canOperate
    let item: TurnItem
    @State private var drafts: [String: PendingUserInputDraft] = [:]
    @State private var active = 0
    @State private var collapsed = false
    @State private var responding = false
    @State private var error: String?

    private var questions: [UserInputQuestionDTO] { item.kind.questions ?? [] }
    private var countLabel: String { questions.count == 1 ? "1 question" : "\(questions.count) questions" }

    var body: some View {
        if item.kind.answer != nil {
            history
        } else if collapsed {
            collapsedBar
        } else {
            card
                // E2E contract (scripts/e2e-user/CONTRACT.md): pending question card.
                .accessibilityElement(children: .contain)
                .e2eMarker("fd.question.card", value: item.kind.requestId ?? "")
        }
    }

    // MARK: Historique (QuestionAnswerHistory)

    /// Compact read-only record: header, question and the answer given (or Skipped / Closed).
    private var history: some View {
        QuestionFormSummary(item: item, layout: .phone)
    }

    // MARK: Barre repliée

    private var collapsedBar: some View {
        HStack(spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.2)) { collapsed = false } } label: {
                HStack(spacing: 8) {
                    Text("USER INPUT NEEDED").font(.caption2.weight(.bold)).tracking(1.1)
                        .foregroundStyle(MThread.secondaryFg(scheme))
                    Text(countLabel).font(.footnote).foregroundStyle(MThread.tertiaryFg(scheme))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up").font(.footnote.weight(.semibold))
                        .foregroundStyle(MThread.secondaryFg(scheme))
                }
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(MThreadPressStyle())
            .accessibilityLabel("Expand user input, \(countLabel)")
            stopButton
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .padding(.vertical, 2)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(MThread.border(scheme), lineWidth: 1))
    }

    /// `stopButton` (ControlPill danger) : arrête le fil depuis la carte.
    private var stopButton: some View {
        Button {
            guard let store else { return }
            let tid = item.threadId
            Task { await store.cancelRun(threadId: tid) }
        } label: {
            Image(systemName: "stop.fill").font(.footnote)
                .foregroundStyle(MThread.dangerFg(scheme))
                .frame(width: 32, height: 32)
                .background(MThread.danger(scheme), in: Circle())
        }
        .buttonStyle(MThreadPressStyle())
        .disabled(!canOperate)
        .accessibilityLabel("Stop")
    }

    // MARK: Carte

    private var card: some View {
        let live = MobileThreadCards.isLive(item, store)
        return VStack(alignment: .leading, spacing: 12) {
            if !live { MobileRequestGoneNotice() }
            HStack(alignment: .top, spacing: 8) {
                Button { withAnimation(.easeOut(duration: 0.2)) { collapsed = true } } label: {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("USER INPUT NEEDED").font(.caption2.weight(.bold)).tracking(1.1)
                                .foregroundStyle(MThread.secondaryFg(scheme))
                            Text(questions.count > 1 ? "\(questions.count) questions for you" : "A question for you")
                                .font(.headline).foregroundStyle(MThread.fg(scheme))
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
                            .foregroundStyle(MThread.secondaryFg(scheme))
                            .frame(width: 32, height: 32)
                            .background(MThread.grouped(scheme), in: Circle())
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(MThreadPressStyle())
                .accessibilityLabel("Collapse user input")
                stopButton
            }

            QuestionFormCard(questions: questions, drafts: $drafts, active: $active, layout: .phone,
                             locked: !live || !canOperate, responding: responding, error: error,
                             dismissible: item.kind.dismissible == true,
                             onSubmit: { submit($0) }, onDismiss: { dismiss() })
            if !canOperate {
                Text("This connection cannot submit answers.")
                    .font(.caption).foregroundStyle(MThread.tertiaryFg(scheme))
            }
        }
        .mThreadCard()
    }

    /// One answer per request: a second tap before the redraw could send it twice (QU1).
    private func submit(_ answers: [String: UserInputAnswerDTO]) {
        guard !responding, let store, let reqId = item.kind.requestId else { return }
        Haptics.success()
        responding = true
        error = nil
        Task { @MainActor in
            error = await store.respondUserInput(threadId: item.threadId, requestId: reqId, answers: answers)
            responding = false
        }
    }

    private func dismiss() {
        guard !responding, let store, let reqId = item.kind.requestId else { return }
        responding = true
        Task { @MainActor in
            error = await store.dismissUserInput(threadId: item.threadId, requestId: reqId)
            responding = false
        }
    }
}
#endif
