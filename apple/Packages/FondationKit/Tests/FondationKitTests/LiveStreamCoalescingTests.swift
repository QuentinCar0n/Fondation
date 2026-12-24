import Foundation
import Testing
@testable import FondationKit

/// Coalesced streamed text (`TimelineLiveStream`, FondationAPI+StreamApply.swift).
@MainActor
struct LiveStreamCoalescingTests {
    static func item(_ id: String, thread: String = "t1", ordinal: UInt64, updated: Int64, text: String,
                     streaming: Bool, type: String = "assistant_message") -> TurnItem {
        let o: [String: Any] = [
            "id": id, "thread_id": thread, "run_id": "r1", "ordinal": ordinal, "created_at_ms": 0, "updated_at_ms": updated,
            "kind": ["type": type, "text": text, "streaming": streaming],
        ]
        return try! JSONDecoder().decode(TurnItem.self, from: try! JSONSerialization.data(withJSONObject: o))
    }

    static func page(_ items: [TurnItem], thread: String = "t1") -> TimelinePage {
        TimelinePage(thread: ThreadListOrderTests.thread(thread, updated: 0), items: items, hasEarlier: false,
                     gapBeforeOrdinal: nil, totalItems: UInt64(items.count))
    }

    @Test func manyChunksMakeOneFlushWithTheLatestText() async throws {
        let live = TimelineLiveStream()
        let shown = Self.item("c1", ordinal: 1, updated: 1, text: "", streaming: true)
        let p = Self.page([shown])
        var text = ""
        for i in 2...200 {
            text += "w\(i) "
            #expect(live.absorb(Self.item("c1", ordinal: 1, updated: Int64(i), text: text, streaming: true), current: p))
        }
        #expect(live.text(for: shown) == "", "nothing observed before the flush")
        #expect(live.flushCount == 0)
        // Await the flush rather than a fixed delay: in a full `swift test` run other suites keep the main
        // actor busy for seconds, and the flush task only runs when it is free.
        let deadline = ContinuousClock.now + .seconds(20)
        while live.flushCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(live.flushCount == 1)
        #expect(live.text(for: shown) == text)
        #expect(live.isStreamingText(text), "the streaming text stays out of the Markdown cache")
    }

    @Test func completionFlushesAtOnceAndKeepsTheFinalText() {
        let live = TimelineLiveStream()
        let shown = Self.item("c2", ordinal: 1, updated: 1, text: "", streaming: true)
        let p = Self.page([shown])
        #expect(live.absorb(Self.item("c2", ordinal: 1, updated: 2, text: "Hello wor", streaming: true), current: p))
        // The final snapshot is not absorbed: it goes to the page, with nothing left pending or stale.
        let final = Self.item("c2", ordinal: 1, updated: 3, text: "Hello world.", streaming: false)
        #expect(!live.absorb(final, current: p))
        #expect(live.pending.isEmpty)
        #expect(live.entries["c2"] == nil)
        let next = FondationStoreViewModel.applying(final, to: p)
        #expect(next?.items.last?.kind.text == "Hello world.")
        #expect(live.text(for: final) == "Hello world.")
        #expect(!live.isStreamingText("Hello wor"))
    }

    /// The row reads its text here until the page changes. It went back to the first words of the page's copy for one
    /// layout, one line high, and the next row was drawn over the answer (#7).
    @Test func aReplyThatEndsNeverGoesBackToItsFirstWords() {
        let live = TimelineLiveStream()
        let shown = Self.item("c6", ordinal: 1, updated: 1, text: "Step 1", streaming: true)
        let p = Self.page([shown])
        #expect(live.absorb(Self.item("c6", ordinal: 1, updated: 2, text: "Step 1. Step 2", streaming: true), current: p))
        live.flush()
        #expect(!live.absorb(Self.item("c6", ordinal: 1, updated: 3, text: "Step 1. Step 2. End.", streaming: false), current: p))
        #expect(live.text(for: shown) == "Step 1. Step 2. End.")
        #expect(live.latestText(id: "c6", shown: shown) == "Step 1. Step 2. End.")
        #expect(!live.isStreamingText("Step 1. Step 2. End."), "its parse is finished and kept")
        // Another chat is open: nothing of this one is held.
        live.retain(threads: ["other"])
        #expect(live.text(for: shown) == "Step 1")
    }

    @Test func aNonTextEventLandsThePendingTextFirst() {
        let live = TimelineLiveStream()
        let a = Self.item("c3", ordinal: 1, updated: 1, text: "", streaming: true)
        let p = Self.page([a])
        #expect(live.absorb(Self.item("c3", ordinal: 1, updated: 2, text: "Part one", streaming: true), current: p))
        #expect(live.flushCount == 0)
        // A tool call appended after the reply: the reply's pending text is shown before the page changes.
        let tool = Self.item("c4", ordinal: 2, updated: 3, text: "", streaming: false, type: "tool_call")
        #expect(!live.absorb(tool, current: p))
        #expect(live.flushCount == 1)
        #expect(live.text(for: a) == "Part one")
        // Then the reply goes on, newer snapshots only.
        #expect(live.absorb(Self.item("c3", ordinal: 1, updated: 1, text: "stale", streaming: true), current: p))
        live.flush()
        #expect(live.text(for: a) == "Part one", "an older snapshot never replaces a newer one")
    }

    @Test func switchingThreadsPurgesAndAStreamResumesFromThePage() {
        let live = TimelineLiveStream()
        let a = Self.item("c5", thread: "tA", ordinal: 1, updated: 1, text: "", streaming: true)
        let pa = Self.page([a], thread: "tA")
        #expect(live.absorb(Self.item("c5", thread: "tA", ordinal: 1, updated: 2, text: "One", streaming: true), current: pa))
        live.flush()
        #expect(live.absorb(Self.item("c5", thread: "tA", ordinal: 1, updated: 3, text: "One two", streaming: true), current: pa))
        // The user opens thread tB: tA's shown and pending text are both dropped.
        live.retain(threads: ["tB"])
        #expect(live.entries.isEmpty)
        #expect(live.pending.isEmpty)
        // Back on tA: the fetched page carries the text so far, and the stream goes on from it.
        let reopened = Self.item("c5", thread: "tA", ordinal: 1, updated: 9, text: "One two three", streaming: true)
        let pa2 = Self.page([reopened], thread: "tA")
        #expect(live.text(for: reopened) == "One two three")
        #expect(live.absorb(Self.item("c5", thread: "tA", ordinal: 1, updated: 10, text: "One two three four", streaming: true), current: pa2))
        live.flush()
        #expect(live.text(for: reopened) == "One two three four")
    }
}
