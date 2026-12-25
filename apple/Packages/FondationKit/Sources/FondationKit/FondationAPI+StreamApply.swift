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
        guard !ChatPerfFlags.legacy, let threadId = event["thread_id"] as? String else { return false }
        // A whole snapshot restarts the count of appends of a streaming reply (`stream_append`).
        if let id = event["id"] as? String, let kind = event["kind"] as? [String: Any],
           kind["type"] as? String == "assistant_message" {
            streamVersions[id] = kind["streaming"] as? Bool == true ? 0 : nil
        }
        let onMain = currentPage?.thread.id == threadId
        let onSide = sideChatPage?.thread.id == threadId
        let live = TimelineLiveStream.shared
        // Streamed text of threads no longer shown is dropped (a reopened thread starts from its page).
        live.retain(threads: shownLiveThreads)
        // Another thread: nothing shown changes (its row in the sidebar follows `thread_upserted`).
        guard onMain || onSide else { return threadId != selectedThreadId && threadId != sideChatThreadId }
        if firstMessageFlies(threadId) { return false } // the page that follows waits for its landing (#26)
        // A newer snapshot of a reply that is still streaming: only its row changes (`TimelineLiveStream`),
        // the page and every other row stay as they are. Read straight from the event: no JSON round trip
        // of the whole reply per chunk.
        if let id = event["id"] as? String, let kind = event["kind"] as? [String: Any],
           kind["type"] as? String == "assistant_message", kind["streaming"] as? Bool == true,
           let updated = (event["updated_at_ms"] as? NSNumber)?.int64Value,
           live.absorb(id: id, threadId: threadId, type: "assistant_message", streaming: true, updatedAtMs: updated,
                       text: kind["text"] as? String, current: onMain ? currentPage : sideChatPage) {
            return true
        }
        guard let data = try? JSONSerialization.data(withJSONObject: event) else { return false }
        let item: TurnItem
        do {
            item = try JSONDecoder().decode(TurnItem.self, from: data)
        } catch {
            // An item this app cannot read: the page would skip it too (lossy `TimelinePage`), so a
            // refetch would not help and would repeat at every update of that item. Skip it.
            Self.diagnostic?("[store] skipped a streamed timeline item that does not decode: \(error)")
            return true
        }
        if live.absorb(item, current: onMain ? currentPage : sideChatPage) { return true }
        if onMain {
            guard let page = currentPage, let next = Self.applying(item, to: page) else { return false }
            currentPage = settlingFirstMessage(next)
        }
        if onSide {
            guard let page = sideChatPage, let next = Self.applying(item, to: page) else { return false }
            sideChatPage = next
        }
        return true
    }

    /// Applies a `stream_append` frame: text appended to a streaming reply (a daemon that knows the
    /// `stream_deltas` query parameter). Returns the item id to resync when the text held here does not
    /// fit the append (a gap), nil when it was applied or does not concern what is shown.
    func applyStreamAppend(_ frame: [String: Any]) -> String? {
        guard !ChatPerfFlags.streamBaseline, let threadId = frame["thread_id"] as? String, let id = frame["item_id"] as? String,
              let offset = (frame["offset"] as? NSNumber)?.intValue, let len = (frame["len"] as? NSNumber)?.intValue,
              let version = (frame["version"] as? NSNumber)?.uint64Value,
              let updated = (frame["updated_at_ms"] as? NSNumber)?.int64Value else { return nil }
        let live = TimelineLiveStream.shared
        live.retain(threads: shownLiveThreads)
        let onMain = currentPage?.thread.id == threadId
        let onSide = sideChatPage?.thread.id == threadId
        // Not shown: the page fetched when the thread opens carries the text so far.
        guard onMain || onSide else { streamVersions[id] = nil; return nil }
        guard let page = onMain ? currentPage : sideChatPage,
              let shown = page.items.last(where: { $0.id == id }) else {
            // The whole first snapshot never reached this page (thread opened meanwhile).
            return id
        }
        // A finished reply already holds its final text.
        guard shown.kind.type == "assistant_message", shown.kind.streaming == true else { return nil }
        if let expected = streamVersions[id], version != expected + 1 { return id }
        let local = live.latestText(id: id, shown: shown)
        guard let next = Self.appending(frame["text"] as? String ?? "", at: offset, len: len, to: local) else { return id }
        streamVersions[id] = version
        if next.utf8.count == local.utf8.count, updated <= shown.updatedAtMs { return nil }
        _ = live.absorb(id: id, threadId: threadId, type: "assistant_message", streaming: true, updatedAtMs: updated,
                        text: next, current: page)
        return nil
    }

    /// `local` with the bytes of an append that start at `offset` (UTF-8) and end at `len`. A text that already
    /// reaches `len` (a newer page or whole snapshot) stays as it is; one that holds part of the append takes
    /// the rest. Nil: bytes before `offset` are missing (a gap).
    nonisolated static func appending(_ text: String, at offset: Int, len: Int, to local: String) -> String? {
        let have = local.utf8.count
        if have == offset { return local + text }
        if have >= len { return local }
        guard have > offset else { return nil }
        let bytes = Array(text.utf8)
        let skip = have - offset
        guard skip < bytes.count, let rest = String(bytes: bytes[skip...], encoding: .utf8) else { return nil }
        return local + rest
    }

    /// Applies a `thread_upserted` event to the open thread's summary (run state, title) at once; the
    /// shell and the page refresh follow as before.
    func applyStreamedThread(_ event: [String: Any]) {
        if !ChatPerfFlags.legacy {
            // A run state change (turn completed, thread switched): the streamed text lands now.
            TimelineLiveStream.shared.retain(threads: shownLiveThreads)
            TimelineLiveStream.shared.flush()
        }
        guard !ChatPerfFlags.legacy, let id = event["id"] as? String,
              currentPage?.thread.id == id || sideChatPage?.thread.id == id, !firstMessageFlies(id),
              let data = try? JSONSerialization.data(withJSONObject: event),
              let thread = try? JSONDecoder().decode(ThreadSummary.self, from: data) else { return }
        // An event that comes after a newer page never brings an ended turn back (issue #23).
        if let p = currentPage, p.thread.id == id, p.thread != thread, thread.updatedAtMs >= p.thread.updatedAtMs {
            currentPage = TimelinePage(thread: thread, items: p.items, hasEarlier: p.hasEarlier,
                                       gapBeforeOrdinal: p.gapBeforeOrdinal, totalItems: p.totalItems)
        }
        if let p = sideChatPage, p.thread.id == id, p.thread != thread, thread.updatedAtMs >= p.thread.updatedAtMs {
            sideChatPage = TimelinePage(thread: thread, items: p.items, hasEarlier: p.hasEarlier,
                                        gapBeforeOrdinal: p.gapBeforeOrdinal, totalItems: p.totalItems)
        }
    }

    /// Threads whose streamed text is on screen: the open thread and the side chat.
    var shownLiveThreads: Set<String> {
        var ids = Set<String>()
        if let id = currentPage?.thread.id { ids.insert(id) }
        if let id = sideChatPage?.thread.id { ids.insert(id) }
        return ids
    }

    /// `page` with `item` in place (same id) or appended (next ordinal); nil when it cannot be placed.
    /// The timeline lost every item from ordinal `from` on (checkpoint revert): they leave the page
    /// shown, if it is that thread's.
    func applyTruncation(threadId: String, from: UInt64) {
        recentPages.forget(threadId) // the copy kept for the next opening still has the cut items
        guard let page = currentPage, page.thread.id == threadId else { return }
        currentPage = Self.truncating(page, from: from)
    }

    nonisolated static func truncating(_ page: TimelinePage, from: UInt64) -> TimelinePage {
        let kept = page.items.filter { $0.ordinal < from }
        return TimelinePage(thread: page.thread, items: kept, hasEarlier: page.hasEarlier,
                            gapBeforeOrdinal: page.gapBeforeOrdinal,
                            totalItems: page.totalItems - min(page.totalItems, UInt64(page.items.count - kept.count)))
    }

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

    /// A fetched page can be older than items the stream already applied: keep the newer snapshot,
    /// and keep the items the stream appended after the page was read (above its last ordinal), which a
    /// page that lands late used to drop. The same for the thread itself: its newer run state stays.
    nonisolated static func keepingNewerItems(_ fetched: TimelinePage, over existing: TimelinePage?) -> TimelinePage {
        guard !ChatPerfFlags.legacy, let existing, existing.thread.id == fetched.thread.id, !existing.items.isEmpty else { return fetched }
        let tail = existing.items.suffix(fetched.items.count + 8)
        var newer: [String: TurnItem] = [:]
        for it in tail { newer[it.id] = it }
        var changed = false
        var items = fetched.items.map { it -> TurnItem in
            if let mine = newer[it.id], mine.updatedAtMs > it.updatedAtMs { changed = true; return mine }
            return it
        }
        // Items the stream applied after the fetch: newer than anything in the page.
        if let last = fetched.items.last?.ordinal {
            let fetchedIds = Set(fetched.items.map(\.id))
            let above = existing.items.filter { $0.ordinal > last && !fetchedIds.contains($0.id) }
            if !above.isEmpty { items.append(contentsOf: above.sorted { $0.ordinal < $1.ordinal }); changed = true }
        }
        let thread = existing.thread.updatedAtMs > fetched.thread.updatedAtMs ? existing.thread : fetched.thread
        guard changed || thread != fetched.thread else { return fetched }
        let top = items.last?.ordinal ?? 0
        return TimelinePage(thread: thread, items: items, hasEarlier: fetched.hasEarlier,
                            gapBeforeOrdinal: fetched.gapBeforeOrdinal, totalItems: max(fetched.totalItems, top))
    }

    /// An earlier window (`before_ordinal`) merged into the page shown: items by ordinal, each id
    /// once (the copy already shown wins: the stream may have updated it). Loading the same window
    /// twice (a double tap, the preload racing the button) no longer duplicates messages.
    nonisolated static func mergingEarlier(_ fetched: TimelinePage, into existing: TimelinePage) -> TimelinePage {
        let shownIds = Set(existing.items.map(\.id))
        let shownOrdinals = Set(existing.items.map(\.ordinal))
        let added = fetched.items.filter { !shownIds.contains($0.id) && !shownOrdinals.contains($0.ordinal) }
        let items = (added + existing.items).enumerated()
            .sorted { $0.element.ordinal != $1.element.ordinal ? $0.element.ordinal < $1.element.ordinal : $0.offset < $1.offset }
            .map(\.element)
        // The earliest window decides whether there is more before it.
        let earliestIsFetched = (fetched.items.first?.ordinal ?? .max) <= (existing.items.first?.ordinal ?? .max)
        return TimelinePage(
            thread: fetched.thread,
            items: items,
            hasEarlier: earliestIsFetched ? fetched.hasEarlier : existing.hasEarlier,
            gapBeforeOrdinal: earliestIsFetched ? fetched.gapBeforeOrdinal : existing.gapBeforeOrdinal,
            totalItems: max(fetched.totalItems, existing.totalItems)
        )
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
        guard !ChatPerfFlags.legacy, let id = event["id"] as? String else { return true }
        return id == selected || id == side
    }
}

/// Text of the replies that are streaming now, by item id. Each streamed snapshot lands here instead of in
/// the page, so the row of that reply is the only view that updates per chunk; the page takes the final
/// text when the reply ends (`streaming: false`).
///
/// Snapshots are coalesced: the newest one per item waits in `pending` (not observed) and reaches
/// `entries` (observed by the row) at most every `flushInterval`, so a fast stream re-renders the row
/// about 25 times a second instead of once per chunk. Anything that changes the page first lands what is
/// pending (`flush`), so rows update in order and the last chunk is never lost or late.
@MainActor
@Observable
public final class TimelineLiveStream {
    public static let shared = TimelineLiveStream()

    /// 25 Hz.
    nonisolated static let flushInterval: Duration = .milliseconds(40)
    /// Safety cap: replies streaming at once that keep a snapshot here.
    nonisolated static let maxEntries = 16

    struct Entry: Equatable {
        var text: String
        var updatedAtMs: Int64
        var threadId: String = ""
    }

    private(set) var entries: [String: Entry] = [:] {
        didSet { liveTexts = entries.values.map(\.text) }
    }
    /// Last text of the replies that ended here. The page takes it in the same update, but a row can be laid out
    /// between the two: without it, the row went back to the first words of its reply, one line high (#7).
    private var ended: [String: Entry] = [:]
    /// Newest snapshot per item not shown yet.
    @ObservationIgnored private(set) var pending: [String: Entry] = [:]
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    /// Texts in `entries`, read by the Markdown cache without observing `entries`.
    @ObservationIgnored private var liveTexts: [String] = []
    /// Flushes that changed `entries` (tests).
    @ObservationIgnored private(set) var flushCount = 0

    /// The text to show for `item`: the newest of the streamed snapshot and the item itself.
    public func text(for item: TurnItem) -> String {
        if let e = entries[item.id] ?? ended[item.id], e.updatedAtMs >= item.updatedAtMs { return e.text }
        return item.kind.text ?? ""
    }

    /// The newest text held for streaming reply `id` shown as `shown`: pending, then shown, then the page's.
    func latestText(id: String, shown: TurnItem) -> String {
        if let p = pending[id], p.updatedAtMs >= shown.updatedAtMs { return p.text }
        if let e = entries[id] ?? ended[id], e.updatedAtMs >= shown.updatedAtMs { return e.text }
        return shown.kind.text ?? ""
    }

    /// Whether `text` is a snapshot of a reply still streaming (it changes at the next flush).
    func isStreamingText(_ text: String) -> Bool {
        let n = text.utf8.count
        return liveTexts.contains { $0.utf8.count == n && $0 == text }
    }

    /// Keeps `item` here when it is a newer snapshot of a streaming reply already in `page`. False: the
    /// page must change (new item, final text, another kind); its streamed snapshot is then forgotten.
    func absorb(_ item: TurnItem, current page: TimelinePage?) -> Bool {
        absorb(id: item.id, threadId: item.threadId, type: item.kind.type, streaming: item.kind.streaming,
               updatedAtMs: item.updatedAtMs, text: item.kind.text, current: page)
    }

    /// `absorb(_:current:)` from the fields of the event, without decoding a `TurnItem`.
    func absorb(id: String, threadId: String, type: String?, streaming: Bool?, updatedAtMs: Int64, text: String?,
                current page: TimelinePage?) -> Bool {
        guard type == "assistant_message", streaming == true,
              let shown = page?.items.last(where: { $0.id == id }),
              shown.kind.type == "assistant_message", shown.kind.streaming == true else {
            // The page changes now: what is pending lands first, so nothing shows out of order.
            flush()
            if entries[id] != nil {
                if type == "assistant_message", streaming != true, let text {
                    if ended.count >= Self.maxEntries { ended.removeAll() }
                    ended[id] = Entry(text: text, updatedAtMs: updatedAtMs, threadId: threadId)
                }
                entries[id] = nil
            }
            return false
        }
        let previous = pending[id]?.updatedAtMs ?? entries[id]?.updatedAtMs ?? shown.updatedAtMs
        guard updatedAtMs >= previous else { return true }
        pending[id] = Entry(text: text ?? "", updatedAtMs: updatedAtMs, threadId: threadId)
        scheduleFlush()
        return true
    }

    /// Moves the pending snapshots to `entries` now (one observed change).
    func flush() {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty else { return }
        var next = entries
        for (id, e) in pending { next[id] = e }
        pending.removeAll()
        if next.count > Self.maxEntries {
            let oldest = next.sorted { $0.value.updatedAtMs < $1.value.updatedAtMs }.prefix(next.count - Self.maxEntries)
            for (id, _) in oldest { next[id] = nil }
        }
        flushCount += 1
        entries = next
    }

    /// Forgets the snapshots of threads not in `threads` (not shown any more). A thread opened again
    /// shows its page, and its next streamed snapshot starts a new entry.
    func retain(threads: Set<String>) {
        pending = pending.filter { threads.contains($0.value.threadId) }
        if pending.isEmpty, flushTask != nil { flushTask?.cancel(); flushTask = nil }
        if entries.contains(where: { !threads.contains($0.value.threadId) }) {
            entries = entries.filter { threads.contains($0.value.threadId) }
        }
        if ended.contains(where: { !threads.contains($0.value.threadId) }) {
            ended = ended.filter { threads.contains($0.value.threadId) }
        }
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.flushInterval)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }
}

/// `FONDATION_PERF_LEGACY=1` turns the chat perf changes off, so one build can be measured both ways
/// (A/B runs of `ChatPerfProbe` on a busy machine). Read once at launch.
public enum ChatPerfFlags {
    public static let legacy: Bool = ChatPerfProbe.setting("FONDATION_PERF_LEGACY") == "1"
    /// `FONDATION_PERF_STREAM_BASELINE=1` (or legacy) turns off only the streaming work that followed the first
    /// round (appended text on the wire, incremental Markdown, per-block views, iOS row sizing), so it can be
    /// measured against the state the report started from.
    public static let streamBaseline: Bool = legacy || ChatPerfProbe.setting("FONDATION_PERF_STREAM_BASELINE") == "1"
}
