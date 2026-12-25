import Foundation

// Live status line above the composer (design review 2026-12-18, [THR-1], [IOS-4]): what the
// thread is doing now, in one line, shared by the Mac and iOS. Pure: the view is ThreadStatusStrip.

public extension Notification.Name {
    /// Scrolls the open thread to its end (object: the thread id). Posted by the status line.
    static let fondationJumpToThreadEnd = Notification.Name("fondation.thread.jumpToEnd")
}

public extension ThreadSummary {
    /// Something to stop: the turn works, or waits for an approval. A card opened outside a turn has none.
    var hasOpenTurn: Bool { runState.isWorking || (runState.isAwaitingInput && waitsOnApproval) }
    /// A question card stops the turn that asks. A question asked outside a turn has nothing to stop.
    var questionHasTurn: Bool { runState.isWorking || runState.isAwaitingInput }
}

public struct ThreadStatusLine: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case working, needsApproval, needsAnswer, failed, readOnly

        /// Waiting for the user: one amber tone ([CORE-2] "Needs you").
        public var needsYou: Bool { self == .needsApproval || self == .needsAnswer }
    }

    public let kind: Kind
    /// "Working", "Needs your OK", "Question for you", "Failed", "View only on this connection".
    public let title: String
    /// Current step, approval target or failure cause. Nil when there is nothing to add.
    public let detail: String?
    /// Start of the run, for the Working timer.
    public let startedAt: Date?
    /// The thread was working when the Mac was last reachable. Nothing proves it still is, so the
    /// line says so quietly instead of counting hours ("Working · 48h 25m" with the Mac offline).
    public let stale: Bool

    public init(kind: Kind, title: String, detail: String? = nil, startedAt: Date? = nil, stale: Bool = false) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.startedAt = startedAt
        self.stale = stale
    }

    /// The line as shown while the Mac cannot be reached: a running turn becomes "Last seen
    /// working", with no timer and no step. Other lines are unchanged.
    public func whenDisconnected(_ connected: Bool) -> ThreadStatusLine {
        guard !connected, kind == .working else { return self }
        return ThreadStatusLine(kind: .working, title: "Last seen working", stale: true)
    }

    /// Shared status ([CORE-2]); nil for the read-only line, which is not a status.
    public var status: FStatus? {
        switch kind {
        case .working: .working
        case .needsApproval, .needsAnswer: .needsYou
        case .failed: .failed
        case .readOnly: nil
        }
    }

    /// SF Symbol of the state (shape, not only color, for color blindness: [CORE-5]).
    public var symbol: String { status?.symbol ?? "lock" }

    /// VoiceOver announcement on a change of state: no timer, so it is said once ([CORE-5]).
    public var announcement: String {
        [title, detail].compactMap { $0 }.joined(separator: ", ")
    }

    /// The line for a thread, from its summary and the items of its open page (empty when the page
    /// is another thread's). Nil when nothing runs and nothing waits.
    public static func of(thread: ThreadSummary?, items: [TurnItem], readOnly: Bool = false,
                          now: Date = .now) -> ThreadStatusLine? {
        guard let t = thread else { return nil }
        if readOnly { return ThreadStatusLine(kind: .readOnly, title: "View only on this connection") }
        let rs = t.runState
        let started = rs.startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        if let approval = openApproval(items) {
            return ThreadStatusLine(kind: .needsApproval, title: "Needs your OK", detail: approvalTarget(approval))
        }
        // The daemon counts an open question in pending_approvals too, with the request kind
        // "user_input": a question is not an approval ("Needs your OK" on a question, nightly E2E
        // 2026-12-19, mac-ref-question).
        if openQuestion(items) != nil || isQuestion(t) {
            return ThreadStatusLine(kind: .needsAnswer, title: "Question for you")
        }
        if t.pendingApprovals > 0 || t.pendingRequestKind == "approval" {
            return ThreadStatusLine(kind: .needsApproval, title: "Needs your OK")
        }
        if rs.isAwaitingInput {
            return ThreadStatusLine(kind: .needsAnswer, title: "Question for you")
        }
        if rs.isWorking {
            let step = rs.kind == "compacting" ? "Compacting the conversation" : currentStep(items, runId: rs.runId)
            return ThreadStatusLine(kind: .working, title: rs.kind == "starting" ? "Setting up" : "Working",
                                    detail: step, startedAt: started ?? now)
        }
        if ["failed", "error", "errored"].contains(rs.kind) {
            let human = HumanErrors.describe(code: rs.code, message: rs.message)
            return ThreadStatusLine(kind: .failed, title: "Failed", detail: human.title)
        }
        return nil
    }

    /// The line the strip above the composer draws. An open approval or question card on the page is
    /// already the signal (one signal per state, design audit P0-3): the strip stays quiet until the
    /// card is answered. Without the card on the page (another thread's page, a child thread), it shows.
    public static func strip(thread: ThreadSummary?, items: [TurnItem], readOnly: Bool = false,
                             awayFromEnd: Bool = true, now: Date = .now) -> ThreadStatusLine? {
        guard let line = of(thread: thread, items: items, readOnly: readOnly, now: now) else { return nil }
        // A running turn shows once, inline at the end of the thread, with its timer and its step
        // (InlineWorking): a second "Working" pill above the composer only repeated it (issue #5).
        if line.kind == .working { return nil }
        if line.kind == .needsApproval, openApproval(items) != nil { return nil }
        // Same for an open question: its card above the composer asks it, the strip would only
        // repeat it (status said three times on the Mac question screen, nightly E2E 2026-12-19).
        if line.kind == .needsAnswer, openQuestion(items) != nil { return nil }
        // The phone has a single recovery action on the failure itself. Keep a jump
        // back to it while reading history, and keep the explanation if no row loaded.
        if line.kind == .failed, !awayFromEnd, let thread,
           let error = items.last(where: { $0.kind.type == "error" && $0.threadId == thread.id }),
           thread.runState.runId == nil || thread.runState.runId == error.runId,
           !TimelineFailureItemRow.handledSince(error, in: items) { return nil }
        return line
    }

    /// Only a live, answerable card can take the place of the phone's message composer.
    /// Old requests can remain in history after a cancellation or a run change.
    public static func answerCard(thread: ThreadSummary, items: [TurnItem]) -> TurnItem? {
        guard thread.runState.isAwaitingInput, let run = thread.runState.runId,
              thread.pendingRequestKind == nil || isQuestion(thread) else { return nil }
        return items.last { $0.threadId == thread.id && $0.runId == run && isOpenQuestion($0) }
    }

    /// The question a chat opens at, its title on screen: the one of the turn, or one asked outside a
    /// turn while no turn works. The composer stays for the second one. The approval of a saved password
    /// counts as a question: its item and its site are read before its buttons.
    public static func openingQuestion(thread: ThreadSummary, items: [TurnItem]) -> TurnItem? {
        if let card = answerCard(thread: thread, items: items) { return card }
        guard !thread.runState.isWorking else { return nil }
        let waiting = thread.runState.isAwaitingInput
        let run = waiting ? thread.runState.runId : PendingRequest.standaloneRunId
        return items.last {
            $0.threadId == thread.id && $0.runId == run
                && ($0.isSecretApproval && isOpenApproval($0) || !waiting && isOpenQuestion($0))
        }
    }

    /// The thread waits on a question (the daemon also counts it in pending_approvals).
    static func isQuestion(_ t: ThreadSummary) -> Bool {
        t.pendingRequestKind == "user_input"
    }

    static let approvalPlaceholder = "Answer above, or type to redirect"

    /// The same placeholder at the accessibility text sizes: a few words, or it takes three lines of
    /// the screen that shows the request (#21).
    public static func largeTextPlaceholder(_ placeholder: String) -> String {
        placeholder == approvalPlaceholder ? "Answer above" : placeholder
    }

    /// Composer placeholder while the thread waits for the user ([THR-1]). Nil: keep the usual one.
    public static func composerPlaceholder(_ thread: ThreadSummary?) -> String? {
        guard let t = thread else { return nil }
        // A request made outside any turn is answered on its card: text typed here is a new message.
        guard t.runState.isAwaitingInput else { return nil }
        if isQuestion(t) { return "Type your answer" }
        return t.pendingApprovals > 0 || t.pendingRequestKind == "approval" ? approvalPlaceholder : "Type your answer"
    }

    // MARK: - Items

    /// The open approval request of the page (no decision yet), latest first.
    public static func openApproval(_ items: [TurnItem]) -> TurnItem? {
        items.last(where: isOpenApproval)
    }

    private static func isOpenApproval(_ item: TurnItem) -> Bool {
        item.kind.type == "approval_request" && item.kind.requestId != nil && item.kind.decision == nil
    }

    static func openQuestion(_ items: [TurnItem]) -> TurnItem? {
        items.last(where: isOpenQuestion)
    }

    private static func isOpenQuestion(_ item: TurnItem) -> Bool {
        item.kind.type == "user_input_request" && item.kind.requestId != nil
            && item.kind.answer == nil && item.kind.answers == nil && item.kind.answered != true
    }

    /// What the approval is for: the title of the request when it has one of its own, and the command.
    public static func approvalTarget(_ item: TurnItem) -> String? { approvalExcerpt(item)?.text }

    /// The same, and whether it is the whole request.
    public static func approvalExcerpt(_ item: TurnItem, room: ApprovalExcerpt.Room = .activity) -> ApprovalExcerpt? {
        if let secret = item.secretApprovalShortTitle { return ApprovalExcerpt(secret, room: room) }
        // The action of a bot says it all.
        if item.isBotRequest, let action = item.kind.command, !action.isEmpty {
            return ApprovalExcerpt(BotApprovalText.humanize(action), room: room)
        }
        return ApprovalExcerpt(title: item.kind.title, command: item.kind.command, path: item.kind.path, room: room)
    }

    /// The step the agent is on: the latest work item of the run, in plain words.
    public static func currentStep(_ items: [TurnItem], runId: String?) -> String? {
        let run = items.reversed().prefix { runId == nil || $0.runId == runId || $0.runId.isEmpty || $0.hasToolRunId }
        // An in-progress todo is the clearest "what now": prefer it when the run has one.
        if let todo = run.first(where: { $0.kind.type == "todo_list" }),
           let active = todo.kind.items?.first(where: { $0.status == "in_progress" }) {
            return short(active.title)
        }
        // Two commands at once: the one that still runs, even when the other started after it.
        if let running = run.first(where: { $0.stepState == .running }) { return step(running) }
        // A step that ended says nothing about now, nor do the ones before it.
        guard let latest = run.first(where: { step($0) != nil }) else { return nil }
        let ended = latest.kind.background == true || latest.stepState != nil && latest.kind.type != "file_change"
        return ended ? nil : step(latest)
    }

    static func step(_ item: TurnItem) -> String? {
        let k = item.kind
        switch k.type {
        case "command_execution":
            guard let c = k.command, !c.isEmpty else { return "Running a command" }
            return "Running " + (short(c, max: 40) ?? c)
        case "file_change":
            guard let p = k.path, !p.isEmpty else { return "Editing files" }
            return "Editing " + (p as NSString).lastPathComponent
        case "file_search": return "Searching files"
        case "web_search": return "Searching the web"
        case "dynamic_tool":
            let name = k.name ?? ""
            if let label = ToolActivity.label(name: name, summary: k.summary, status: k.status) { return label }
            return name.isEmpty ? "Using a tool" : "Using " + ToolActivity.bareName(name)
        case "subagent":
            let who = k.subagentName ?? k.role ?? ""
            return who.isEmpty ? "Running a subagent" : "Running " + who
        case "reasoning": return "Thinking"
        case "assistant_message": return k.streaming == true ? "Writing the reply" : nil
        case "compaction": return "Compacting the conversation"
        default: return nil
        }
    }

    /// First line, trimmed and cut to `max` characters.
    static func short(_ s: String, max: Int = 60) -> String? {
        let line = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        return t.count > max ? String(t.prefix(max - 1)) + "…" : t
    }
}
