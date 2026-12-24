import Foundation

/// The app's store sends for the outbox.
extension FondationStoreViewModel: OutboxHost {
    public var outboxEnvironment: String? { shell?.environment.environmentId }

    /// A chat that works takes the message as a follow-up: the daemon queues it or steers with it (#11). A
    /// message for another provider goes out as a turn, which the daemon runs after the current one, with
    /// the switch.
    public func outboxRoute(_ m: OutboxMessage) -> MessageRoute {
        let thread = m.threadId == selectedThreadId ? selectedThread : shell?.activeThreads.first { $0.id == m.threadId }
        guard let thread, thread.runState.isWorking else { return .turn }
        if let p = m.provider, !p.isEmpty, p != thread.providerInstanceId { return .turn }
        return .followUp(m.followUp ?? "auto")
    }

    public func outboxCreate(_ m: OutboxMessage) async -> OutboxReply {
        guard let c = m.create else { return OutboxReply(status: 200) }
        var projectId = c.projectId
        if projectId == Project.noProjectId {
            // "Just chat": its project is made the first time.
            guard let id = await ensureNoProject() else { return OutboxReply(status: 0) }
            projectId = id
        }
        let reply = await postCreateThread(id: m.threadId, projectId: projectId, title: c.title, provider: c.provider, modelId: c.model,
                                      runtimeMode: m.runtimeMode ?? "auto", interactionMode: m.interactionMode ?? "default",
                                      useWorktree: c.useWorktree, baseBranch: c.baseBranch, idempotencyKey: c.key)
        if OutboxSendOutcome.of(status: reply.status) == .sent {
            creatingAccepted(m.threadId)
            Task { await refreshShell() } // the message does not wait for the lists
        }
        return reply
    }

    /// Without a permission mode the chat keeps its own: a mode sent here replaces it for good.
    public func outboxSend(_ m: OutboxMessage) async -> OutboxReply {
        let reply = await sendTurn(text: m.text, threadId: m.threadId, attachments: m.attachments ?? [], provider: m.provider, modelId: m.model,
                       runtimeMode: m.runtimeMode, interactionMode: m.interactionMode, effort: m.effort, thinking: m.thinking,
                       fastMode: m.fastMode, agent: m.agent, selects: m.selects, runId: m.runId, idempotencyKey: m.idempotencyKey,
                       route: m.route)
        switch OutboxSendOutcome.of(status: reply.status) {
        case .sent: break
        case .retryLater: sendTurnFailure = nil // the bubble says it, with Retry: no second notice
        case .refused: dropFirstMessage(m.threadId) // its text returns to the composer
        }
        return reply
    }
}
