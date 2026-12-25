import Foundation

/// A message typed for the side chat (#16). Its ids are made once: the same text sent again after a lost
/// answer runs once, as in the outbox.
public struct SideChatMessage: Equatable, Sendable {
    public let parent: String?
    var message: OutboxMessage
    /// Why the host did not take it.
    public internal(set) var failure: String?

    /// The side chat on screen does not take it: it starts its own (`/side`).
    private(set) var new = false

    /// `project`: where a new side chat goes, when `parent` has none yet.
    public init(text: String, files: [AssetRef], parent: String?, project: String?, provider: String, new: Bool = false,
                followUp: String? = nil) {
        self.parent = parent
        self.new = new
        message = OutboxMessage(threadId: MessageOutbox.newThreadId(), text: text, attachments: files)
        message.followUp = followUp
        if let project {
            let title = String((text.isEmpty ? files.first?.filename ?? "Side chat" : text).prefix(48))
            message.create = .init(projectId: project, title: title, provider: provider)
        }
    }

    /// The same words sent again from the same chat keep the ids of the first try.
    func isSame(_ o: SideChatMessage) -> Bool {
        parent == o.parent && message.text == o.message.text && message.attachments == o.message.attachments
    }

    /// Sent again: the ids of the first try, with what the person chose this time (#11).
    func chosen(as o: SideChatMessage) -> SideChatMessage {
        var m = self
        m.message.followUp = o.message.followUp
        if case .followUp = m.message.route { m.message.route = .followUp(o.message.followUp ?? "auto") }
        return m
    }

    /// "Ask each time" asks before a message that leaves while the side chat works (#11).
    static func asks(setting: String, thread: ThreadSummary?) -> Bool {
        setting == FollowUpSettingValue.ask && thread?.runState.isWorking == true
    }
}

@MainActor
extension FondationStoreViewModel {
    /// Sends to the side chat on screen, or makes one. nil: the host took it. Otherwise the message with its
    /// failure: the caller gives its text back, and passes it as `last` when the person sends again.
    public func sendSideChat(_ message: SideChatMessage, last: SideChatMessage? = nil) async -> SideChatMessage? {
        var m = last.flatMap { $0.isSame(message) ? $0.chosen(as: message) : nil } ?? message
        m.failure = await trySideChat(&m)
        return m.failure == nil ? nil : m
    }

    private func trySideChat(_ m: inout SideChatMessage) async -> String? {
        let fallback = "An error occurred."
        if m.message.route == nil {
            // The first try decides: this side chat, or a new one.
            if !m.new, let open = sideChatThreadId { m.message = m.message.addressed(to: open) }
            else if m.message.create == nil { return fallback }
        }
        let tid = m.message.threadId
        if let c = m.message.create, !c.done {
            let r = await postCreateThread(id: tid, projectId: c.projectId, title: c.title, provider: c.provider, modelId: c.model,
                                           runtimeMode: "auto", interactionMode: "default", useWorktree: false, baseBranch: nil,
                                           isSideChat: true, parentThreadId: m.parent, idempotencyKey: c.key)
            guard OutboxSendOutcome.of(status: r.status) == .sent else { return r.failure ?? fallback }
            m.message.create?.done = true
            // Another chat opened meanwhile: its own side chat stays on screen.
            if selectedThreadId == m.parent { await loadSideChat(tid) }
        }
        if m.message.route == nil { m.message.route = outboxRoute(m.message) }
        var reply = await outboxSend(m.message)
        if reply.busy {
            m.message.route = .followUp(m.message.followUp ?? "auto")
            reply = await outboxSend(m.message)
        }
        return OutboxSendOutcome.of(status: reply.status) == .sent ? nil : reply.failure ?? fallback
    }
}

extension OutboxMessage {
    /// The same message for a chat that exists.
    func addressed(to thread: String) -> OutboxMessage {
        var m = OutboxMessage(threadId: thread, text: text, attachments: attachments ?? [], runId: runId, idempotencyKey: idempotencyKey)
        m.followUp = followUp
        return m
    }
}
