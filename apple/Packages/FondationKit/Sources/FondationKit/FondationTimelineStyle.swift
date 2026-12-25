import SwiftUI

// Calm timeline pieces, the same on the Mac and on iOS (reference: the Claude Code desktop thread).
//
// FStepIndicator   step state: thin spinning ring (active), dotted ring (pending), check (done).
//                  The plan card that uses it is in PlanCard.swift.
// FInlineNotice    "Warning" chip with a chevron, the notice body indented under it when open.
// FActivityRow     live line at the end of a running turn: ring, "Running a command", "29s", and a
//                  chevron that opens the turn's steps.
//
// Types stay small and non-generic (a deep generic view tree overflowed the main thread stack at
// launch on iPhone). Reduce Motion: the ring stops turning and shows a still arc.

// MARK: - Mapping

/// State of one plan step, from any provider's todo status.
public enum FStepState: Equatable, Sendable {
    case pending, active, done

    /// Codex `pending` / `in_progress` / `completed`, Claude TodoWrite, the demo provider's `done`.
    public init(todoStatus: String) {
        switch todoStatus.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "in_progress", "inprogress", "active", "running", "doing", "started": self = .active
        case "done", "completed", "complete", "finished", "success", "succeeded": self = .done
        default: self = .pending
        }
    }
}

public struct FChecklistStep: Identifiable, Equatable, Sendable {
    public let id: Int
    public let title: String
    public let state: FStepState

    public init(id: Int, title: String, state: FStepState) {
        self.id = id; self.title = title; self.state = state
    }
}

public enum FChecklist {
    /// Steps of a `todo_list` item, in order (titles may repeat, so ids are positions).
    public static func steps(_ entries: [TodoEntryDTO]) -> [FChecklistStep] {
        entries.enumerated().map { FChecklistStep(id: $0.offset, title: $0.element.title, state: FStepState(todoStatus: $0.element.status)) }
    }
}

/// Label, body and look of a system notice in the timeline.
public struct FNoticeContent: Equatable, Sendable {
    public let label: String
    /// Text shown when the chip opens; nil when the label already says everything.
    public let body: String?
    public let symbol: String
    public let tone: FTone

    /// `system_notice` (level + message) or `notification` (title + body). A short one-line
    /// notice is its own label (nothing to open); a longer one hides behind "Notice" / "Warning".
    public static func make(level: String?, title: String?, message: String?) -> FNoticeContent {
        let lvl = (level ?? "").lowercased()
        let warning = lvl == "warning" || lvl == "warn" || lvl == "error"
        let symbol = warning ? "exclamationmark.triangle" : "info.circle"
        let tone: FTone = warning ? .warning : .neutral
        let text = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let heading = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !heading.isEmpty {
            // A titled notice from the agent ("Claude Code notice"): triangle, dimmed unless a warning.
            return FNoticeContent(label: heading, body: text.isEmpty ? nil : text, symbol: "exclamationmark.triangle", tone: tone)
        }
        if !text.contains("\n"), text.count <= 64 {
            return FNoticeContent(label: text.isEmpty ? (warning ? "Warning" : "Notice") : text, body: nil, symbol: symbol, tone: tone)
        }
        return FNoticeContent(label: warning ? "Warning" : "Notice", body: text, symbol: symbol, tone: tone)
    }
}

/// What the agent is doing now, read from the last item of the running turn.
public enum FActivity {
    /// The words of the live line. A command still runs behind an approval card, or behind another
    /// command that ended before it. `naming`: the steps are closed, so the line names the command.
    public static func label(in items: [TurnItem], runId: String?, naming: Bool) -> String {
        guard let last = items.last, last.kind.type != "user_message" else { return "Working" }
        var shown = last
        if label(last) == "Working", let running = items.last(where: { $0.runId == runId && $0.stepState == .running }) { shown = running }
        if naming, shown.kind.type == "command_execution", shown.stepState == .running, let named = ThreadStatusLine.step(shown) { return named }
        return label(shown)
    }

    public static func label(_ last: TurnItem?) -> String {
        guard let last else { return "Working" }
        let k = last.kind
        switch k.type {
        case "command_execution": return last.stepState == .running ? "Running a command" : "Working"
        case "file_change": return "Editing a file"
        case "reasoning": return "Thinking"
        case "web_search", "file_search":
            // Without a state: a daemon that gives none.
            guard last.stepState == nil || last.stepState == .running else { return "Working" }
            return k.type == "web_search" ? "Searching the web" : "Searching files"
        case "dynamic_tool", "mcp_tool_call":
            if let n = k.name, let l = ToolActivity.label(name: n, summary: k.summary, status: k.status) { return l }
            return "Using a tool"
        case "subagent": return "Running an agent"
        case "todo_list", "proposed_plan": return "Planning"
        case "assistant_message": return k.streaming == true ? "Writing" : "Working"
        default: return "Working"
        }
    }

    /// Simple mode with the "Auto" working indicator: the plain activity row replaces the styled one.
    public static func usesActivityRow(_ mode: UIMode) -> Bool {
        mode == .simple && FondationThemeStore.shared.workingIndicator == .auto
    }
}

extension TimelineWorkStats {
    /// Plain summary of a fold: "Ran 3 commands, edited 2 files, used 1 tool". Empty when nothing counts.
    public var sentence: String { sentence(now: false) }

    /// `now`: in the present tense, "Running 2 commands, editing 1 file", while a step of the fold runs.
    func sentence(now: Bool) -> String {
        func n(_ c: Int, _ one: String, _ many: String) -> String { "\(c) \(c == 1 ? one : many)" }
        var parts: [String] = []
        if commands > 0 { parts.append((now ? "running " : "ran ") + n(commands, "command", "commands")) }
        if files > 0 { parts.append((now ? "editing " : "edited ") + n(files, "file", "files")) }
        if tools > 0 { parts.append((now ? "using " : "used ") + n(tools, "tool", "tools")) }
        if failed > 0 { parts.append("\(failed) failed") }
        guard let first = parts.first else { return "" }
        parts[0] = first.prefix(1).uppercased() + first.dropFirst()
        return parts.joined(separator: ", ")
    }
}

// MARK: - Views

/// Thin ring that turns (active), dotted ring (pending), check in a ring (done). 13 pt by default.
/// `still`: the active step shows a ring with three dots, for a plan nobody works on right now.
public struct FStepIndicator: View {
    @Environment(\.colorScheme) private var scheme
    let state: FStepState
    let size: CGFloat
    let still: Bool

    public init(state: FStepState, size: CGFloat = 13, still: Bool = false) {
        self.state = state
        self.size = size
        self.still = still
    }

    public var body: some View {
        content
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private var content: AnyView {
        switch state {
        case .active where still:
            return AnyView(Image(systemName: "ellipsis.circle")
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(FStyle.fg(scheme)))
        case .active:
            return AnyView(FSpinnerRing(color: FStyle.fg(scheme), track: FStyle.textDim(scheme), size: size))
        case .pending:
            return AnyView(Circle()
                .stroke(FStyle.textDim(scheme), style: StrokeStyle(lineWidth: 1.1, lineCap: .round, dash: [1.6, 2.2]))
                .padding(0.6))
        case .done:
            return AnyView(Image(systemName: "checkmark.circle")
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(FStyle.textDim(scheme)))
        }
    }
}

/// Thin ring with a short arc that turns once a second; still under Reduce Motion.
public struct FSpinnerRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let color: Color
    let track: Color
    let size: CGFloat
    @State private var visible = false

    public init(color: Color, track: Color, size: CGFloat = 13) {
        self.color = color; self.track = track; self.size = size
    }

    public var body: some View {
        ZStack {
            Circle().stroke(track.opacity(0.45), lineWidth: 1.3)
            if reduceMotion {
                FSpinnerArc(color: color, angle: -90)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !visible)) { ctx in
                    FSpinnerArc(color: color, angle: (ctx.date.timeIntervalSinceReferenceDate * 360).truncatingRemainder(dividingBy: 360))
                }
            }
        }
        .padding(0.65)
        .frame(width: size, height: size)
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }
}

private struct FSpinnerArc: View {
    let color: Color
    let angle: Double
    var body: some View {
        Circle().trim(from: 0, to: 0.3)
            .stroke(color, style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            .rotationEffect(.degrees(angle))
    }
}

/// Notice chip: icon, label, chevron. Opens to the body, in secondary text indented under it.
public struct FInlineNotice: View {
    @Environment(\.colorScheme) private var scheme
    let content: FNoticeContent
    @State private var open = false

    /// `open`: starts open (proof renders).
    public init(content: FNoticeContent, open: Bool = false) {
        self.content = content
        _open = State(initialValue: open)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                guard content.body != nil else { return }
                withAnimation(.snappy(duration: 0.22)) { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: content.symbol)
                        .glyphFont(11, weight: .medium)
                        .foregroundStyle(content.tone == .warning ? FTone.warning.color.opacity(0.85) : FStyle.textDim(scheme))
                    Text(content.label)
                        .textFont(12.5)
                        .foregroundStyle(FStyle.textMuted(scheme))
                        .lineLimit(1)
                    if content.body != nil {
                        Image(systemName: "chevron.down")
                            .glyphFont(9, weight: .semibold)
                            .foregroundStyle(FStyle.textDim(scheme))
                            .rotationEffect(.degrees(open ? 180 : 0))
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(FStyle.fg(scheme).opacity(0.04)))
                .overlay(Capsule().strokeBorder(FStyle.hairline(scheme), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityValue(content.body == nil ? "" : (open ? "Expanded" : "Collapsed"))

            if open, let body = content.body {
                Text(body)
                    .textFont(12.5)
                    .foregroundStyle(FStyle.textMuted(scheme))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 26)
                    .padding(.trailing, 8)
                    .transition(.opacity)
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Live line at the end of a running turn: ring, "Running a command", elapsed seconds, chevron.
/// The chevron opens the turn's steps so far (issue #7), shown in their place above this line.
public struct FActivityRow: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let startedAt: Date?
    let isOpen: Bool
    let onToggle: (() -> Void)?
    @TextSize private var fontSize: CGFloat
    #if os(iOS)
    private static let minHeight: CGFloat = 44
    #else
    private static let minHeight: CGFloat = 28
    #endif

    /// `onToggle` nil: this line opens no steps (`TimelinePlanRows.lineOpensSteps`), so there is no chevron and nothing to press.
    public init(label: String, startedAtMs: Int64?, fontSize: CGFloat = 13, isOpen: Bool = false, onToggle: (() -> Void)? = nil) {
        self.label = label
        self.startedAt = startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        self.isOpen = isOpen
        self.onToggle = onToggle
        _fontSize = TextSize(wrappedValue: fontSize)
    }

    public var body: some View {
        // One view with or without steps: when the first step arrives the line neither blinks nor grows.
        Button {
            withAnimation(.snappy(duration: 0.22)) { onToggle?() }
        } label: {
            line
                .frame(maxWidth: .infinity, minHeight: Self.minHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(onToggle != nil)
        .accessibilityRemoveTraits(onToggle == nil ? .isButton : [])
        .accessibilityLabel(label)
        .accessibilityValue(onToggle == nil ? "" : isOpen ? "Expanded" : "Collapsed")
    }

    private var line: some View {
        HStack(spacing: 7) {
            // The live sign of the turn: mark, step in words, timer (issue #23).
            FondationWorkingStatus(label: label, startedAt: startedAt, fontSize: fontSize,
                                   word: FStyle.textMuted(scheme), highlight: FStyle.fg(scheme),
                                   dim: FStyle.textDim(scheme))
            if onToggle != nil {
                StepsChevron(isOpen: isOpen)
            }
        }
    }
}

private struct StepsChevron: View {
    @Environment(\.colorScheme) private var scheme
    let isOpen: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .glyphFont(9, weight: .semibold)
            .foregroundStyle(FStyle.textDim(scheme))
            .rotationEffect(.degrees(isOpen ? 90 : 0))
    }
}

/// The steps of a page's turn behind a line that is not the activity row ("Last seen working"): the line gets the
/// same chevron and opens and closes them. In Advanced mode they have their own header.
public struct FStepsToggle<Line: View>: View {
    @UIModeSetting private var mode
    @Environment(\.timelineStepsAreFlat) private var flat
    let page: TimelinePage
    let shownItems: [TurnItem]
    let line: Line
    @State private var folds = WorkFoldExpansion.shared

    public init(page: TimelinePage, shownItems: [TurnItem], @ViewBuilder line: () -> Line) {
        self.page = page
        self.shownItems = shownItems
        self.line = line()
    }

    public var body: some View {
        let runId = page.thread.runState.runId
        let open = folds.isActivityOpen(runId: runId)
        if FActivity.usesActivityRow(mode), !flat, TimelinePlanRows.lineOpensSteps(shownItems, runId: runId, open: open) {
            Button {
                withAnimation(.snappy(duration: 0.22)) { folds.setActivityOpen(!open, runId: runId) }
            } label: {
                HStack(spacing: 7) {
                    line
                    StepsChevron(isOpen: open)
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
        } else {
            line
        }
    }
}

/// Activity row for a page: the turn's current step in words, and the control that opens its steps.
public struct FPageActivityRow: View {
    let page: TimelinePage
    let shownItems: [TurnItem]
    let words: String?
    let fontSize: CGFloat
    @State private var folds = WorkFoldExpansion.shared
    @Environment(\.timelineStepsAreFlat) private var flat
    @Environment(\.liveLineLook) private var look

    /// `shownItems`: the items the timeline shows, after the "Tool calls in chat" setting. `words`: said in
    /// place of the current step.
    public init(page: TimelinePage, shownItems: [TurnItem]? = nil, words: String? = nil, fontSize: CGFloat = 13) {
        self.page = page
        self.words = words
        self.shownItems = shownItems ?? page.items
        self.fontSize = fontSize
    }

    public var body: some View {
        let starting = page.thread.runState.kind == "starting"
        let runId = page.thread.runState.runId
        let open = folds.isActivityOpen(runId: runId)
        FActivityRow(label: words ?? (starting ? "Setting up" : look == .textStopped ? "Working" : FActivity.label(in: page.items, runId: runId, naming: !open && !flat)),
                     startedAtMs: page.thread.runState.startedAtMs, fontSize: fontSize, isOpen: open,
                     onToggle: !flat && TimelinePlanRows.lineOpensSteps(shownItems, runId: runId, open: open)
                         ? { folds.setActivityOpen(!open, runId: runId) } : nil)
    }
}

// MARK: - Grouping

/// How a turn's plan and live work sit in the timeline (Mac `TimelineBlock.build`, iOS copy).
/// The checklist stays visible outside the "Worked for" fold, once per turn (its latest state).
/// Simple mode with the Auto indicator hides the running fold: the activity row tells what runs,
/// and a tap on it shows the steps (issue #7). Once the answer is written, the fold stands above it,
/// closed, as it will when the turn ends: the end of a turn then moves nothing (issue #23).
public enum TimelineRunningWork: Equatable, Sendable {
    /// A fold with its own "Working for 29s" header.
    case fold
    /// Simple mode, closed: only the activity row under the thread, then the closed fold above the answer.
    case hidden
    /// Simple mode, opened from the activity row or from the fold: the steps under their header.
    case steps

    public static func of(usesActivityRow: Bool, activityOpen: Bool) -> TimelineRunningWork {
        usesActivityRow ? (activityOpen ? .steps : .hidden) : .fold
    }

    /// For the running turn now (read once per build; part of the build caches' key).
    @MainActor public static func current(runId: String?) -> TimelineRunningWork {
        of(usesActivityRow: FActivity.usesActivityRow(UIMode.current),
           activityOpen: WorkFoldExpansion.shared.isActivityOpen(runId: runId))
    }
}

public enum TimelinePlanRows {
    /// The running turn has a step the activity row can open: a thought, a tool call, or a note
    /// written before the latest one (the latest is always in view).
    public static func hasSteps(_ items: [TurnItem], runId: String?) -> Bool {
        guard let runId else { return false }
        var notes = 0
        for it in items where it.runId == runId {
            if it.kind.type == "reasoning" || TimelineToolCallFilter.isToolCall(it) { return true }
            if it.kind.type == "assistant_message" { notes += 1 }
        }
        return notes > 1
    }

    /// The live line has the chevron of the steps. Not under an answer: the fold above it has the chevron then (#23).
    public static func lineOpensSteps(_ items: [TurnItem], runId: String?, open: Bool) -> Bool {
        if let last = items.last, last.kind.type == "assistant_message", last.runId == runId { return false }
        return open || hasSteps(items, runId: runId)
    }

    /// Keeps only the latest `todo_list` item of each run (a turn may post its plan many times).
    public static func latestPerRun(_ items: [TurnItem]) -> [TurnItem] {
        var last: [String: String] = [:]
        var count = 0
        for it in items where it.kind.type == "todo_list" {
            last[it.runId] = it.id
            count += 1
        }
        guard count > last.count else { return items }
        return items.filter { $0.kind.type != "todo_list" || last[$0.runId] == $0.id }
    }

    /// Whether the rows of a turn that end before `next` still change. In Simple mode, rows that something
    /// else follows (a picture, a card, your message) are over: they look at once as they will at the end.
    public static func stillRuns(_ runId: String, workingRunId: String?, next: Int, count: Int, runningWork: TimelineRunningWork) -> Bool {
        workingRunId == runId && (next >= count || runningWork == .fold)
    }

    /// Name of the row of a fold. The checkpoint that ends a turn does not count: with no step before the answer,
    /// the empty fold and the "Worked for" that takes its place are one row, so nothing above the answer moves (#23).
    public static func foldId(_ runId: String, _ items: [TurnItem]) -> String {
        "work_\(runId)_\(items.first { $0.kind.type != "checkpoint" }?.id ?? "")"
    }

    /// Splits the work of one fold: the rows left in the fold, the plan shown after it, and the
    /// answer being written when it stands apart. Hidden steps keep the latest answer in view, under the
    /// steps that came before it; opened steps, and the "Working" section of Advanced mode, keep it apart
    /// only at the end, so the steps stay in the order they happened. `keepsPlace`: no step came before
    /// the answer, so an empty fold keeps the place of the "Worked for" that joins at the end. `justEnded`: the
    /// turn ended before the reader's eyes and its checkpoint is a frame behind, so the place is kept until it comes.
    public static func split(_ work: [TurnItem], running: Bool, runningWork: TimelineRunningWork, justEnded: Bool = false)
        -> (work: [TurnItem], plan: TurnItem?, live: TurnItem?, keepsPlace: Bool) {
        let plan = work.last { $0.kind.type == "todo_list" }
        var rest = plan == nil ? work : work.filter { $0.kind.type != "todo_list" }
        var live: TurnItem?
        guard running else { return (rest, plan, nil, justEnded && rest.isEmpty) }
        switch runningWork {
        case .hidden:
            let answer = rest.lastIndex { $0.kind.type == "assistant_message" }
            live = answer.map { rest[$0] }
            rest = Array(rest[..<(answer ?? 0)])
        case .steps, .fold:
            if rest.last?.kind.type == "assistant_message" { live = rest.removeLast() }
        }
        return (rest, plan, live, live != nil && rest.isEmpty)
    }
}
