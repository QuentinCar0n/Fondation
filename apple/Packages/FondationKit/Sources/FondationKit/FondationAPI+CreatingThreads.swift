import Foundation

// A chat shown before the host knows it (#16, #26). The person sends the first message of a new chat: its
// id is made on this device, the message is in the outbox, and the chat opens at once on a page that holds
// this message. The outbox creates the chat and sends the message behind it. Until the host's page carries
// the message, the local one keeps its place, so nothing jumps and no "not found" state shows.

struct CreatingThread {
    var summary: ThreadSummary
    /// The first message, as the timeline shows it. Its ordinal 0 puts it before anything of the host.
    var first: TurnItem
    var environment: String?
    /// The host has the chat: its page can be asked for.
    var created: Bool
    /// The chat came in a shell of the host: the lists no longer need the local row.
    var listed = false
}

@MainActor
extension FondationStoreViewModel {
    /// The chat of this first message exists here at once. `select` opens it.
    public func beginThread(for m: OutboxMessage, select: Bool = true) {
        guard let c = m.create, creating[m.threadId] == nil, let summary = Self.localSummary(m, c),
              let first = Self.localMessage(m) else { return }
        creating[m.threadId] = CreatingThread(summary: summary, first: first, environment: m.environment, created: c.done)
        if let s = shell {
            shell = ShellSnapshot(environment: s.environment, projects: s.projects, activeThreads: [summary] + s.activeThreads.filter { $0.id != summary.id },
                                  settledCount: s.settledCount, cursorSeq: s.cursorSeq)
        }
        guard select else { return }
        listsLater.until = ContinuousClock.now + listsLater.time
        selectedThreadId = m.threadId
        showCreatingPage(m.threadId)
    }

    /// The host does not have this chat yet.
    public func isCreating(_ threadId: String?) -> Bool { threadId.flatMap { creating[$0] }.map { !$0.created } ?? false }

    /// The host took the chat.
    func creatingAccepted(_ threadId: String) { creating[threadId]?.created = true }

    /// The first message was taken back before the chat existed: there is no chat.
    public func dropCreating(_ threadId: String) {
        guard isCreating(threadId) else { return }
        creating[threadId] = nil
        if let s = shell {
            shell = ShellSnapshot(environment: s.environment, projects: s.projects, activeThreads: s.activeThreads.filter { $0.id != threadId },
                                  settledCount: s.settledCount, cursorSeq: s.cursorSeq)
        }
        forgetCachedPage(threadId: threadId)
        if selectedThreadId == threadId { selectedThreadId = nil; currentPage = nil }
    }

    /// The host has the chat but refused its first message: the chat stays, empty.
    func dropFirstMessage(_ threadId: String) {
        guard let c = creating.removeValue(forKey: threadId), let page = currentPage, page.thread.id == threadId else { return }
        let items = page.items.filter { $0.id != c.first.id }
        currentPage = TimelinePage(thread: page.thread, items: items, hasEarlier: page.hasEarlier, gapBeforeOrdinal: page.gapBeforeOrdinal,
                                   totalItems: UInt64(items.count))
    }

    /// A shell of the host with the chats it does not know yet, most recent first.
    func withCreating(_ snap: ShellSnapshot) -> ShellSnapshot {
        guard !creating.isEmpty else { return snap }
        let known = Set(snap.activeThreads.map(\.id))
        for id in creating.keys where known.contains(id) {
            creating[id]?.listed = true
            creating[id]?.created = true
        }
        let added = creating.values
            .filter { !$0.listed && !known.contains($0.summary.id) && ($0.environment == nil || $0.environment == snap.environment.environmentId) }
            .map(\.summary).sorted { $0.updatedAtMs > $1.updatedAtMs }
        guard !added.isEmpty else { return snap }
        return ShellSnapshot(environment: snap.environment, projects: snap.projects, activeThreads: added + snap.activeThreads,
                             settledCount: snap.settledCount, cursorSeq: snap.cursorSeq)
    }

    /// Puts the local page of a chat being created on screen. False: the host has the chat.
    @discardableResult
    func showCreatingPage(_ threadId: String) -> Bool {
        guard let c = creating[threadId], !c.created else { return false }
        if currentPage?.thread.id != threadId {
            currentPage = TimelinePage(thread: c.summary, items: [c.first], hasEarlier: false, gapBeforeOrdinal: nil, totalItems: 1)
        }
        return true
    }

    /// A page of the host, or one the stream changed: the first message is there once, local until the host
    /// has it.
    func settlingFirstMessage(_ page: TimelinePage) -> TimelinePage {
        guard let c = creating[page.thread.id] else { return page }
        var items = page.items.filter { $0.id != c.first.id }
        if items.contains(where: { $0.kind.type == "user_message" }) {
            if c.listed { creating[page.thread.id] = nil }
        } else {
            items.insert(c.first, at: 0)
        }
        guard items != page.items else { return page }
        return TimelinePage(thread: page.thread, items: items, hasEarlier: page.hasEarlier, gapBeforeOrdinal: page.gapBeforeOrdinal,
                            totalItems: max(page.totalItems, UInt64(items.count)))
    }

    /// The first message of this chat is rising from the composer (FirstMessageFlight).
    func firstMessageFlies(_ threadId: String) -> Bool {
        creating[threadId].map { FirstMessageFlight.shared.isFlying($0.first.id) } ?? false
    }

    /// Returns once the first message on screen, if one moves, is at its place.
    func firstMessageLanded() async {
        guard let id = selectedThreadId, let c = creating[id] else { return }
        await FirstMessageFlight.shared.landed(c.first.id)
    }

    /// Like postDispatch, but keeps the daemon's refusal (HTTP 400 body) in `sendTurnFailure`.
    func postDispatchReportingRefusal(_ command: [String: Any], idempotencyKey: String? = nil) async -> OutboxReply {
        let envelope: [String: Any] = ["idempotency_key": idempotencyKey ?? "k_\(UUID().uuidString)", "command": command]
        var (status, data) = await postJSONWithStatus("api/dispatch", body: envelope)
        // Relais instable : même clé d'idempotence, le daemon ignore un doublon déjà reçu.
        var tries = 0
        while (status == 0 || status >= 500), tries < 2 {
            tries += 1
            try? await Task.sleep(for: .milliseconds(800 * tries))
            (status, data) = await postJSONWithStatus("api/dispatch", body: envelope)
        }
        lastSendTurnStatus = status
        let failure = Self.dispatchFailureMessage(status: status, body: data)
        if let failure { sendTurnFailure = failure }
        return OutboxReply(status: status, failure: failure)
    }

    nonisolated static func localMessageId(_ runId: String) -> String { "local_\(runId)" }

    private static func localSummary(_ m: OutboxMessage, _ c: OutboxMessage.Create) -> ThreadSummary? {
        decoded(["id": m.threadId, "project_id": c.projectId, "title": c.title, "provider_instance_id": c.provider,
                 "model_id": c.model as Any? ?? NSNull(), "runtime_mode": m.runtimeMode ?? "auto",
                 "interaction_mode": m.interactionMode ?? "default", "run_state": ["kind": "idle"], "last_seq": 0,
                 "pending_approvals": 0, "diff_added": 0, "diff_removed": 0, "updated_at_ms": m.createdAtMs])
    }

    private static func localMessage(_ m: OutboxMessage) -> TurnItem? {
        let runId = m.runId ?? m.id
        let files: [[String: Any]] = (m.attachments ?? []).map {
            ["hash_blake3": $0.hashBlake3, "filename": $0.filename, "mime": $0.mime, "size_bytes": $0.sizeBytes]
        }
        return decoded(["id": localMessageId(runId), "thread_id": m.threadId, "run_id": runId, "ordinal": 0,
                        "created_at_ms": m.createdAtMs, "updated_at_ms": m.createdAtMs,
                        "kind": ["type": "user_message", "text": m.text, "attachments": files] as [String: Any]])
    }

    private static func decoded<T: Decodable>(_ json: [String: Any]) -> T? {
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
