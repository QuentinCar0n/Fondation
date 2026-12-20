import SwiftUI

// Questionnaire laid out in one card (Claude Code `AskUserQuestion`, Codex `requestUserInput`):
// one section per question with its header chip, options as radio or checkbox rows with their
// description, the preview of the chosen option, an "Other" field, then Skip and Submit. Submit is
// enabled once every required question has an answer (`PendingUserInput.answers`). Shared by the
// Mac composer drawer and the iPhone / iPad timeline card; `QuestionFormSummary` is the read-only
// record once the form is answered, skipped or closed.

/// `answer` the daemon writes when a form is skipped (fondation_protocol::USER_INPUT_DISMISSED).
public let questionFormDismissedAnswer = "The user dismissed the question without answering."
/// `answer` of a form whose turn ended before it was answered (fondation_protocol::USER_INPUT_CLOSED).
public let questionFormClosedAnswer = "The question closed before it was answered."

public enum QuestionFormLayout: Sendable {
    /// Mac drawer: compact rows, number keys, hover.
    case mac
    /// iPhone / iPad: 48 pt rows, Dynamic Type sizes, system glass buttons.
    case phone
}

public struct QuestionFormCard: View {
    @Environment(\.colorScheme) private var scheme
    let questions: [UserInputQuestionDTO]
    @Binding var drafts: [String: PendingUserInputDraft]
    /// Question the keyboard acts on (number keys, the composer's text on the Mac).
    @Binding var active: Int
    let layout: QuestionFormLayout
    let locked: Bool
    let responding: Bool
    let error: String?
    let dismissible: Bool
    let onSubmit: ([String: UserInputAnswerDTO]) -> Void
    let onDismiss: () -> Void
    /// Whether an "Other" field has focus (the Mac drawer leaves number keys to it).
    var otherFocused: Binding<Bool>?
    @State private var hovered: String?
    @FocusState private var focusedOther: String?

    public init(questions: [UserInputQuestionDTO], drafts: Binding<[String: PendingUserInputDraft]>,
                active: Binding<Int>, layout: QuestionFormLayout, locked: Bool = false, responding: Bool = false,
                error: String? = nil, dismissible: Bool = true, otherFocused: Binding<Bool>? = nil,
                onSubmit: @escaping ([String: UserInputAnswerDTO]) -> Void, onDismiss: @escaping () -> Void) {
        self.questions = questions
        self._drafts = drafts
        self._active = active
        self.layout = layout
        self.locked = locked
        self.responding = responding
        self.error = error
        self.dismissible = dismissible
        self.otherFocused = otherFocused
        self.onSubmit = onSubmit
        self.onDismiss = onDismiss
    }

    private var phone: Bool { layout == .phone }
    private var answers: [String: UserInputAnswerDTO]? { PendingUserInput.answers(questions, drafts) }
    private var answeredCount: Int { questions.filter { PendingUserInput.answer($0, drafts[$0.id]) != nil }.count }

    public var body: some View {
        VStack(alignment: .leading, spacing: phone ? 20 : 14) {
            if questions.count > 1 { progress }
            ForEach(Array(questions.enumerated()), id: \.element.id) { i, q in
                section(i, q)
                if i < questions.count - 1 {
                    Rectangle().fill(FStyle.hairline(scheme)).frame(height: 1)
                }
            }
            if let error {
                Text(error)
                    .font(phone ? .footnote : .system(size: 12))
                    .foregroundStyle(FondationPalette.diffRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .onChange(of: focusedOther) { _, f in otherFocused?.wrappedValue = f != nil }
        .haptic(.select, trigger: drafts.mapValues(\.selectedOptionValues))
    }

    // MARK: Progress

    private var progress: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(Array(questions.enumerated()), id: \.element.id) { i, q in
                    let done = PendingUserInput.answer(q, drafts[q.id]) != nil
                    Capsule()
                        .fill(done ? FStyle.accent(scheme) : FStyle.fg(scheme).opacity(i == active ? 0.35 : 0.12))
                        .frame(width: i == active ? 18 : 8, height: 4)
                }
            }
            .accessibilityHidden(true)
            Text("\(answeredCount) of \(questions.count) answered")
                .font(phone ? .footnote : .system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(FStyle.fgMuted(scheme))
            Spacer(minLength: 0)
        }
    }

    // MARK: Question

    private func section(_ i: Int, _ q: UserInputQuestionDTO) -> some View {
        let draft = drafts[q.id]
        let isActive = i == active && !phone && questions.count > 1
        return VStack(alignment: .leading, spacing: phone ? 10 : 7) {
            HStack(spacing: 6) {
                if !q.header.isEmpty { QuestionHeaderChip(text: q.header, phone: phone) }
                if q.multiSelect && !q.options.isEmpty {
                    Text(q.minSelections.map { $0 > 1 ? "Select at least \($0)" : "Select all that apply" } ?? "Select all that apply")
                        .font(phone ? .footnote : .system(size: 11.5))
                        .foregroundStyle(FStyle.fgMuted(scheme))
                }
                Spacer(minLength: 0)
                if PendingUserInput.answer(q, draft) != nil {
                    Image(systemName: "checkmark.circle.fill")
                        .font(phone ? .footnote : .system(size: 12))
                        .foregroundStyle(FStyle.accent(scheme))
                        .accessibilityLabel("Answered")
                }
            }
            Text(markdown(q.question))
                .font(phone ? .body.weight(.semibold) : .system(size: 14, weight: .medium))
                .foregroundStyle(FStyle.fg(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            VStack(spacing: phone ? 8 : 2) {
                ForEach(Array(q.options.enumerated()), id: \.offset) { n, opt in
                    optionRow(i, n, q, opt, on: PendingUserInput.isSelected(q, draft, opt.answerValue), keyHint: isActive)
                }
            }
            if let preview = preview(q, draft) {
                QuestionOptionPreview(text: preview, phone: phone)
            }
            if q.allowsCustomAnswer { otherField(i, q) }
        }
        .padding(.leading, isActive ? 10 : 0)
        .overlay(alignment: .leading) {
            if isActive {
                Capsule().fill(FStyle.accent(scheme)).frame(width: 2).padding(.vertical, 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if !phone { active = i } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(q.header.isEmpty ? "Question \(i + 1)" : q.header)
    }

    /// Preview of the hovered option (Mac), else of the chosen one.
    private func preview(_ q: UserInputQuestionDTO, _ draft: PendingUserInputDraft?) -> String? {
        if let h = hovered, h.hasPrefix(q.id + "\u{1}"),
           let opt = q.options.first(where: { q.id + "\u{1}" + $0.answerValue == h }), let p = opt.preview {
            return p
        }
        return q.options.first { PendingUserInput.isSelected(q, draft, $0.answerValue) && $0.preview != nil }?.preview
    }

    private func optionRow(_ i: Int, _ n: Int, _ q: UserInputQuestionDTO, _ opt: UserInputOptionDTO,
                           on: Bool, keyHint: Bool) -> some View {
        let key = q.id + "\u{1}" + opt.answerValue
        let shape = RoundedRectangle(cornerRadius: phone ? 14 : 7, style: .continuous)
        return Button {
            active = i
            drafts[q.id] = PendingUserInput.toggle(q, drafts[q.id], opt.answerValue)
            if !q.multiSelect { advanceIfAnswered(from: i) }
        } label: {
            HStack(alignment: .top, spacing: phone ? 12 : 10) {
                QuestionChoiceMark(multi: q.multiSelect, on: on, phone: phone)
                    .padding(.top, phone ? 2 : 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(opt.label)
                        .font(phone ? .callout.weight(.semibold) : .system(size: 13, weight: .medium))
                        .foregroundStyle(FStyle.fg(scheme).opacity(on ? 1 : 0.85))
                    if let d = opt.shownDescription {
                        Text(d)
                            .font(phone ? .subheadline : .system(size: 12))
                            .foregroundStyle(FStyle.fgMuted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if opt.preview != nil {
                    Image(systemName: "eye")
                        .font(phone ? .footnote : .system(size: 10.5))
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .padding(.top, phone ? 3 : 2)
                        .accessibilityLabel("Has a preview")
                }
                if !phone && keyHint && n < 9 {
                    Text("\(n + 1)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .frame(width: 18, height: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(FStyle.pill(scheme)))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(FStyle.border(scheme)))
                }
            }
            .padding(.horizontal, phone ? 14 : 8)
            .padding(.vertical, phone ? 12 : 6)
            .frame(minHeight: phone ? 48 : nil)
            .background(shape.fill(on ? FStyle.accent(scheme).opacity(phone ? 0.12 : 0.10)
                                   : (phone ? FStyle.pill(scheme).opacity(0.55) : (hovered == key ? FStyle.pill(scheme) : .clear))))
            .overlay(shape.strokeBorder(on ? FStyle.accent(scheme).opacity(0.7) : (phone ? FStyle.border(scheme) : .clear), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(locked || responding)
        .onHover { hovered = $0 ? key : (hovered == key ? nil : hovered) }
        .accessibilityLabel(opt.shownDescription.map { "\(opt.label), \($0)" } ?? opt.label)
        .accessibilityValue(q.multiSelect ? (on ? "checked" : "unchecked") : "")
        .accessibilityAddTraits(on ? [.isSelected] : [])
        .accessibilityHint(!phone && n < 9 ? "Press \(n + 1)" : "")
    }

    private func otherField(_ i: Int, _ q: UserInputQuestionDTO) -> some View {
        let text = drafts[q.id]?.customAnswer ?? q.initialAnswer ?? ""
        let typed = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let shape = RoundedRectangle(cornerRadius: phone ? 14 : 7, style: .continuous)
        return HStack(spacing: phone ? 12 : 10) {
            Image(systemName: "pencil")
                .font(phone ? .callout : .system(size: 11))
                .foregroundStyle(typed ? FStyle.accent(scheme) : FStyle.fgMuted(scheme))
                .frame(width: phone ? 22 : 16)
            TextField(q.options.isEmpty ? "Your answer" : "Other…", text: Binding(
                get: { drafts[q.id]?.customAnswer ?? q.initialAnswer ?? "" },
                set: { drafts[q.id] = PendingUserInput.setCustom(q, drafts[q.id], $0); active = i }
            ), axis: .vertical)
            .textFieldStyle(.plain)
            .font(phone ? .callout : .system(size: 13))
            .lineLimit(1...4)
            .focused($focusedOther, equals: q.id)
            .onSubmit { advanceIfAnswered(from: i) }
            .disabled(locked || responding)
            .accessibilityLabel(q.options.isEmpty ? "Your answer" : "Other answer")
        }
        .padding(.horizontal, phone ? 14 : 8)
        .padding(.vertical, phone ? 12 : 6)
        .frame(minHeight: phone ? 48 : nil)
        .background(shape.fill(phone ? FStyle.pill(scheme).opacity(0.55) : FStyle.pill(scheme).opacity(0.6)))
        .overlay(shape.strokeBorder(typed ? FStyle.accent(scheme).opacity(0.7) : (phone ? FStyle.border(scheme) : .clear), lineWidth: 1))
    }

    /// Single choice picked or Other confirmed: the next unanswered question becomes the active one.
    private func advanceIfAnswered(from i: Int) {
        guard PendingUserInput.answer(questions[i], drafts[questions[i].id]) != nil else { return }
        if let next = Self.nextUnanswered(questions, drafts, after: i) { active = next }
    }

    /// First unanswered required question after `i` (wrapping), nil when all are answered.
    public static func nextUnanswered(_ qs: [UserInputQuestionDTO], _ drafts: [String: PendingUserInputDraft], after i: Int) -> Int? {
        guard !qs.isEmpty else { return nil }
        for k in 1...qs.count {
            let j = (i + k) % qs.count
            if PendingUserInput.answer(qs[j], drafts[qs[j].id]) == nil && qs[j].required != false { return j }
        }
        return nil
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if !phone, questions.count > 1 {
                Text("1–9 pick · Tab next question · Return in the composer submits")
                    .font(.system(size: 11))
                    .foregroundStyle(FStyle.fgMuted(scheme).opacity(0.8))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if dismissible {
                Button(action: onDismiss) {
                    Text("Skip")
                        .font(phone ? .body : .system(size: 13))
                        .frame(minWidth: phone ? 72 : nil)
                        .padding(.vertical, phone ? 4 : 0)
                }
                .modifier(QuestionGlassButton(prominent: false, glass: phone))
                .disabled(responding || locked)
                .help("Skip these questions: the agent continues without answers")
                .accessibilityLabel("Skip questions")
            }
            Button {
                if let answers { onSubmit(answers) }
            } label: {
                HStack(spacing: 6) {
                    if responding { ProgressView().controlSize(.small) }
                    Text(questions.count > 1 ? "Submit answers" : "Submit")
                }
                .font(phone ? .body.weight(.semibold) : .system(size: 13, weight: .medium))
                .frame(maxWidth: phone ? .infinity : nil)
                .padding(.vertical, phone ? 4 : 0)
            }
            .modifier(QuestionGlassButton(prominent: true, glass: phone))
            .disabled(answers == nil || responding || locked)
            .accessibilityLabel(questions.count > 1 ? "Submit answers" : "Submit answer")
        }
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

// MARK: - Pieces

struct QuestionHeaderChip: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    let phone: Bool

    var body: some View {
        Text(text.uppercased())
            .font(phone ? .caption2.weight(.bold) : .system(size: 10, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(FStyle.accent(scheme))
            .padding(.horizontal, phone ? 8 : 7)
            .padding(.vertical, phone ? 3 : 2)
            .background(Capsule().fill(FStyle.accent(scheme).opacity(0.12)))
            .lineLimit(1)
    }
}

struct QuestionChoiceMark: View {
    @Environment(\.colorScheme) private var scheme
    let multi: Bool
    let on: Bool
    let phone: Bool

    var body: some View {
        let size: CGFloat = phone ? 20 : 15
        ZStack {
            if multi {
                RoundedRectangle(cornerRadius: phone ? 5 : 4, style: .continuous)
                    .strokeBorder(on ? FStyle.accent(scheme) : FStyle.fg(scheme).opacity(0.4), lineWidth: 1.2)
                if on {
                    RoundedRectangle(cornerRadius: phone ? 5 : 4, style: .continuous).fill(FStyle.accent(scheme))
                    Image(systemName: "checkmark").font(.system(size: phone ? 11 : 8.5, weight: .bold)).foregroundStyle(.white)
                }
            } else {
                Circle().strokeBorder(on ? FStyle.accent(scheme) : FStyle.fg(scheme).opacity(0.4), lineWidth: 1.2)
                if on { Circle().fill(FStyle.accent(scheme)).frame(width: size * 0.5, height: size * 0.5) }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The option's preview (Claude `option.preview`: a mockup or snippet), monospaced.
struct QuestionOptionPreview: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    let phone: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Preview")
                .font(phone ? .caption.weight(.semibold) : .system(size: 10.5, weight: .semibold))
                .foregroundStyle(FStyle.fgMuted(scheme))
            Text(text)
                .font(.system(size: phone ? 13 : 11.5, design: .monospaced))
                .foregroundStyle(FStyle.fg(scheme).opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(phone ? 12 : 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: phone ? 12 : 7, style: .continuous).fill(FStyle.codeBg(scheme)))
        .overlay(RoundedRectangle(cornerRadius: phone ? 12 : 7, style: .continuous).strokeBorder(FStyle.border(scheme)))
        .accessibilityElement(children: .combine)
    }
}

/// iPhone / iPad: system Liquid Glass buttons (iOS 26), bordered before. Mac: native bordered push
/// buttons (they take the macOS 26 look themselves inside the drawer). The prominent one takes the
/// theme accent.
struct QuestionGlassButton: ViewModifier {
    let prominent: Bool
    var glass = true
    @Environment(\.colorScheme) private var scheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if !glass {
            if prominent { content.fAccentProminentButton(glass: false) } else { content.buttonStyle(.bordered) }
        } else if #available(macOS 26.0, iOS 26.0, *) {
            if prominent { content.fAccentProminentButton() } else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.fAccentProminentButton(glass: false) } else { content.buttonStyle(.bordered) }
        }
    }
}

// MARK: - Read-only record

/// The form once settled: each question's header and the answer given, or that it was skipped or
/// closed. Used by the Mac timeline and the iPhone / iPad card.
public struct QuestionFormSummary: View {
    @Environment(\.colorScheme) private var scheme
    let item: TurnItem
    let layout: QuestionFormLayout

    public init(item: TurnItem, layout: QuestionFormLayout) {
        self.item = item
        self.layout = layout
    }

    private var phone: Bool { layout == .phone }

    /// "Skipped", "Closed", or nil when answered.
    public static func outcome(_ answer: String?, answers: [String: UserInputAnswerDTO]?) -> String? {
        guard let answer else { return nil }
        if answer == questionFormDismissedAnswer { return "Skipped" }
        if answer == questionFormClosedAnswer { return "Closed without an answer" }
        return (answers ?? [:]).isEmpty ? "Answered in the chat" : nil
    }

    public var body: some View {
        let questions = item.kind.questions ?? []
        let saved = item.kind.answers ?? [:]
        let outcome = Self.outcome(item.kind.answer, answers: saved)
        VStack(alignment: .leading, spacing: phone ? 10 : 6) {
            HStack(spacing: 6) {
                Image(systemName: outcome == nil ? "checkmark.bubble" : "bubble.left")
                    .font(phone ? .footnote : .system(size: 11))
                    .foregroundStyle(FStyle.fgMuted(scheme))
                Text(outcome == nil ? (questions.count > 1 ? "Answered \(questions.count) questions" : "Answered question")
                     : (questions.count > 1 ? "\(questions.count) questions · \(outcome!)" : "Question · \(outcome!)"))
                    .font(phone ? .footnote.weight(.semibold) : .system(size: 12, weight: .medium))
                    .foregroundStyle(FStyle.fgMuted(scheme))
            }
            ForEach(questions) { q in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if !q.header.isEmpty {
                        QuestionHeaderChip(text: q.header, phone: phone)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(q.question)
                            .font(phone ? .subheadline : .system(size: 12))
                            .foregroundStyle(FStyle.fgMuted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                        if let a = saved[q.id] {
                            Text(a.display)
                                .font(phone ? .callout.weight(.semibold) : .system(size: 12.5, weight: .medium))
                                .foregroundStyle(FStyle.fg(scheme))
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        } else if outcome != nil {
                            Text("—").font(phone ? .callout : .system(size: 12.5)).foregroundStyle(FStyle.fgMuted(scheme))
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if outcome == "Answered in the chat", let a = item.kind.answer, !a.isEmpty {
                Text(a)
                    .font(phone ? .callout : .system(size: 12.5))
                    .foregroundStyle(FStyle.fg(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(phone ? 14 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: phone ? 16 : 9, style: .continuous).fill(FStyle.pill(scheme).opacity(phone ? 0.55 : 0.45)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Questions")
    }
}
