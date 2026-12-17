import Foundation
import Testing
@testable import FondationKit

/// Streaming replies received as appended text (`stream_append`, FondationAPI+StreamApply.swift), with a
/// daemon that sends appends and one that only sends whole items (older daemon).
@MainActor
@Suite(.serialized)
struct StreamAppendTests {
    static func event(_ id: String, updated: Int64, text: String, streaming: Bool) -> [String: Any] {
        ["id": id, "thread_id": "t1", "run_id": "r1", "ordinal": 1, "created_at_ms": 0, "updated_at_ms": updated,
         "kind": ["type": "assistant_message", "text": text, "streaming": streaming]]
    }

    static func append(_ id: String, offset: Int, text: String, version: UInt64, updated: Int64) -> [String: Any] {
        ["frame": "stream_append", "seq": updated, "thread_id": "t1", "item_id": id, "run_id": "r1", "ordinal": 1,
         "updated_at_ms": updated, "offset": offset, "text": text, "len": offset + text.utf8.count, "version": version]
    }

    static func store(with shown: TurnItem) -> FondationStoreViewModel {
        let store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1")!)
        store.selectedThreadId = "t1"
        store.currentPage = StreamApplyTests.page([shown])
        return store
    }

    @Test func appendingFitsTheTextHeld() {
        typealias S = FondationStoreViewModel
        #expect(S.appending("lo", at: 3, len: 5, to: "Hel") == "Hello")
        #expect(S.appending("lo", at: 3, len: 5, to: "Hello!") == "Hello!", "already newer")
        #expect(S.appending("llo", at: 2, len: 5, to: "Hel") == "Hello", "holds part of it")
        #expect(S.appending("lo", at: 3, len: 5, to: "He") == nil, "a gap")
        // UTF-8 offsets: "é" is 2 bytes, "🚀" 4.
        let a = "é🚀"
        #expect(S.appending("x", at: a.utf8.count, len: a.utf8.count + 1, to: a) == "é🚀x")
        #expect(S.appending("🚀x", at: 2, len: 7, to: "é🚀") == "é🚀x")
    }

    @Test func appendsRebuildTheSameTextAsWholeSnapshots() {
        let live = TimelineLiveStream.shared
        let full = "Voilà **la réponse** 🚀\n\n```swift\nlet x = 1\n```\n| a | b |\n|---|---|\n| 1 | 2 |\n"
        let first = String(full.prefix(4))
        let shown = StreamApplyTests.item("s1", ordinal: 1, updated: 1, text: first, streaming: true)
        let store = Self.store(with: shown)
        // The whole first snapshot (version 0), then appends of a few bytes each.
        #expect(store.applyStreamedItem(Self.event("s1", updated: 1, text: first, streaming: true)))
        var have = first
        var version: UInt64 = 0
        var updated: Int64 = 1
        for ch in full.dropFirst(4) {
            version += 1; updated += 1
            #expect(store.applyStreamAppend(Self.append("s1", offset: have.utf8.count, text: String(ch), version: version,
                                                        updated: updated)) == nil)
            have.append(ch)
        }
        live.flush()
        #expect(live.text(for: shown) == full)
        // The final text lands in the page whole, as from an older daemon.
        #expect(store.applyStreamedItem(Self.event("s1", updated: updated + 1, text: full, streaming: false)))
        #expect(store.currentPage?.items.first?.kind.text == full)
        #expect(store.streamVersions["s1"] == nil)
    }

    @Test func aMissedAppendIsAGap() {
        let shown = StreamApplyTests.item("s2", ordinal: 1, updated: 1, text: "one", streaming: true)
        let store = Self.store(with: shown)
        #expect(store.applyStreamedItem(Self.event("s2", updated: 1, text: "one", streaming: true)))
        #expect(store.applyStreamAppend(Self.append("s2", offset: 3, text: " two", version: 1, updated: 2)) == nil)
        // Version 2 never arrived.
        #expect(store.applyStreamAppend(Self.append("s2", offset: 11, text: " four", version: 3, updated: 4)) == "s2")
        // After a resync the whole snapshot restarts the count.
        store.requestStreamResync("s2")
        #expect(store.applyStreamedItem(Self.event("s2", updated: 5, text: "one two three four", streaming: true)))
        #expect(store.applyStreamAppend(Self.append("s2", offset: 18, text: " five", version: 1, updated: 6)) == nil)
        TimelineLiveStream.shared.flush()
        #expect(TimelineLiveStream.shared.text(for: shown) == "one two three four five")
    }

    @Test func appendsOfThreadsNotShownAreIgnored() {
        let shown = StreamApplyTests.item("s3", ordinal: 1, updated: 1, text: "a", streaming: true)
        let store = Self.store(with: shown)
        var other = Self.append("x", offset: 0, text: "zzz", version: 1, updated: 2)
        other["thread_id"] = "elsewhere"
        #expect(store.applyStreamAppend(other) == nil)
        // An item the page does not hold yet on the open thread: ask for it whole.
        #expect(store.applyStreamAppend(Self.append("unknown", offset: 5, text: "b", version: 4, updated: 2)) == "unknown")
    }
}
