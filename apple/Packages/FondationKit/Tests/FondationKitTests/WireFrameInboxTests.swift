import Foundation
import Testing
@testable import FondationKit

/// PERF3: frames parsed off the main actor, streaming deltas batched in order, shell cache
/// written in the background (WireFrameInbox.swift).
@MainActor
struct WireFrameInboxTests {
    static func frame(_ payload: String) -> Data {
        Data(#"{"protocol_version":2,"request_id":null,"payload":\#(payload)}"#.utf8)
    }

    static func gridDiff(_ text: String) -> Data {
        frame(#"{"frame":"terminal_grid_diff","terminal_id":"term1","cols":10,"rows":2,"cursor_row":0,"cursor_col":0,"dirty_rows":[{"row":0,"text":"\#(text)"}]}"#)
    }

    static func upsert(_ id: String, text: String, streaming: Bool) -> Data {
        frame(#"{"frame":"event_delta","seq":0,"event":{"type":"turn_item_upserted","id":"\#(id)","thread_id":"t1","kind":{"type":"assistant_message","text":"\#(text)","streaming":\#(streaming)}}}"#)
    }

    static func store() -> FondationStoreViewModel {
        FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:1")!)
    }

    static func decoded(_ data: Data) -> DecodedWireFrame {
        DecodedWireFrame.decode(data)!
    }

    @Test func framesAreParsedOffTheMainThreadWithTheShellDecoded() async throws {
        let env = #"{"environment_id":"e","name":"Mac","hostname":"mac","os":"macos","arch":"arm64","always_on":true,"protocol_version":2,"daemon_version":"1","idle_rss_kb":0,"routes":[],"tailscale_ip":null}"#
        let shell = #"{"frame":"shell","snapshot":{"environment":\#(env),"projects":[],"active_threads":[],"settled_count":0,"cursor_seq":7}}"#
        let parsed = await DecodedWireFrame.decodeOffMain(Self.frame(shell))
        let f = try #require(parsed)
        #expect(!f.decodedOnMainThread)
        #expect(f.type == "shell")
        #expect(!f.isStreamingDelta)
        #expect(f.shell?.cursorSeq == 7)

        let delta = try #require(await DecodedWireFrame.decodeOffMain(Self.upsert("i1", text: "a", streaming: true)))
        #expect(delta.isStreamingDelta)
        #expect(delta.supersedableItemId == "i1")
        #expect(await DecodedWireFrame.decodeOffMain(Data("not json".utf8)) == nil)
    }

    @Test func aBurstOfDeltasLandsInFewBatchesWithTheLastValue() async throws {
        let store = Self.store()
        for i in 0..<50 {
            await store.acceptWireFrame(Self.decoded(Self.gridDiff("v\(i)")))
        }
        // The first delta after a quiet moment applies at once.
        #expect(store.terminalSnapshots["term1"] != nil)
        let deadline = ContinuousClock.now + .seconds(20)
        while store.terminalSnapshots["term1"]?.lines.first != "v49", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.terminalSnapshots["term1"]?.lines.first == "v49")
        #expect(store.frameCoalescer.pending.isEmpty)
        #expect(store.frameCoalescer.flushCount < 50, "deltas were batched, not applied one by one")
    }

    @Test func anotherFrameAppliesThePendingDeltasFirst() async throws {
        let store = Self.store()
        await store.acceptWireFrame(Self.decoded(Self.gridDiff("first")))
        await store.acceptWireFrame(Self.decoded(Self.gridDiff("pending")))
        let snapshot = #"{"frame":"terminal_snapshot_data","snapshot":{"terminal_id":"term1","cols":10,"rows":2,"cursor_row":0,"cursor_col":0,"lines":["whole","x"]}}"#
        await store.acceptWireFrame(Self.decoded(Self.frame(snapshot)))
        #expect(store.frameCoalescer.pending.isEmpty)
        #expect(store.terminalSnapshots["term1"]?.lines == ["whole", "x"])
        // No late batch lands over the newer frame.
        try await Task.sleep(for: .milliseconds(60))
        #expect(store.terminalSnapshots["term1"]?.lines == ["whole", "x"])
    }

    @Test func aDirectFrameIsNotDeferred() async {
        let store = Self.store()
        await store.handleWireFrameJSON(String(decoding: Self.gridDiff("now"), as: UTF8.self))
        #expect(store.terminalSnapshots["term1"]?.lines.first == "now")
    }

    @Test func onlyAStreamingSnapshotFollowedByItsNextSnapshotIsDropped() {
        let a1 = Self.decoded(Self.upsert("a", text: "he", streaming: true))
        let a2 = Self.decoded(Self.upsert("a", text: "hello", streaming: true))
        let a3 = Self.decoded(Self.upsert("a", text: "hello.", streaming: false))
        let b1 = Self.decoded(Self.upsert("b", text: "x", streaming: true))
        let out = WireFrameCoalescer.collapse([a1, a2, b1, a3])
        #expect(out.map { ($0.event?["kind"] as? [String: Any])?["text"] as? String } == ["hello", "x", "hello."])
        // A final snapshot is never dropped, even when another follows.
        let kept = WireFrameCoalescer.collapse([a3, a2])
        #expect(kept.count == 2)
    }

    @Test func shellCacheWritesAreThrottledAndKeepTheLatest() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wire-inbox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("shell.json")
        let writer = ShellCacheWriter()
        for i in 1...5 {
            await writer.schedule(url, delay: .seconds(30)) {
                #expect(!Thread.isMainThread, "encoded off the main thread")
                return Data("v\(i)".utf8)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: url.path), "nothing written before the delay")
        await writer.flushAll()
        #expect(try String(contentsOf: url, encoding: .utf8) == "v5")
        #expect(await writer.writes == 1)
    }
}
