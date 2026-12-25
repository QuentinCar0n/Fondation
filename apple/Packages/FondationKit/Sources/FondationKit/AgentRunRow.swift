import SwiftUI

// One running agent (subagent) in a list, issue #17: airy and easy to read. Title first, at body
// size, then one quiet status line ("Working · 2m 10s", "Waiting for you", "Done in 1m 05s").
// No spinner and no skeleton: a live agent shows the Fondation mark turning (still with Reduce
// Motion), the others a small glyph. Text follows Dynamic Type on iOS. The same row on the Mac
// (thread cards, Subagents panel) and on the iPhone and iPad (thread cards, Agents sheet).

/// What a running-agent row shows about its agent.
public enum AgentRunState: Sendable, Equatable {
    case working, waiting, completed, failed, stopped, idle
    /// Held by the chat's limit of running agents (#12): "Waiting to start".
    case queued
    /// Paused on the account's usage limit.
    case paused
    /// Its account already runs its maximum of turns (#12, Settings): "Waiting for a slot".
    case waitingForSlot
}

public struct AgentRunRow<Trailing: View>: View {
    public typealias State = AgentRunState

    let title: String
    let state: State
    let startedAt: Date?
    let endedAt: Date?
    let note: String?
    let trailing: Trailing
    @Environment(\.colorScheme) private var scheme
    #if os(iOS)
    @TextSize private var titleSize: CGFloat = 16
    @TextSize private var statusSize: CGFloat = 14
    #else
    @TextSize private var titleSize: CGFloat = 14
    @TextSize private var statusSize: CGFloat = 12.5
    #endif

    public init(title: String, state: State, startedAt: Date? = nil, endedAt: Date? = nil, note: String? = nil,
                @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.state = state
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.note = note
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            AgentRunGlyph(state: state, titleSize: titleSize, statusSize: statusSize)
                .frame(height: titleSize)
                .glyphColumn(18)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + titleSize * 0.32 }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: titleSize, weight: .medium))
                    .foregroundStyle(FStyle.fg(scheme))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                status
                    .font(.system(size: statusSize))
                    .foregroundStyle(state == .waiting ? FStatus.needsYouColor : state == .failed ? FStyle.stop : FStyle.textMuted(scheme))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var status: some View {
        if state == .working, let startedAt {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(AgentRunText.status(state, startedAt: startedAt, endedAt: nil, now: ctx.date, note: note)).monospacedDigit()
            }
        } else {
            Text(AgentRunText.status(state, startedAt: startedAt, endedAt: endedAt, now: Date(), note: note)).monospacedDigit()
        }
    }

}

extension AgentRunRow where Trailing == EmptyView {
    public init(title: String, state: State, startedAt: Date? = nil, endedAt: Date? = nil, note: String? = nil) {
        self.init(title: title, state: state, startedAt: startedAt, endedAt: endedAt, note: note) { EmptyView() }
    }
}

/// The mark of an agent's state, in its row and in the header of its panel.
public struct AgentRunGlyph: View {
    let state: AgentRunState
    var titleSize: CGFloat = 13
    var statusSize: CGFloat = 12
    @Environment(\.colorScheme) private var scheme

    public init(state: AgentRunState, titleSize: CGFloat = 13, statusSize: CGFloat = 12) {
        self.state = state
        self.titleSize = titleSize
        self.statusSize = statusSize
    }

    public var body: some View {
        switch state {
        case .working:
            FondationProcessingMark(size: titleSize + 2, color: FStyle.textMuted(scheme))
        case .waiting:
            Circle().fill(FStatus.needsYouColor).frame(width: 8, height: 8)
        case .completed:
            Image(systemName: "checkmark").font(.system(size: statusSize - 1, weight: .semibold)).foregroundStyle(FStyle.textDim(scheme))
        case .failed:
            Image(systemName: "exclamationmark.circle").font(.system(size: statusSize, weight: .medium)).foregroundStyle(FStyle.stop)
        case .stopped:
            Image(systemName: "stop.circle").font(.system(size: statusSize)).foregroundStyle(FStyle.textDim(scheme))
        case .queued, .waitingForSlot:
            Image(systemName: "clock").font(.system(size: statusSize - 1)).foregroundStyle(FStyle.textDim(scheme))
        case .paused:
            Image(systemName: "pause.circle").font(.system(size: statusSize)).foregroundStyle(FStyle.textDim(scheme))
        case .idle:
            Circle().stroke(FStyle.textDim(scheme), lineWidth: 1.2).frame(width: 8, height: 8)
        }
    }
}

extension AgentRunState {
    /// The agent has not ended, so it can be stopped: it works, waits, or is held or paused.
    public var canStop: Bool {
        switch self {
        case .working, .waiting, .queued, .waitingForSlot, .paused: true
        case .completed, .failed, .stopped, .idle: false
        }
    }

    /// State of a child thread from its run state.
    public init(_ thread: ThreadSummary) {
        let rs = thread.runState
        if rs.isWorking { self = .working; return }
        if rs.isAwaitingInput || thread.pendingApprovals > 0 { self = .waiting; return }
        switch rs.kind {
        case "completed": self = .completed
        case "failed", "error": self = .failed
        case "cancelled", "interrupted": self = .stopped
        default: self = .idle
        }
    }

    /// State from a subagent card's own status, when its child thread is not known.
    public init(cardStatus: String?) {
        switch cardStatus ?? "running" {
        case "pending", "running", "starting": self = .working
        case "waiting", "awaiting_input", "awaiting_approval", "waiting_for_input": self = .waiting
        case "waiting_to_start": self = .queued
        case "waiting_for_slot": self = .waitingForSlot
        case "paused": self = .paused
        case "completed", "done": self = .completed
        case "failed", "error": self = .failed
        case "cancelled", "interrupted", "stopped": self = .stopped
        default: self = .idle
        }
    }
}

/// Words of a running-agent row.
public enum AgentRunText {
    /// The status line: "Working · 2m 10s", "Waiting for you", "Done in 1m 05s", "Failed", plus the note.
    public static func status(_ state: AgentRunState, startedAt: Date?, endedAt: Date?, now: Date, note: String?) -> String {
        let base: String
        switch state {
        case .working:
            base = startedAt.map { "Working · " + ElapsedFormat.timer(Int(now.timeIntervalSince($0))) } ?? "Working"
        case .waiting: base = "Waiting for you"
        case .completed:
            if let s = startedAt, let e = endedAt, e > s { base = "Done in " + ElapsedFormat.timer(Int(e.timeIntervalSince(s))) }
            else { base = "Done" }
        case .failed: base = "Failed"
        case .stopped: base = "Stopped"
        case .queued: base = "Waiting to start"
        case .waitingForSlot: base = "Waiting for a slot"
        case .paused: base = "Paused"
        case .idle: base = "Idle"
        }
        guard let note, !note.isEmpty else { return base }
        return base + " · " + note
    }

    /// A subagent thread's title without the "[role] " prefix the orchestrator gives it before the
    /// model's title arrives; the role, then "Subagent", when it is empty.
    public static func cleanTitle(_ raw: String?, role: String?) -> String {
        var t = (raw ?? "").trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("["), let close = t.firstIndex(of: "]") {
            t = String(t[t.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        if !t.isEmpty { return t }
        let r = (role ?? "").trimmingCharacters(in: .whitespaces)
        return r.isEmpty ? "Subagent" : r
    }
}
