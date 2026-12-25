import Foundation

/// Which chats wait for the person because of a chat under them (#12): a sub-agent or a side chat, at any
/// depth, as the daemon gives their requests to the chat (`child-requests`). One rule for the chat list
/// ("Needs you"), the bell, which counts each chat that `waitsOnAnswer`, the pill of the iPhone and iPad,
/// the banner of the Mac and the card above the composer.
public enum WaitingChats {
    /// The chats under `id` that wait for an answer, in the order of `threads`.
    public static func below(_ id: String, in threads: [ThreadSummary]) -> [ThreadSummary] {
        let waiting = threads.filter { $0.waitsOnAnswer && $0.id != id }
        guard !waiting.isEmpty else { return [] }
        let parents = parentById(threads)
        return waiting.filter { ancestors(of: $0.id, parents).contains(id) }
    }

    /// Every chat with a waiting chat under it.
    public static func above(_ threads: [ThreadSummary]) -> Set<String> {
        let waiting = threads.filter { $0.waitsOnAnswer && $0.parentThreadId != nil }
        guard !waiting.isEmpty else { return [] } // nearly always: a list asks for each of its rows
        let parents = parentById(threads)
        return waiting.reduce(into: []) { $0.formUnion(ancestors(of: $1.id, parents)) }
    }

    private static func parentById(_ threads: [ThreadSummary]) -> [String: String] {
        Dictionary(threads.compactMap { t in t.parentThreadId.map { (t.id, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    private static func ancestors(of id: String, _ parents: [String: String]) -> Set<String> {
        var found: Set<String> = [], at = id
        while let parent = parents[at], parent != id, found.insert(parent).inserted { at = parent }
        return found
    }
}
