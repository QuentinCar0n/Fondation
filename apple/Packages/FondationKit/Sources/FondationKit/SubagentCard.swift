import SwiftUI
#if os(macOS)
import AppKit
#endif

// What a sub-agent's card shows and offers (#12), read once for every place that draws one: the
// card in the chat (Mac, iPhone, iPad), the Agents sheet and the Mac's Agents panel.

public struct SubagentCard: Equatable, Sendable {
    public let childThreadId: String?
    public let title: String
    public let state: AgentRunState
    public let startedAtMs: Int64?
    public let endedAtMs: Int64?
    /// What a waiting agent asks for, or "Opened as a chat".
    public let note: String?
    public let canPromote: Bool
    /// The agent failed or was stopped: its task can start again in a new agent.
    public let canRetry: Bool
    /// The agent has not ended, also when it waits for an answer or for its turn.
    public var canStop: Bool { canPromote && state.canStop }

    public var startedAt: Date? { startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    public var endedAt: Date? { endedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }

    /// A card the daemon keeps in step is the truth: only it knows "Waiting to start", "Waiting for
    /// a slot" and "Paused", which the agent's own thread shows as idle. The thread is read for a
    /// card of an older daemon, or one opened as a chat of its own.
    public init(_ item: TurnItem, child: ThreadSummary?) {
        let kind = item.kind
        childThreadId = kind.childThreadId
        title = AgentRunText.cleanTitle(child?.title ?? kind.title, role: kind.role)
        if SubagentCardState.isLive(kind) {
            state = AgentRunState(cardStatus: kind.status)
            startedAtMs = kind.startedAtMs
            endedAtMs = kind.endedAtMs
        } else {
            state = child.map(AgentRunState.init) ?? AgentRunState(cardStatus: kind.status)
            startedAtMs = child?.runState.startedAtMs ?? item.createdAtMs
            if let child {
                endedAtMs = child.runState.startedAtMs.flatMap { s in child.runState.durationMs.map { s + Int64($0) } }
            } else {
                endedAtMs = state != .working && item.updatedAtMs > item.createdAtMs ? item.updatedAtMs : nil
            }
        }
        if kind.status == SubagentCardState.promoted {
            note = "Opened as a chat"
        } else {
            note = state == .waiting ? SubagentCardState.waitNote(kind.pendingRequestKind) : nil
        }
        canPromote = SubagentCardState.canPromote(kind)
        canRetry = canPromote && (state == .failed || state == .stopped)
    }
}

/// Which cards of a turn's sub-agents show on iPhone and iPad.
public enum SubagentGroup {
    /// Every agent that has not ended or that failed, and the first two of the others. `more`: how
    /// many the "Show N more" button adds.
    public static func shown(_ states: [AgentRunState], all: Bool) -> (indices: [Int], more: Int) {
        let ended = states.indices.filter { !states[$0].canStop && states[$0] != .failed }
        let folded = Set(ended.dropFirst(2))
        return (states.indices.filter { all || !folded.contains($0) }, folded.count)
    }
}

extension ThreadSummary {
    /// A sub-agent of a chat of the list: it shows in that chat, not as a row of its own. "Open as
    /// Chat" gives it one. A pinned one, or one whose chat is gone, stays in the list.
    public func isListedInItsChat(among threads: [ThreadSummary]) -> Bool {
        guard linkOrigin == "delegate", pinned != true, let parentThreadId else { return false }
        return threads.contains { $0.id == parentThreadId }
    }
}

/// A sub-agent's task started again.
public enum SubagentRetry {
    /// The command: the same task, provider and model in a new sub-agent of the same chat, as the
    /// coordinator's own `agent_retry`. Nil when the thread is not a sub-agent or its task is gone.
    static func command(child: ThreadSummary, task: String?, newThreadId: String) -> [String: Any]? {
        guard child.linkOrigin == "delegate", let parent = child.parentThreadId,
              let task, !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var command: [String: Any] = [
            "type": "delegate_subagent",
            "parent_thread_id": parent,
            "child_thread_id": newThreadId,
            "role": role(child.title),
            "title": child.title, // the new card has the title of the first one, also a name given by hand
            "prompt": task,
            "provider_instance_id": child.providerInstanceId,
            "use_worktree": false,
        ]
        if let model = child.modelId { command["model_id"] = model }
        return command
    }

    /// The role of a sub-agent's title, "[role] task"; the title itself when it has none.
    static func role(_ title: String) -> String {
        if title.hasPrefix("["), let end = title.firstIndex(of: "]") {
            let role = title[title.index(after: title.startIndex)..<end].trimmingCharacters(in: .whitespaces)
            if !role.isEmpty { return role }
        }
        return String(AgentRunText.cleanTitle(title, role: "Agent").prefix(60))
    }

    /// The task a sub-agent was started with: the first message of its thread.
    static func task(_ items: [TurnItem]) -> String? {
        items.first { $0.kind.type == "user_message" && !($0.kind.text ?? "").isEmpty }?.kind.text
    }

    /// Agents being retried: a second tap while the first is on its way starts nothing.
    @MainActor static var underway: Set<String> = []
}

extension Notification.Name {
    /// A sub-agent's action the daemon refused or never got (`ActionFailure`), for the Mac's toasts.
    /// iPhone and iPad show every `actionFailure` already.
    public static let fondationSubagentActionFailed = Notification.Name("fondation.subagent.actionFailed")
}

extension FondationStoreViewModel {
    /// "Retry" on a sub-agent: its task runs again in a new sub-agent, with its own card. The old
    /// card keeps its end, so what went wrong can still be read.
    @discardableResult
    public func retrySubagent(threadId: String) async -> Bool {
        guard SubagentRetry.underway.insert(threadId).inserted else { return false }
        defer { SubagentRetry.underway.remove(threadId) }
        let title = "Couldn't retry the agent"
        var parts = URLComponents(url: baseURL.appendingPathComponent("api/threads/\(threadId)"), resolvingAgainstBaseURL: false)
        parts?.queryItems = [URLQueryItem(name: "before_ordinal", value: "40"), URLQueryItem(name: "limit", value: "40")]
        guard let url = parts?.url, let (data, response) = try? await daemonData(from: url) else {
            reportActionFailure(title, status: 0, body: Data(), envelope: nil)
            return subagentAction(false)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status), let page = try? JSONDecoder().decode(TimelinePage.self, from: data),
              let command = SubagentRetry.command(child: page.thread, task: SubagentRetry.task(page.items),
                                                  newThreadId: "thr_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        else {
            actionFailure = ActionFailure(title: title, message: "Its task can't be read any more. Ask for it again in the chat.",
                                          requestId: nil, canRetry: false)
            return subagentAction(false)
        }
        let ok = await postDispatch(failure: title, command)
        if ok { await refreshShell() }
        return subagentAction(ok)
    }

    /// "Stop" on a sub-agent, also while it waits for an answer.
    @discardableResult
    public func stopSubagent(threadId: String) async -> Bool {
        let ok = await postDispatch(failure: "Couldn't stop the agent",
                                    ["type": "cancel_run", "thread_id": threadId, "reason": "user_stop"])
        if ok { await refreshShell() }
        return subagentAction(ok)
    }

    /// Passes a failure to the Mac's toasts.
    func subagentAction(_ ok: Bool) -> Bool {
        #if os(macOS)
        if !ok, let failure = actionFailure {
            NotificationCenter.default.post(name: .fondationSubagentActionFailed, object: failure)
            dismissActionFailure()
        }
        #endif
        return ok
    }
}

/// The actions of a sub-agent's card, in its context menu: Stop, Retry, Open as Chat, Copy.
public struct SubagentCardActions: View {
    let childThreadId: String?
    let canPromote: Bool
    let canRetry: Bool
    let canStop: Bool
    let copyText: String?
    let store: FondationStoreViewModel?

    public init(childThreadId: String?, canPromote: Bool, canRetry: Bool, canStop: Bool, copyText: String? = nil, store: FondationStoreViewModel?) {
        self.childThreadId = childThreadId
        self.canPromote = canPromote
        self.canRetry = canRetry
        self.canStop = canStop
        self.copyText = copyText
        self.store = store
    }

    public var body: some View {
        if let childThreadId, let store {
            if canStop {
                Button(role: .destructive) { Task { await store.stopSubagent(threadId: childThreadId) } } label: {
                    Label("Stop", systemImage: "stop.circle")
                }
            }
            if canRetry {
                Button { Task { await store.retrySubagent(threadId: childThreadId) } } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
            }
            if canPromote {
                Button { Task { await store.promoteSubagent(threadId: childThreadId) } } label: {
                    Label("Open as Chat", systemImage: "arrow.up.forward.square")
                }
            }
        }
        if let copyText {
            Button { copy(copyText) } label: { Label("Copy", systemImage: "doc.on.doc") }
        }
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
