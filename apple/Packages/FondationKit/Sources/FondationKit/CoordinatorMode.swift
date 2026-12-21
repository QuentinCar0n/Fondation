import Foundation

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

    /// A sub-agent cannot coordinate (one level only, owner decision 6): no switch on its menu.
    public static func canSwitch(_ thread: ThreadSummary) -> Bool {
        thread.linkOrigin != "delegate" && thread.isSideChat != true
    }

    /// Why the switch is off for this chat's provider, if it is: an ACP agent that takes no HTTP
    /// MCP server cannot reach the sub-agent tools (the daemon refuses the same way).
    public static func unavailableReason(_ thread: ThreadSummary, providers: [ProviderInstanceStatus]) -> String? {
        guard !thread.isCoordinator,
              let p = providers.first(where: { $0.instanceId == thread.providerInstanceId }),
              p.driverKind == "acp", p.capabilities?.canInjectMcp != true else { return nil }
        return "\(p.label) can't run sub-agents: it can't use Fondation's tools."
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

extension FondationStoreViewModel {
    /// Turns coordinator mode on or off for one chat (`set_thread_mode`).
    @discardableResult
    public func setCoordinatorMode(threadId: String, on: Bool) async -> Bool {
        let ok = await postDispatch(failure: "Couldn't change coordinator mode", [
            "type": "set_thread_mode",
            "thread_id": threadId,
            "mode": on ? "coordinator" : "normal",
        ])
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
        return ok
    }
}
