import Foundation
import Observation

// Live updates of the open thread, applied from the event stream itself (design/perf/chat-perf-2026-12-15.md).
//
// A `turn_item_upserted` event carries the whole item. Before, every event (20 per second while a reply
// streams) made the app fetch the whole page again and decode it on the main thread. Now the item replaces
// its row in place, or is appended when it is the next one, and the page is fetched only when the event
// cannot be applied (an item that would leave a hole, a thread that is not shown).

@MainActor
extension FondationStoreViewModel {
    /// Applies a `turn_item_upserted` event to the open thread or side chat. False: refetch instead.
    func applyStreamedItem(_ event: [String: Any]) -> Bool {
        guard let threadId = event["thread_id"] as? String else { return false }
        let onMain = currentPage?.thread.id == threadId
        let onSide = sideChatPage?.thread.id == threadId
        // Another thread: nothing shown changes (its row in the sidebar follows `thread_upserted`).
        guard onMain || onSide else { return threadId != selectedThreadId && threadId != sideChatThreadId }
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let item = try? JSONDecoder().decode(TurnItem.self, from: data) else { return false }
        // A newer snapshot of a reply that is still streaming: only its row changes (`TimelineLiveStream`),
        // the page and every other row stay as they are.
        if TimelineLiveStream.shared.absorb(item, current: onMain ? currentPage : sideChatPage) { return true }
        if onMain {
            guard let page = currentPage, let next = Self.applying(item, to: page) else { return false }
            currentPage = next
        }
        if onSide {
            guard let page = sideChatPage, let next = Self.applying(item, to: page) else { return false }
            sideChatPage = next
        }
        return true
    }

    /// Applies a `thread_upserted` event to the open thread's summary (run state, title) at once; the
    /// shell and the page refresh follow as before.
    func applyStreamedThread(_ event: [String: Any]) {
        guard let id = event["id"] as? String,
              currentPage?.thread.id == id || sideChatPage?.thread.id == id,
              let data = try? JSONSerialization.data(withJSONObject: event),
              let thread = try? JSONDecoder().decode(ThreadSummary.self, from: data) else { return }
        if let p = currentPage, p.thread.id == id, p.thread != thread {
            currentPage = TimelinePage(thread: thread, items: p.items, hasEarlier: p.hasEarlier,
                                       gapBeforeOrdinal: p.gapBeforeOrdinal, totalItems: p.totalItems)
        }
        if let p = sideChatPage, p.thread.id == id, p.thread != thread {
            sideChatPage = TimelinePage(thread: thread, items: p.items, hasEarlier: p.hasEarlier,
                                        gapBeforeOrdinal: p.gapBeforeOrdinal, totalItems: p.totalItems)
        }
    }

    /// `page` with `item` in place (same id) or appended (next ordinal); nil when it cannot be placed.
    nonisolated static func applying(_ item: TurnItem, to page: TimelinePage) -> TimelinePage? {
        var items = page.items
        if let i = items.lastIndex(where: { $0.id == item.id }) {
            // An older snapshot never replaces a newer one (events and page fetches can cross).
            guard item.updatedAtMs >= items[i].updatedAtMs else { return page }
            items[i] = item
            return TimelinePage(thread: page.thread, items: items, hasEarlier: page.hasEarlier,
                                gapBeforeOrdinal: page.gapBeforeOrdinal, totalItems: page.totalItems)
        }
        let last = items.last?.ordinal ?? 0
        guard item.ordinal > last else {
            // An item inside the loaded range we do not have: fetch the page.
            return nil
        }
        // A hole before it (items we never saw): fetch the page.
        guard items.isEmpty || item.ordinal == last + 1 else { return nil }
        items.append(item)
        return TimelinePage(thread: page.thread, items: items, hasEarlier: page.hasEarlier,
                            gapBeforeOrdinal: page.gapBeforeOrdinal, totalItems: max(page.totalItems, item.ordinal))
    }

    /// A fetched page can be older than items the stream already applied: keep the newer snapshot.
    nonisolated static func keepingNewerItems(_ fetched: TimelinePage, over existing: TimelinePage?) -> TimelinePage {
        guard let existing, existing.thread.id == fetched.thread.id, !existing.items.isEmpty else { return fetched }
        let tail = existing.items.suffix(fetched.items.count + 8)
        var newer: [String: TurnItem] = [:]
        for it in tail { newer[it.id] = it }
        var changed = false
        let items = fetched.items.map { it -> TurnItem in
            if let mine = newer[it.id], mine.updatedAtMs > it.updatedAtMs { changed = true; return mine }
            return it
        }
        guard changed else { return fetched }
        return TimelinePage(thread: fetched.thread, items: items, hasEarlier: fetched.hasEarlier,
                            gapBeforeOrdinal: fetched.gapBeforeOrdinal, totalItems: fetched.totalItems)
    }

    /// Decodes a page off the main thread: a first page of a long thread is about 130 KB of JSON.
    nonisolated static func decodePage(_ data: Data) async throws -> TimelinePage {
        try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(TimelinePage.self, from: data)
        }.value
    }
}

extension FondationStoreViewModel {
    /// Whether a `thread_upserted` event is about the thread or side chat on screen.
    nonisolated static func eventShowsThread(_ event: [String: Any], _ selected: String?, _ side: String?) -> Bool {
        guard let id = event["id"] as? String else { return true }
        return id == selected || id == side
    }
}

/// Text of the replies that are streaming now, by item id. Each streamed snapshot lands here instead of in
/// the page, so the row of that reply is the only view that updates per chunk; the page takes the final
/// text when the reply ends (`streaming: false`).
@MainActor
@Observable
public final class TimelineLiveStream {
    public static let shared = TimelineLiveStream()

    struct Entry: Equatable {
        var text: String
        var updatedAtMs: Int64
    }

    private var entries: [String: Entry] = [:]

    /// The text to show for `item`: the newest of the streamed snapshot and the item itself.
    public func text(for item: TurnItem) -> String {
        if let e = entries[item.id], e.updatedAtMs >= item.updatedAtMs { return e.text }
        return item.kind.text ?? ""
    }

    /// Keeps `item` here when it is a newer snapshot of a streaming reply already in `page`. False: the
    /// page must change (new item, final text, another kind); its streamed snapshot is then forgotten.
    func absorb(_ item: TurnItem, current page: TimelinePage?) -> Bool {
        guard item.kind.type == "assistant_message", item.kind.streaming == true,
              let shown = page?.items.last(where: { $0.id == item.id }),
              shown.kind.type == "assistant_message", shown.kind.streaming == true else {
            if entries[item.id] != nil { entries[item.id] = nil }
            return false
        }
        let previous = entries[item.id]?.updatedAtMs ?? shown.updatedAtMs
        guard item.updatedAtMs >= previous else { return true }
        entries[item.id] = Entry(text: item.kind.text ?? "", updatedAtMs: item.updatedAtMs)
        return true
    }
}
