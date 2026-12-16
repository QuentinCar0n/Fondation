import Foundation

extension FondationStoreViewModel {
    /// Starts a chat from the Health page: a thread without a project titled "Health · ...", whose
    /// first message carries the health summary the user chose to attach.
    @discardableResult
    public func startHealthChat(title: String, message: String) async -> String? {
        guard let projectId = await ensureNoProject() else { return nil }
        let tid = await createThread(projectId: projectId, title: title)
        guard createThreadFailure == nil else { return nil }
        await sendTurn(text: message, threadId: tid)
        return tid
    }

    /// Chats started from Health, newest first (the Chats tab).
    public var healthChats: [HealthChatItem] {
        (shell?.activeThreads ?? [])
            .filter { $0.title.hasPrefix(healthChatTitlePrefix) }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
            .map { HealthChatItem(id: $0.id, title: $0.title, updatedAtMs: $0.updatedAtMs) }
    }
}
