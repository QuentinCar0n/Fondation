import SwiftUI

// Calm timeline pieces, the same on the Mac and on iOS (reference: the Claude Code desktop thread).
//
// FChecklistCard   plan / todo card: thin border, faint fill, one intro line, compact steps.
// FStepIndicator   step state: thin spinning ring (active), dotted ring (pending), check (done).
// FInlineNotice    "Warning" chip with a chevron, the notice body indented under it when open.
// FActivityRow     live line at the end of a running turn: ring, "Running a command", "29s", chevron.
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

    /// Intro line of the card: the step running now, else the progress ("3 of 5 done", "All done").
    public static func intro(_ steps: [FChecklistStep]) -> String {
        let done = steps.filter { $0.state == .done }.count
        if !steps.isEmpty, done == steps.count { return "All done" }
        return "\(done) of \(steps.count) done"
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
    public static func label(_ last: TurnItem?) -> String {
        guard let k = last?.kind else { return "Working" }
        switch k.type {
        case "command_execution": return k.exitCode == nil ? "Running a command" : "Working"
        case "file_change": return "Editing a file"
        case "reasoning": return "Thinking"
        case "web_search": return "Searching the web"
        case "file_search": return "Searching files"
        case "dynamic_tool", "mcp_tool_call":
            if let n = k.name, let l = ToolActivity.label(name: n, summary: k.summary, status: k.status) { return l }
            return "Using a tool"
        case "subagent": return "Running an agent"
        case "todo_list", "proposed_plan": return "Planning"
        case "assistant_message": return "Writing"
        default: return "Working"
        }
    }

    /// One line shown when the row opens: the command, file or query; nil when there is none.
    public static func detail(_ last: TurnItem?) -> String? {
        guard let k = last?.kind else { return nil }
        let raw: String?
        switch k.type {
        case "command_execution": raw = k.command
        case "file_change": raw = k.path
        case "web_search", "file_search": raw = k.query
        case "dynamic_tool", "mcp_tool_call": raw = k.name.map(ToolActivity.bareName)
        default: raw = nil
        }
        let t = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Simple mode with the "Auto" working indicator: the plain activity row replaces the styled one.
    public static func usesActivityRow(_ mode: UIMode) -> Bool {
        mode == .simple && FondationThemeStore.shared.workingIndicator == .auto
    }
}

extension TimelineWorkStats {
    /// Plain summary of a fold: "Ran 3 commands, edited 2 files, used 1 tool". Empty when nothing counts.
    public var sentence: String {
        func n(_ c: Int, _ one: String, _ many: String) -> String { "\(c) \(c == 1 ? one : many)" }
        var parts: [String] = []
        if commands > 0 { parts.append("ran " + n(commands, "command", "commands")) }
        if files > 0 { parts.append("edited " + n(files, "file", "files")) }
        if tools > 0 { parts.append("used " + n(tools, "tool", "tools")) }
        if failed > 0 { parts.append("\(failed) failed") }
        guard let first = parts.first else { return "" }
        parts[0] = first.prefix(1).uppercased() + first.dropFirst()
        return parts.joined(separator: ", ")
    }
}

// MARK: - Views

/// Thin ring that turns (active), dotted ring (pending), check in a ring (done). 13 pt by default.
public struct FStepIndicator: View {
    @Environment(\.colorScheme) private var scheme
    let state: FStepState
    let size: CGFloat

    public init(state: FStepState, size: CGFloat = 13) {
        self.state = state
        self.size = size
    }

    public var body: some View {
        content
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private var content: AnyView {
        switch state {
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

/// One step row of the checklist card: indicator, then the title (primary when active, dimmed otherwise).
struct FChecklistRow: View {
    @Environment(\.colorScheme) private var scheme
    let step: FChecklistStep

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            FStepIndicator(state: step.state)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
            Text(step.title)
                .font(.system(size: 13))
                .foregroundStyle(step.state == .active ? FStyle.fg(scheme) : (step.state == .done ? FStyle.textDim(scheme) : FStyle.textMuted(scheme)))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 5)
        .frame(minHeight: 28, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(step.title)
        .accessibilityValue(step.state == .done ? "Done" : (step.state == .active ? "In progress" : "To do"))
    }
}

/// Plan / todo card: thin border, faint fill, one intro line, then the steps.
public struct FChecklistCard: View {
    @Environment(\.colorScheme) private var scheme
    let intro: String?
    let steps: [FChecklistStep]

    public init(intro: String?, steps: [FChecklistStep]) {
        self.intro = intro
        self.steps = steps
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let intro, !intro.isEmpty {
                Text(intro)
                    .font(.system(size: 13))
                    .foregroundStyle(FStyle.textMuted(scheme))
                    .padding(.bottom, 4)
            }
            ForEach(steps) { FChecklistRow(step: $0) }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(FStyle.fg(scheme).opacity(scheme == .dark ? 0.025 : 0.02)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(FStyle.hairline(scheme), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Plan")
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
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(content.tone == .warning ? FTone.warning.color.opacity(0.85) : FStyle.textDim(scheme))
                    Text(content.label)
                        .font(.system(size: 12.5))
                        .foregroundStyle(FStyle.textMuted(scheme))
                        .lineLimit(1)
                    if content.body != nil {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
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
                    .font(.system(size: 12.5))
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
/// The chevron opens the command, file or query being worked on.
public struct FActivityRow: View {
    @Environment(\.colorScheme) private var scheme
    let label: String
    let detail: String?
    let startedAt: Date?
    let fontSize: CGFloat
    @State private var open = false

    public init(label: String, detail: String?, startedAtMs: Int64?, fontSize: CGFloat = 13) {
        self.label = label
        self.detail = detail
        self.startedAt = startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        self.fontSize = fontSize
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                guard detail != nil else { return }
                withAnimation(.snappy(duration: 0.22)) { open.toggle() }
            } label: {
                HStack(spacing: 7) {
                    FSpinnerRing(color: FStyle.textMuted(scheme), track: FStyle.textDim(scheme), size: fontSize - 1)
                        .frame(width: 16)
                    Text(label)
                        .font(.system(size: fontSize))
                        .foregroundStyle(FStyle.textMuted(scheme))
                        .lineLimit(1)
                    if let startedAt {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            Text(AgentWorkingRow.format(max(0, Int(ctx.date.timeIntervalSince(startedAt)))))
                                .font(.system(size: fontSize - 0.5))
                                .monospacedDigit()
                                .foregroundStyle(FStyle.textDim(scheme))
                        }
                    }
                    if detail != nil {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(FStyle.textDim(scheme))
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)

            if open, let detail {
                Text(detail)
                    .font(.system(size: fontSize - 1.5, design: .monospaced))
                    .foregroundStyle(FStyle.textDim(scheme))
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .padding(.leading, 23)
                    .transition(.opacity)
            }
        }
    }
}

/// Activity row for a page: label and detail from the turn's last item.
public struct FPageActivityRow: View {
    let page: TimelinePage
    let fontSize: CGFloat

    public init(page: TimelinePage, fontSize: CGFloat = 13) {
        self.page = page
        self.fontSize = fontSize
    }

    public var body: some View {
        // A turn that just started has no item of its own yet: "Working".
        let last = page.items.last.flatMap { $0.kind.type == "user_message" ? nil : $0 }
        FActivityRow(label: FActivity.label(last), detail: FActivity.detail(last),
                     startedAtMs: page.thread.runState.startedAtMs, fontSize: fontSize)
    }
}

// MARK: - Grouping

/// How a turn's plan and live work sit in the timeline (Mac `TimelineBlock.build`, iOS copy).
/// The checklist stays visible outside the "Worked for" fold, once per turn (its latest state).
/// Simple mode with the Auto indicator hides the running fold: the activity row tells what runs.
public enum TimelinePlanRows {
    /// Simple mode with the Auto indicator (read once per build; part of the build caches' key).
    @MainActor public static var hidesRunningWork: Bool { FActivity.usesActivityRow(UIMode.current) }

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

    /// Splits the work of one fold: the rows left in the fold, the plan shown after it, and, when the
    /// running fold is hidden, the answer being written (kept visible).
    public static func split(_ work: [TurnItem], running: Bool, hideRunning: Bool)
        -> (work: [TurnItem], plan: TurnItem?, live: TurnItem?) {
        let plan = work.last { $0.kind.type == "todo_list" }
        var rest = plan == nil ? work : work.filter { $0.kind.type != "todo_list" }
        var live: TurnItem?
        if running, hideRunning {
            live = rest.last { $0.kind.type == "assistant_message" }
            rest = []
        }
        return (rest, plan, live)
    }
}
