import Foundation

extension FondationStoreViewModel {
    /// Opens chat `id` from anywhere: a row, the main chat, a notice, a schedule. It reads the page of
    /// the chat, then the files and Git of its project. `selectedThreadId` alone reads nothing.
    /// Asked for the chat that is already open, nothing changes in the store: the notification tells the
    /// window, which may show another page over that chat.
    public func openChat(_ id: String) {
        if selectedThreadId == id { NotificationCenter.default.post(name: .fondationOpenChatAskedAgain, object: self) }
        Task { await showChat(id) }
    }

    func showChat(_ id: String) async {
        await loadThread(id)
        // Another chat was opened while this one was read.
        guard selectedThreadId == id, let project = selectedThread?.projectId else { return }
        await refreshProjectContext(projectId: project)
    }
}

public extension Notification.Name {
    /// The open chat was asked for again (`openChat`). The object is the store.
    static let fondationOpenChatAskedAgain = Notification.Name("fondation.openChatAskedAgain")
}
