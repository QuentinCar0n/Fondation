import Foundation
import Observation

// Coordinator chats, issue #12: a per-chat switch, off by default (owner decision 1). In
// coordinator mode the chat stays free: it answers quick questions and starts sub-agents in the
// background for real work, each shown as a live card, each result as a report card.

public enum CoordinatorMode {
    /// Menu words, the same on the Mac and on iPhone and iPad.
    public static let title = "Coordinator Mode"
    public static let symbol = "person.2.wave.2"
    /// Toast after the switch.
    public static func confirmation(_ on: Bool) -> String {
        on ? "Coordinator mode on: real work goes to background agents" : "Coordinator mode off"
    }

    /// A sub-agent cannot coordinate (one level only, owner decision 6), and the main chat always
    /// does (#28): no switch on their menus.
    public static func canSwitch(_ thread: ThreadSummary) -> Bool {
        thread.linkOrigin != "delegate" && thread.isSideChat != true && !MainChat.isMain(thread)
    }

    /// Why the switch is off for this chat's provider, if it is: an ACP agent that takes no HTTP
    /// MCP server cannot reach the sub-agent tools (the daemon refuses the same way). An agent
    /// nobody asked yet is not refused here: the daemon asks it at the switch.
    public static func unavailableReason(_ thread: ThreadSummary, providers: [ProviderInstanceStatus]) -> String? {
        guard !thread.isCoordinator,
              let p = providers.first(where: { $0.instanceId == thread.providerInstanceId }),
              p.driverKind == "acp", p.capabilities?.canInjectMcp != true,
              p.capabilities?.mcpUnchecked != true else { return nil }
        return "\(p.label) can't run sub-agents: it can't use Fondation's tools."
    }

    /// The agent the daemon asks first when this chat's switch is turned on (up to 10 seconds): an
    /// ACP agent that has not said yet if it takes Fondation's tools. Nil: the switch is immediate.
    public static func agentToAsk(_ thread: ThreadSummary, providers: [ProviderInstanceStatus]) -> String? {
        guard !thread.isCoordinator,
              let p = providers.first(where: { $0.instanceId == thread.providerInstanceId }), p.driverKind == "acp",
              p.capabilities?.canInjectMcp != true, p.capabilities?.mcpUnchecked == true else { return nil }
        return p.label
    }

    /// Words while the daemon asks the agent.
    public static func checking(_ agent: String) -> String { "Checking \(agent)…" }

    /// What the switch in the chat's menu shows.
    public enum SwitchState: Equatable, Sendable {
        case ready
        /// The daemon asks the agent: the switch waits, with the line under it.
        case checking(String)
        /// The switch is off, with the reason under it.
        case unavailable(String)

        public var isEnabled: Bool { self == .ready }
        /// The line under the switch.
        public var line: String? {
            switch self {
            case .ready: return nil
            case .checking(let line), .unavailable(let line): return line
            }
        }
    }

    public static func switchState(_ thread: ThreadSummary, providers: [ProviderInstanceStatus], checking: String?) -> SwitchState {
        if let checking { return .checking(Self.checking(checking)) }
        return unavailableReason(thread, providers: providers).map(SwitchState.unavailable) ?? .ready
    }

    /// The chat a notification about `threadId` opens: a coordinator's sub-agent opens its
    /// coordinator (its card, report and question are there); any other chat opens itself.
    public static func openTarget(_ threadId: String, threads: [ThreadSummary]) -> String {
        guard let t = threads.first(where: { $0.id == threadId }), t.linkOrigin == "delegate",
              let parent = t.parentThreadId,
              threads.first(where: { $0.id == parent })?.isCoordinator == true else { return threadId }
        return parent
    }

    /// Settings > Agents: sub-agents of one coordinator chat that run at once (#12), and turns one
    /// provider account runs at once. The others wait.
    public static let defaultMaxChildren = 4
    public static let defaultMaxTurnsPerAccount = 6
    public static let limitRange = 1...12
}

/// Chats whose agent is being asked if it can run sub-agents, with the agent's name.
@Observable
@MainActor
public final class CoordinatorChecks {
    public static let shared = CoordinatorChecks()
    public private(set) var agents: [String: String] = [:]

    func begin(_ threadId: String, agent: String) { agents[threadId] = agent }
    func end(_ threadId: String) { agents[threadId] = nil }
}

extension FondationStoreViewModel {
    /// The switch of one chat's menu, now.
    public func coordinatorSwitch(_ thread: ThreadSummary) -> CoordinatorMode.SwitchState {
        CoordinatorMode.switchState(thread, providers: providers, checking: CoordinatorChecks.shared.agents[thread.id])
    }

    /// Turns coordinator mode on or off for one chat (`set_thread_mode`). A refusal is in
    /// `actionFailure`, in the daemon's words.
    @discardableResult
    public func setCoordinatorMode(threadId: String, on: Bool) async -> Bool {
        let thread = shell?.activeThreads.first { $0.id == threadId } ?? currentPage.flatMap { $0.thread.id == threadId ? $0.thread : nil }
        let asked = on ? thread.flatMap { CoordinatorMode.agentToAsk($0, providers: providers) } : nil
        if let asked { CoordinatorChecks.shared.begin(threadId, agent: asked) }
        let ok = await postDispatch(failure: "Couldn't change coordinator mode", [
            "type": "set_thread_mode",
            "thread_id": threadId,
            "mode": on ? "coordinator" : "normal",
        ])
        if asked != nil {
            // The agent's answer is known now: the switch follows it.
            CoordinatorChecks.shared.end(threadId)
            await refreshProviders()
        }
        await refreshShell()
        return ok
    }

    /// "Open as Chat" (#12): the sub-agent becomes a chat of its own in the list; its card stays.
    @discardableResult
    public func promoteSubagent(threadId: String) async -> Bool {
        let ok = await postDispatch(failure: "Couldn't open the agent as a chat", [
            "type": "promote_subagent",
            "thread_id": threadId,
        ])
        await refreshShell()
        return subagentAction(ok)
    }
}
