import Foundation
import Testing
@testable import FondationKit

/// Live updates applied from the event stream (FondationAPI+StreamApply.swift, chat perf).
@MainActor
struct StreamApplyTests {
    static func item(_ id: String, ordinal: UInt64, updated: Int64 = 0, text: String = "x", streaming: Bool = false) -> TurnItem {
        let o: [String: Any] = [
            "id": id, "thread_id": "t1", "run_id": "r1", "ordinal": ordinal, "created_at_ms": 0, "updated_at_ms": updated,
            "kind": ["type": "assistant_message", "text": text, "streaming": streaming],
        ]
        return try! JSONDecoder().decode(TurnItem.self, from: try! JSONSerialization.data(withJSONObject: o))
    }

    static func page(_ items: [TurnItem]) -> TimelinePage {
        TimelinePage(thread: ThreadListOrderTests.thread("t1", updated: 0), items: items, hasEarlier: false,
                     gapBeforeOrdinal: nil, totalItems: UInt64(items.count))
    }

    @Test func replacesInPlaceAndAppendsTheNextOrdinal() {
        let p = Self.page([Self.item("a", ordinal: 1), Self.item("b", ordinal: 2, updated: 5, text: "old")])
        let replaced = FondationStoreViewModel.applying(Self.item("b", ordinal: 2, updated: 6, text: "new"), to: p)
        #expect(replaced?.items.map { $0.kind.text } == ["x", "new"])
        let appended = FondationStoreViewModel.applying(Self.item("c", ordinal: 3), to: p)
        #expect(appended?.items.map(\.id) == ["a", "b", "c"])
        #expect(appended?.totalItems == 3)
    }

    @Test func refusesHolesAndUnknownItemsInsideTheRange() {
        let p = Self.page([Self.item("a", ordinal: 1), Self.item("b", ordinal: 2)])
        #expect(FondationStoreViewModel.applying(Self.item("z", ordinal: 4), to: p) == nil, "ordinal 3 is missing")
        #expect(FondationStoreViewModel.applying(Self.item("y", ordinal: 2), to: p) == nil, "unknown id inside the range")
    }

    @Test func anOlderSnapshotNeverReplacesANewerOne() {
        let p = Self.page([Self.item("a", ordinal: 1, updated: 9, text: "newer")])
        let r = FondationStoreViewModel.applying(Self.item("a", ordinal: 1, updated: 3, text: "older"), to: p)
        #expect(r?.items.first?.kind.text == "newer")
        let fetched = Self.page([Self.item("a", ordinal: 1, updated: 3, text: "older"), Self.item("b", ordinal: 2)])
        let kept = FondationStoreViewModel.keepingNewerItems(fetched, over: p)
        #expect(kept.items.map { $0.kind.text } == ["newer", "x"])
    }

    @Test func streamingSnapshotsStayOutOfThePageUntilTheReplyEnds() {
        let live = TimelineLiveStream.shared
        let shown = Self.item("s", ordinal: 1, updated: 1, text: "He", streaming: true)
        let p = Self.page([shown])
        #expect(live.absorb(Self.item("s", ordinal: 1, updated: 2, text: "Hello", streaming: true), current: p))
        live.flush() // snapshots are coalesced (LiveStreamCoalescingTests)
        #expect(live.text(for: shown) == "Hello")
        #expect(!live.absorb(Self.item("s", ordinal: 1, updated: 3, text: "Hello!", streaming: false), current: p),
                "the final text goes to the page")
        #expect(live.text(for: shown) == "Hello!", "the snapshot is forgotten, and the row never goes back to its first words (#7)")
        #expect(!live.absorb(Self.item("n", ordinal: 2, updated: 1, streaming: true), current: p), "a new reply is appended to the page")
    }
}
