// Demande à plusieurs questions (T3 apps/mobile PendingUserInputCard.tsx avec `questions`) :
// en-tête par question, options avec description, cases à cocher pour `multiSelect`, champ libre
// sauf `allowCustomAnswer == false`, "Submit answers" actif quand `PendingUserInput.answers` répond,
// "Dismiss without answering" si la demande est refusable. Tailles en styles de texte (Dynamic Type).
#if os(iOS)
import SwiftUI
import UIKit

struct MobileUserInputFormCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.timelineStore) private var store
    @Environment(\.timelineCanOperateThread) private var canOperate
    let item: TurnItem
    @State private var drafts: [String: PendingUserInputDraft] = [:]
    @State private var collapsed = false
    @State private var responding = false
    @State private var error: String?

    private var questions: [UserInputQuestionDTO] { item.kind.questions ?? [] }
    private var answers: [String: UserInputAnswerDTO]? { PendingUserInput.answers(questions, drafts) }
    private var countLabel: String { questions.count == 1 ? "1 question" : "\(questions.count) questions" }

    var body: some View {
        if item.kind.answer != nil {
            history
        } else if collapsed {
            collapsedBar
        } else {
            card
        }
    }

    // MARK: Historique (QuestionAnswerHistory)

    private var history: some View {
        let saved = item.kind.answers ?? [:]
        return VStack(alignment: .leading, spacing: 10) {
            if saved.isEmpty {
                Text(item.kind.prompt ?? "").font(.subheadline).foregroundStyle(MT3.secondaryFg(scheme))
                Text("Dismissed").font(.callout).foregroundStyle(MT3.fg(scheme))
            }
            ForEach(questions) { q in
                if let a = saved[q.id] {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(q.question).font(.subheadline).foregroundStyle(MT3.secondaryFg(scheme))
                        Text(a.display).font(.callout).foregroundStyle(MT3.fg(scheme))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .mt3Card()
    }

    // MARK: Barre repliée

    private var collapsedBar: some View {
        HStack(spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.2)) { collapsed = false } } label: {
                HStack(spacing: 8) {
                    Text("USER INPUT NEEDED").font(.caption2.weight(.bold)).tracking(1.1)
                        .foregroundStyle(MT3.secondaryFg(scheme))
                    Text(countLabel).font(.footnote).foregroundStyle(MT3.tertiaryFg(scheme))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up").font(.footnote.weight(.semibold))
                        .foregroundStyle(MT3.secondaryFg(scheme))
                }
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(MT3PressStyle())
            .accessibilityLabel("Expand user input, \(countLabel)")
            stopButton
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .padding(.vertical, 2)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(MT3.border(scheme), lineWidth: 1))
    }

    /// T3 `stopButton` (ControlPill danger) : arrête le fil depuis la carte.
    private var stopButton: some View {
        Button {
            guard let store else { return }
            let tid = item.threadId
            Task { await store.cancelRun(threadId: tid) }
        } label: {
            Image(systemName: "stop.fill").font(.footnote)
                .foregroundStyle(MT3.dangerFg(scheme))
                .frame(width: 32, height: 32)
                .background(MT3.danger(scheme), in: Circle())
        }
        .buttonStyle(MT3PressStyle())
        .disabled(!canOperate)
        .accessibilityLabel("Stop")
    }

    // MARK: Carte

    private var card: some View {
        let live = MobileThreadCards.isLive(item, store)
        let locked = responding || !live || !canOperate
        return VStack(alignment: .leading, spacing: 12) {
            if !live { MobileRequestGoneNotice() }
            HStack(alignment: .top, spacing: 8) {
                Button { withAnimation(.easeOut(duration: 0.2)) { collapsed = true } } label: {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("USER INPUT NEEDED").font(.caption2.weight(.bold)).tracking(1.1)
                                .foregroundStyle(MT3.secondaryFg(scheme))
                            Text("Fill in the pending answers").font(.headline).foregroundStyle(MT3.fg(scheme))
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
                            .foregroundStyle(MT3.secondaryFg(scheme))
                            .frame(width: 32, height: 32)
                            .background(MT3.grouped(scheme), in: Circle())
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(MT3PressStyle())
                .accessibilityLabel("Collapse user input")
                stopButton
            }

            ForEach(questions) { q in question(q, locked: locked) }

            if let error {
                Text(error).font(.footnote).foregroundStyle(MT3.dangerFg(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            MT3Button(label: "Submit answers", tone: answers != nil ? .primary : .secondary,
                      disabled: locked || answers == nil) { submit() }
            if item.kind.dismissible == true {
                MT3Button(label: "Dismiss without answering", tone: .text, disabled: responding) { dismiss() }
            }
            if !canOperate {
                Text("This connection cannot submit answers.")
                    .font(.caption).foregroundStyle(MT3.tertiaryFg(scheme))
            }
        }
        .mt3Card()
    }

    @ViewBuilder private func question(_ q: UserInputQuestionDTO, locked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !q.header.isEmpty {
                Text(q.header.uppercased()).font(.caption.weight(.bold)).tracking(1)
                    .foregroundStyle(MT3.tertiaryFg(scheme))
            }
            MarkdownView(q.question, fontSize: 16)
            if q.multiSelect {
                Text(hint(q)).font(.footnote).foregroundStyle(MT3.secondaryFg(scheme))
            }
            ForEach(q.options, id: \.self) { opt in option(q, opt, locked: locked) }
            if q.allowsCustomAnswer {
                TextField(q.options.isEmpty ? "Your answer" : "Or type a custom answer", text: Binding(
                    get: { drafts[q.id]?.customAnswer ?? q.initialAnswer ?? "" },
                    set: { drafts[q.id] = PendingUserInput.setCustom(q, drafts[q.id], $0) }
                ), axis: .vertical)
                .font(.callout)
                .lineLimit(1...5)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(MT3.grouped(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .disabled(locked)
            }
        }
        .padding(.top, 4)
    }

    /// "Select all that apply", ou le minimum demandé (T3 `minSelections`).
    private func hint(_ q: UserInputQuestionDTO) -> String {
        if let n = q.minSelections, n > 1 { return "Select at least \(n)" }
        return "Select all that apply"
    }

    private func option(_ q: UserInputQuestionDTO, _ opt: UserInputOptionDTO, locked: Bool) -> some View {
        let on = PendingUserInput.isSelected(q, drafts[q.id], opt.answerValue)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            drafts[q.id] = PendingUserInput.toggle(q, drafts[q.id], opt.answerValue)
            error = nil
        } label: {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(opt.label).font(.callout.weight(.semibold))
                        .foregroundStyle(on ? MT3.fg(scheme) : MT3.secondaryLabel(scheme))
                    if let d = opt.shownDescription {
                        Text(d).font(.subheadline).foregroundStyle(MT3.secondaryFg(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: q.multiSelect ? (on ? "checkmark.square.fill" : "square") : (on ? "checkmark.circle.fill" : "circle"))
                    .font(.body)
                    .foregroundStyle(on ? MT3.primaryText(scheme) : MT3.tertiaryFg(scheme))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 48)
            .background(on ? MT3.primary(scheme).opacity(0.1) : MT3.grouped(scheme), in: shape)
            .overlay(shape.stroke(on ? MT3.primary(scheme) : MT3.border(scheme), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(MT3PressStyle())
        .disabled(locked)
        .accessibilityLabel(opt.shownDescription.map { "\(opt.label), \($0)" } ?? opt.label)
        // T3 : rôle "checkbox" en choix multiples, "radio" sinon.
        .accessibilityValue(q.multiSelect ? (on ? "checked" : "unchecked") : "")
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    private func submit() {
        guard let store, let reqId = item.kind.requestId, let answers else { return }
        responding = true
        error = nil
        Task { @MainActor in
            error = await store.respondUserInput(threadId: item.threadId, requestId: reqId, answers: answers)
            responding = false
        }
    }

    private func dismiss() {
        guard let store, let reqId = item.kind.requestId else { return }
        responding = true
        Task { @MainActor in
            error = await store.dismissUserInput(threadId: item.threadId, requestId: reqId)
            responding = false
        }
    }
}
#endif
