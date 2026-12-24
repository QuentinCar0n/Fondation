import Foundation

extension FondationStoreViewModel {
    /// Opens chat `id` from anywhere: a row, the main chat, a notice, a schedule. It reads the page of
    /// the chat, then the files and Git of its project. `selectedThreadId` alone reads nothing.
    public func openChat(_ id: String) {
        Task { await showChat(id) }
    }

    func showChat(_ id: String) async {
        await loadThread(id)
        // Another chat was opened while this one was read.
        guard selectedThreadId == id, let project = selectedThread?.projectId else { return }
        await refreshProjectContext(projectId: project)
    }
}
