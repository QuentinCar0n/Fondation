import Foundation

extension FondationStoreViewModel {
    /// Asks the daemon for a new chat. The same id and key on every try: a creation whose answer was lost
    /// does not make a second chat.
    func postCreateThread(id: String, projectId: String, title: String, provider: String, modelId: String?, runtimeMode: String,
                          interactionMode: String, useWorktree: Bool, baseBranch: String?, isSideChat: Bool = false,
                          parentThreadId: String? = nil, idempotencyKey: String?) async -> OutboxReply {
        let (status, body) = await postJSONWithStatus("api/dispatch", body: ["idempotency_key": idempotencyKey ?? MessageOutbox.newIdempotencyKey(), "command": [
            "type": "create_thread",
            "thread_id": id,
            "project_id": projectId,
            "title": title,
            "provider_instance_id": provider,
            "model_id": modelId as Any,
            "runtime_mode": runtimeMode,
            "interaction_mode": interactionMode,
            "use_worktree": useWorktree,
            "base_branch": baseBranch as Any,
            "parent_thread_id": parentThreadId as Any,
            "link_origin": NSNull(),
            "is_side_chat": isSideChat
        ] as [String: Any]])
        if (200..<300).contains(status) { return OutboxReply(status: status) }
        // The daemon's own words, else a plain sentence.
        let text = String(data: body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return OutboxReply(status: status, failure: text.isEmpty || status == 0 ? "An error occurred." : text)
    }
}
