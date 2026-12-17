import Foundation
import Testing
@testable import FondationKit

/// Client rules that keep a chat usable through drops: fast dead-stream detection, an immediate
/// reopen on a network move, and recent threads preloaded so they open from disk while offline.
struct ReconnectReliabilityTests {
    typealias S = FondationStoreViewModel

    @Test func aDeadStreamIsNoticedWithinTenSeconds() {
        #expect(S.streamPingEvery + S.streamPingTimeout <= 10)
    }

    /// A pong stuck behind a big burst on a slow link is not a dead stream.
    @Test func framesDuringALatePongKeepTheStream() {
        #expect(S.streamAliveDespiteLatePong(bytesBefore: 100, bytesNow: 4_000))
        #expect(!S.streamAliveDespiteLatePong(bytesBefore: 100, bytesNow: 100))
        #expect(!S.streamAliveDespiteLatePong(bytesBefore: nil, bytesNow: 100))
    }

    @Test func aNetworkMoveReopensARemoteStreamOnly() {
        let remote = URL(string: "http://192.168.1.20:7433")!
        let wifi = S.interfaceSignature(wifi: true, wired: false, cellular: false, other: false)
        let cell = S.interfaceSignature(wifi: false, wired: false, cellular: true, other: false)
        #expect(S.pathChangeKillsStream(base: remote, previous: wifi, now: cell))
        // Same interfaces, or the first path seen: nothing to reopen.
        #expect(!S.pathChangeKillsStream(base: remote, previous: wifi, now: wifi))
        #expect(!S.pathChangeKillsStream(base: remote, previous: nil, now: cell))
        // Loopback: the Mac's own daemon, or the Fondation Connect tunnel (it handles the move).
        #expect(!S.pathChangeKillsStream(base: URL(string: "http://127.0.0.1:52011")!, previous: wifi, now: cell))
        #expect(!S.pathChangeKillsStream(base: URL(string: "http://localhost:7433")!, previous: wifi, now: cell))
    }

    static func thread(_ id: String, updated: Int64, seq: UInt64, side: Bool = false) -> ThreadSummary {
        let o: [String: Any] = [
            "id": id, "project_id": "p1", "title": id, "provider_instance_id": "replay",
            "runtime_mode": "auto", "interaction_mode": "default", "run_state": ["kind": "idle"],
            "updated_at_ms": updated, "last_seq": seq, "pending_approvals": 0, "diff_added": 0, "diff_removed": 0,
            "is_side_chat": side,
        ]
        return try! JSONDecoder().decode(ThreadSummary.self, from: JSONSerialization.data(withJSONObject: o))
    }

    @Test func preloadPicksTheMostRecentThreadsWhoseCopyIsBehind() {
        let ts = [
            Self.thread("old", updated: 1, seq: 5),
            Self.thread("new", updated: 9, seq: 7),
            Self.thread("open", updated: 8, seq: 3),
            Self.thread("side", updated: 7, seq: 3, side: true),
            Self.thread("current", updated: 6, seq: 4),
            Self.thread("behind", updated: 5, seq: 10),
        ]
        let cached: [String: UInt64] = ["current": 4, "behind": 6]
        let picked = S.threadsToPreload(ts, selected: "open", limit: 3) { cached[$0] }
        // Newest first; the thread on screen, side chats and up-to-date copies are skipped; the
        // limit counts recent threads, not fetches.
        #expect(picked == ["new", "behind"])
        #expect(S.threadsToPreload(ts, selected: nil, limit: 1) { _ in nil } == ["new"])
        #expect(S.threadsToPreload([], selected: nil, limit: 8) { _ in nil }.isEmpty)
    }
}
