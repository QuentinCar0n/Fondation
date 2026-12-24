import SwiftUI

// Questionnaire of an agent (Claude Code `AskUserQuestion`, Codex `requestUserInput`), one question
// at a time: the question, its options as radio or checkbox rows with their description, the preview
// of the chosen option, an "Other" field, then Back, Skip and Next. The last question submits. A
// single choice moves on by itself. Shared by the Mac composer drawer and the iPhone / iPad timeline
// card, which draw `QuestionStepTitle` in their header; `QuestionFormSummary` is the read-only record
// once the form is answered, skipped or closed.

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

/// What the main button does on the question shown.
public enum QuestionFormStep: Equatable, Sendable {
    /// Goes to this question.
    case show(Int)
    /// Every question has its answer: sends them.
    case submit
    /// The question shown needs an answer first.
    case wait

    /// Step after question `i`: the next one, in order, then Submit. A question left open earlier (the
    /// Mac arrow keys move freely) comes back before Submit.
    public static func after(_ i: Int, _ qs: [UserInputQuestionDTO], _ drafts: [String: PendingUserInputDraft]) -> QuestionFormStep {
        func open(_ q: UserInputQuestionDTO) -> Bool { q.required != false && PendingUserInput.answer(q, drafts[q.id]) == nil }
        guard qs.indices.contains(i), !open(qs[i]) else { return .wait }
        if i + 1 < qs.count { return .show(i + 1) }
        return qs.firstIndex(where: open).map { .show($0) } ?? .submit
    }

    /// A single choice shows the next question by itself, except on the last one (Submit stays a
    /// decision) and for an option with a preview, which is there to be read first.
    public static func movesOnPick(_ i: Int, _ qs: [UserInputQuestionDTO], _ option: UserInputOptionDTO) -> Bool {
        qs.indices.contains(i) && i + 1 < qs.count && !qs[i].multiSelect && option.preview == nil
    }

    /// Time the mark of the option picked stays in view before the next question.
    public static let pickDelay: Duration = .milliseconds(200)
}

public struct QuestionFormCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.requestCardPlace) private var place
    let questions: [UserInputQuestionDTO]
    @Binding var drafts: [String: PendingUserInputDraft]
    /// Question shown.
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
    /// Drawn instead of the question's text (a plain question is Markdown with blocks).
    var prompt: AnyView?
    /// The app's own free answer field (iPhone: it takes attachments), instead of "Other".
    var answerField: (@MainActor (_ text: Binding<String>, _ disabled: Bool) -> AnyView)?
    @State private var hovered: String?
    @State private var moving: Task<Void, Never>?
    @FocusState private var focusedOther: String?
    @AccessibilityFocusState private var readsQuestion: Bool

    public init(questions: [UserInputQuestionDTO], drafts: Binding<[String: PendingUserInputDraft]>,
                active: Binding<Int>, layout: QuestionFormLayout, locked: Bool = false, responding: Bool = false,
                error: String? = nil, dismissible: Bool = true, otherFocused: Binding<Bool>? = nil,
                prompt: AnyView? = nil,
                answerField: (@MainActor (_ text: Binding<String>, _ disabled: Bool) -> AnyView)? = nil,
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
        self.prompt = prompt
        self.answerField = answerField
        self.onSubmit = onSubmit
        self.onDismiss = onDismiss
    }

    private var phone: Bool { layout == .phone }
    private var index: Int { min(max(active, 0), max(questions.count - 1, 0)) }

    public var body: some View {
        RequestCardStack(spacing: phone ? 16 : 12) {
            if questions.indices.contains(index) {
                // A stack, so the question leaving and the one coming fade over each other.
                ZStack(alignment: .topLeading) {
                    section(index, questions[index])
                        .id(questions[index].id)
                        .transition(.opacity)
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: index)
            }
            if let error {
                Text(error)
                    .textFont(phone ? .native(.footnote) : .scaled(12))
                    .foregroundStyle(FondationPalette.diffRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            footer
        }
        .onChange(of: focusedOther) { _, f in otherFocused?.wrappedValue = f != nil }
        .onChange(of: index) { _, _ in if voiceOver { readsQuestion = true } }
        .onDisappear { moving?.cancel() }
        .haptic(.select, trigger: drafts.mapValues(\.selectedOptionValues))
    }

    // MARK: Question

    private func section(_ i: Int, _ q: UserInputQuestionDTO) -> some View {
        let draft = drafts[q.id]
        return VStack(alignment: .leading, spacing: phone ? 10 : 7) {
            Group {
                if let prompt {
                    prompt
                } else {
                    Text(markdown(q.question))
                        .textFont(phone ? .native(.body.weight(.semibold)) : .scaled(14, weight: .medium))
                        .foregroundStyle(FStyle.fg(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            .accessibilityFocused($readsQuestion)
            if q.multiSelect && !q.options.isEmpty {
                Text(q.minSelections.map { $0 > 1 ? "Select at least \($0)" : "Select all that apply" } ?? "Select all that apply")
                    .textFont(phone ? .native(.footnote) : .scaled(11.5))
                    .foregroundStyle(FStyle.fgMuted(scheme))
            }
            VStack(spacing: phone ? 8 : 2) {
                ForEach(Array(q.options.enumerated()), id: \.offset) { n, opt in
                    optionRow(i, n, q, opt, on: PendingUserInput.isSelected(q, draft, opt.answerValue))
                }
            }
            if let preview = preview(q, draft) {
                QuestionOptionPreview(text: preview, phone: phone)
            }
            if q.allowsCustomAnswer {
                if let answerField {
                    answerField(customText(q), locked || responding)
                } else {
                    otherField(i, q)
                }
            }
        }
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

    private func optionRow(_ i: Int, _ n: Int, _ q: UserInputQuestionDTO, _ opt: UserInputOptionDTO, on: Bool) -> some View {
        let key = q.id + "\u{1}" + opt.answerValue
        let shape = RoundedRectangle(cornerRadius: phone ? 14 : 7, style: .continuous)
        return Button {
            drafts[q.id] = PendingUserInput.toggle(q, drafts[q.id], opt.answerValue)
            moveAfterPick(i, opt)
        } label: {
            HStack(alignment: .top, spacing: phone ? 12 : 10) {
                QuestionChoiceMark(multi: q.multiSelect, on: on, phone: phone)
                VStack(alignment: .leading, spacing: 2) {
                    Text(opt.label)
                        .textFont(phone ? .native(.callout.weight(.semibold)) : .scaled(13, weight: .medium))
                        .foregroundStyle(FStyle.fg(scheme).opacity(on ? 1 : 0.85))
                        .fixedSize(horizontal: false, vertical: true)
                    if let d = opt.shownDescription {
                        Text(d)
                            .textFont(phone ? .native(.subheadline) : .scaled(12))
                            .foregroundStyle(FStyle.fgMuted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                if opt.preview != nil {
                    Image(systemName: "eye")
                        .textFont(phone ? .native(.footnote) : .scaled(10.5))
                        .foregroundStyle(FStyle.fgMuted(scheme))
                        .padding(.top, phone ? 3 : 2)
                        .accessibilityLabel("Has a preview")
                }
                if !phone && n < 9 {
                    Text("\(n + 1)")
                        .glyphFont(10.5, weight: .medium).monospacedDigit()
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
        .accessibilityIdentifier("fd.question.option.\(n + 1)") // E2E contract
        .accessibilityValue(q.multiSelect ? (on ? "checked" : "unchecked") : "")
        .accessibilityAddTraits(on ? [.isSelected] : [])
        .accessibilityHint(!phone && n < 9 ? "Press \(n + 1)" : "")
    }

    private func customText(_ q: UserInputQuestionDTO) -> Binding<String> {
        Binding(get: { drafts[q.id]?.customAnswer ?? q.initialAnswer ?? "" },
                set: { drafts[q.id] = PendingUserInput.setCustom(q, drafts[q.id], $0) })
    }

    /// The options come first: the field is the way out of them, or the answer when there are none.
    public static func freeAnswerPlaceholder(_ q: UserInputQuestionDTO) -> String { q.options.isEmpty ? "Your answer" : "Other…" }

    private func otherField(_ i: Int, _ q: UserInputQuestionDTO) -> some View {
        let text = customText(q)
        let typed = !text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let shape = RoundedRectangle(cornerRadius: phone ? 14 : 7, style: .continuous)
        return HStack(spacing: phone ? 12 : 10) {
            Image(systemName: "pencil")
                .textFont(phone ? .native(.callout) : .scaled(11))
                .foregroundStyle(typed ? FStyle.accent(scheme) : FStyle.fgMuted(scheme))
                .frame(width: phone ? 22 : 16)
                .accessibilityHidden(true)
            TextField(Self.freeAnswerPlaceholder(q), text: text, axis: .vertical)
                .textFieldStyle(.plain)
                .textFont(phone ? .native(.callout) : .scaled(13))
                .lineLimit(1...4)
                .fieldHeightFollowsTextSize()
                .focused($focusedOther, equals: q.id)
                .onSubmit { if case .show(let n) = QuestionFormStep.after(i, questions, drafts) { active = n } }
                .disabled(locked || responding)
                .accessibilityLabel(q.options.isEmpty ? "Your answer" : "Other answer")
        }
        .padding(.horizontal, phone ? 14 : 8)
        .padding(.vertical, phone ? 12 : 6)
        .frame(minHeight: phone ? 48 : nil)
        .background(shape.fill(phone ? FStyle.pill(scheme).opacity(0.55) : FStyle.pill(scheme).opacity(0.6)))
        .overlay(shape.strokeBorder(typed ? FStyle.accent(scheme).opacity(0.7) : (phone ? FStyle.border(scheme) : .clear), lineWidth: 1))
    }

    /// VoiceOver keeps the choice and the move apart: the person presses Next.
    private func moveAfterPick(_ i: Int, _ opt: UserInputOptionDTO) {
        moving?.cancel()
        guard !voiceOver, QuestionFormStep.movesOnPick(i, questions, opt) else { return }
        moving = Task { @MainActor in
            try? await Task.sleep(for: QuestionFormStep.pickDelay)
            guard !Task.isCancelled, active == i, !responding else { return }
            active = i + 1
        }
    }

    // MARK: Footer

    private var footer: some View {
        let step = QuestionFormStep.after(index, questions, drafts)
        let large = phone && typeSize.isAccessibilitySize
        let bar = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        return bar {
            if !phone { Spacer(minLength: 0) }
            if large, place != nil { // two rows at most: the question needs the height
                HStack(spacing: 10) {
                    if index > 0 { backButton }
                    if dismissible { skipButton }
                }
            } else {
                if index > 0 { backButton }
                if dismissible { skipButton }
            }
            mainButton(step)
        }
    }

    private var backButton: some View {
        Button { moving?.cancel(); active = index - 1 } label: {
            Text("Back")
                .textFont(phone ? .native(.body) : .scaled(13))
                .padding(.vertical, phone ? 4 : 0)
        }
        .modifier(QuestionGlassButton(prominent: false, glass: phone))
        .disabled(responding || locked)
        .accessibilityLabel("Back to the previous question")
        .accessibilityIdentifier("fd.question.back")
    }

    /// Closes the whole form, so its label says "all" when there are several questions.
    private var skipButton: some View {
        Button(action: onDismiss) {
            Text(questions.count > 1 ? "Skip all" : "Skip")
                .textFont(phone ? .native(.body) : .scaled(13))
                .padding(.vertical, phone ? 4 : 0)
        }
        .modifier(QuestionGlassButton(prominent: false, glass: phone))
        .disabled(responding || locked)
        .help("The agent continues without answers")
        .accessibilityIdentifier("fd.question.skip")
    }

    private func mainButton(_ step: QuestionFormStep) -> some View {
        Button {
            moving?.cancel()
            switch step {
            case .show(let n): active = n
            case .submit: if let answers = PendingUserInput.answers(questions, drafts) { onSubmit(answers) }
            case .wait: break
            }
        } label: {
            HStack(spacing: 6) {
                if responding { ProgressView().controlSize(.small) }
                Text(Self.mainLabel(step, index: index, count: questions.count))
            }
            .textFont(phone ? .native(.body.weight(.semibold)) : .scaled(13, weight: .medium))
            .frame(maxWidth: phone ? .infinity : nil)
            .padding(.vertical, phone ? 4 : 0)
        }
        .modifier(QuestionGlassButton(prominent: true, glass: phone))
        .disabled(step == .wait || responding || locked)
        .accessibilityIdentifier(Self.submits(step, index: index, count: questions.count) ? "fd.question.submit" : "fd.question.next")
    }

    private static func submits(_ step: QuestionFormStep, index: Int, count: Int) -> Bool {
        step == .submit || (step == .wait && index == count - 1)
    }

    /// "Next" until the last question, then "Submit answers" ("Submit answer" for one question).
    public static func mainLabel(_ step: QuestionFormStep, index: Int, count: Int) -> String {
        guard submits(step, index: index, count: count) else { return "Next" }
        return count > 1 ? "Submit answers" : "Submit answer"
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}

/// Where the person is in the questionnaire, for the header of the card: "Question 2 of 3" with one
/// mark per question, "Question" when there is one.
public struct QuestionStepTitle: View {
    @Environment(\.colorScheme) private var scheme
    let count: Int
    let index: Int
    let layout: QuestionFormLayout

    public init(count: Int, index: Int, layout: QuestionFormLayout) {
        self.count = count
        self.index = min(max(index, 0), max(count - 1, 0))
        self.layout = layout
    }

    public static func text(count: Int, index: Int) -> String {
        count > 1 ? "Question \(min(max(index, 0), count - 1) + 1) of \(count)" : "Question"
    }

    public var body: some View {
        HStack(spacing: 8) {
            Text(Self.text(count: count, index: index))
                .textFont(layout == .phone ? .native(.subheadline.weight(.medium)) : .scaled(14))
                .monospacedDigit()
                .foregroundStyle(FStyle.fgMuted(scheme))
                .lineLimit(1)
            if count > 1 {
                HStack(spacing: 4) {
                    ForEach(0..<count, id: \.self) { i in
                        Capsule()
                            .fill(i <= index ? FStyle.accent(scheme) : FStyle.fg(scheme).opacity(0.14))
                            .frame(width: i == index ? 18 : 8, height: 4)
                    }
                }
                .accessibilityHidden(true)
            }
        }
    }
}

// MARK: - Pieces

struct QuestionHeaderChip: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    let phone: Bool
    var wraps = false

    var body: some View {
        Text(text)
            .textFont(phone ? .native(.caption.weight(.semibold)) : .scaled(11, weight: .semibold))
            .foregroundStyle(FStyle.accent(scheme))
            .padding(.horizontal, phone ? 8 : 7)
            .padding(.vertical, phone ? 3 : 2)
            .background((wraps ? AnyShape(RoundedRectangle(cornerRadius: 12, style: .continuous)) : AnyShape(Capsule())).fill(FStyle.accent(scheme).opacity(0.12)))
            .lineLimit(wraps ? nil : 1)
            .fixedSize(horizontal: false, vertical: wraps)
    }
}

/// Radio or checkbox of an option, centered on the first line of its label at every text size.
struct QuestionChoiceMark: View {
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .callout) private var scale: CGFloat = 1
    let multi: Bool
    let on: Bool
    let phone: Bool

    var body: some View {
        let grow = phone ? min(max(scale, 1), 1.6) : 1
        let size: CGFloat = (phone ? 20 : 15) * grow
        Text(verbatim: " ")
            .textFont(phone ? .native(.callout.weight(.semibold)) : .scaled(13, weight: .medium))
            .frame(width: size)
            .overlay { mark(size, grow) }
            .accessibilityHidden(true)
    }

    private func mark(_ size: CGFloat, _ grow: CGFloat) -> some View {
        ZStack {
            if multi {
                RoundedRectangle(cornerRadius: phone ? 5 : 4, style: .continuous)
                    .strokeBorder(on ? FStyle.accent(scheme) : FStyle.fg(scheme).opacity(0.4), lineWidth: 1.2)
                if on {
                    RoundedRectangle(cornerRadius: phone ? 5 : 4, style: .continuous).fill(FStyle.accent(scheme))
                    Image(systemName: "checkmark").font(.system(size: (phone ? 11 : 8.5) * grow, weight: .bold)).foregroundStyle(FStyle.onAccent(scheme))
                }
            } else {
                Circle().strokeBorder(on ? FStyle.accent(scheme) : FStyle.fg(scheme).opacity(0.4), lineWidth: 1.2)
                if on { Circle().fill(FStyle.accent(scheme)).frame(width: size * 0.5, height: size * 0.5) }
            }
        }
        .frame(width: size, height: size)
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
                .textFont(phone ? .native(.caption.weight(.semibold)) : .scaled(10.5, weight: .semibold))
                .foregroundStyle(FStyle.fgMuted(scheme))
            Text(text)
                .textFont(phone ? 13 : 11.5, design: .monospaced)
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
/// theme accent, Back and Skip stay neutral: one colored button in the card.
struct QuestionGlassButton: ViewModifier {
    let prominent: Bool
    var glass = true
    @Environment(\.colorScheme) private var scheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if !glass {
            if prominent { content.fAccentProminentButton(glass: false) } else { content.fBorderedButton() }
        } else if #available(macOS 26.0, iOS 26.0, *) {
            if prominent { content.fAccentProminentButton() } else { content.fGlassButton().tint(.primary) }
        } else {
            if prominent { content.fAccentProminentButton(glass: false) } else { content.fBorderedButton().tint(.primary) }
        }
    }
}

// MARK: - Read-only record

/// The form once settled: each question's header and the answer given, or that it was skipped or
/// closed. Used by the Mac timeline and the iPhone / iPad card.
public struct QuestionFormSummary: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    let item: TurnItem
    let layout: QuestionFormLayout

    public init(item: TurnItem, layout: QuestionFormLayout) {
        self.item = item
        self.layout = layout
    }

    private var phone: Bool { layout == .phone }

    /// On the phone, above the default text size, the label stands above the question: next to it, it was cut.
    static func labelAbove(_ size: DynamicTypeSize, layout: QuestionFormLayout) -> Bool {
        layout == .phone && size > .large
    }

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
        let above = Self.labelAbove(typeSize, layout: layout)
        let row = above ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        VStack(alignment: .leading, spacing: phone ? 10 : 6) {
            HStack(spacing: 6) {
                Image(systemName: outcome == nil ? "checkmark.bubble" : "bubble.left")
                    .textFont(phone ? .native(.footnote) : .scaled(11))
                    .foregroundStyle(FStyle.fgMuted(scheme))
                Text(outcome == nil ? (questions.count > 1 ? "Answered \(questions.count) questions" : "Answered question")
                     : (questions.count > 1 ? "\(questions.count) questions · \(outcome!)" : "Question · \(outcome!)"))
                    .textFont(phone ? .native(.footnote.weight(.semibold)) : .scaled(12, weight: .medium))
                    .foregroundStyle(FStyle.fgMuted(scheme))
            }
            ForEach(questions) { q in
                row {
                    if !q.header.isEmpty {
                        QuestionHeaderChip(text: q.header, phone: phone, wraps: above)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(q.question)
                            .textFont(phone ? .native(.subheadline) : .scaled(12))
                            .foregroundStyle(FStyle.fgMuted(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                        if let a = saved[q.id] {
                            Text(a.display(q.options))
                                .textFont(phone ? .native(.callout.weight(.semibold)) : .scaled(12.5, weight: .medium))
                                .foregroundStyle(FStyle.fg(scheme))
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        } else if outcome != nil {
                            Text("No answer").textFont(phone ? .native(.callout) : .scaled(12.5)).foregroundStyle(FStyle.fgMuted(scheme))
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if outcome == "Answered in the chat", let a = item.kind.answer, !a.isEmpty {
                Text(a)
                    .textFont(phone ? .native(.callout) : .scaled(12.5))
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
