import Foundation

/// The latest messages of the chats opened, or about to be opened, since the app started. The Mac
/// shows this copy the moment a chat is clicked; the daemon's page replaces it when it arrives.
/// Without it, every click emptied the timeline for the length of a request, which is easy to see
/// when the machine is busy. In memory only: the iPhone keeps its copies on disk (ThreadPageCache).
struct RecentThreadPages: Sendable {
    /// Threads kept; the one kept or updated longest ago goes first.
    static let capacity = 24

    /// Threads whose page is on its way (`prefetchThread`).
    var loading: Set<String> = []
    private var pages: [String: TimelinePage] = [:]
    private var order: [String] = []

    func page(_ threadId: String) -> TimelinePage? { pages[threadId] }

    /// Keeps the newest items of `page`, unless the copy held is newer (a slow prefetch that lands
    /// after the thread was opened and left).
    mutating func keep(_ page: TimelinePage) {
        let id = page.thread.id
        if let held = pages[id], held.thread.lastSeq > page.thread.lastSeq { return }
        pages[id] = ThreadPageCache.trimmed(page)
        order.removeAll { $0 == id }
        order.append(id)
        if order.count > Self.capacity { pages[order.removeFirst()] = nil }
    }

    mutating func forget(_ threadId: String) {
        pages[threadId] = nil
        order.removeAll { $0 == threadId }
    }
}
