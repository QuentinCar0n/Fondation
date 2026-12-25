@testable import FondationKit
import Foundation
import Testing

/// The first message of a new chat moves from the composer to its place, once (#26).
@MainActor
struct FirstMessageFlightTests {
    private let place = CGRect(x: 40, y: 120, width: 300, height: 44)

    @Test func itStartsAtTheComposerThatSentIt() {
        let f = FirstMessageFlight()
        f.composer = CGRect(x: 0, y: 700, width: 390, height: 60)
        f.arm(runId: "run_1", from: CGRect(x: 0, y: 420, width: 600, height: 112))
        #expect(f.take("local_run_1", place: place) == 300)
    }

    @Test func itStartsAtTheComposerOfThePageThatOpens() {
        let f = FirstMessageFlight()
        f.arm(runId: "run_1")
        f.composer = CGRect(x: 0, y: 700, width: 390, height: 60)
        #expect(f.take("local_run_1", place: place) == 580)
        #expect(f.take("local_run_1", place: place) == nil, "once: coming back to the chat shows it at rest")
    }

    /// The host's row must not take the place of the message while it moves.
    @Test func theHostWaitsForTheLanding() async throws {
        let f = FirstMessageFlight.shared, store = FondationStoreViewModel(baseURL: URL(string: "http://127.0.0.1:9")!)
        var m = OutboxMessage(threadId: MessageOutbox.newThreadId(), text: "Hello")
        m.create = .init(projectId: "p", title: "Hello", provider: "claude-default")
        let local = "local_\(m.runId!)"
        f.arm(runId: m.runId, from: CGRect(x: 0, y: 700, width: 390, height: 60))
        store.beginThread(for: m)
        store.creatingAccepted(m.threadId)
        #expect(f.take(local, place: place) == 580)
        let event: [String: Any] = ["id": "itm_1", "thread_id": m.threadId, "run_id": m.runId!, "ordinal": 1, "created_at_ms": 1,
                                    "updated_at_ms": 1, "kind": ["type": "user_message", "text": "Hello"]]
        #expect(!store.applyStreamedItem(event), "read again with the page, after the landing")
        #expect(store.currentPage?.items.map(\.id) == [local])
        await store.firstMessageLanded()
        #expect(!store.firstMessageFlies(m.threadId))
        #expect(store.applyStreamedItem(event) && store.currentPage?.items.map(\.id) == ["itm_1"])
    }

    @Test func aChatThatNeverOpensHoldsNothingForLong() {
        let f = FirstMessageFlight(), now = Date()
        f.arm(runId: "run_1", now: now)
        #expect(f.isFlying("local_run_1", now: now) && !f.isFlying("local_run_1", now: now.addingTimeInterval(0.7)))
    }

    @Test func onlyTheMessageJustSentMoves() {
        let f = FirstMessageFlight()
        f.composer = CGRect(x: 0, y: 700, width: 390, height: 60)
        let now = Date()
        f.arm(runId: "run_1", now: now)
        #expect(!f.isArmed("local_run_2", now: now) && f.isArmed("local_run_1", now: now))
        #expect(f.take("local_run_1", place: place, now: now.addingTimeInterval(3)) == nil)
    }

    @Test func aPlaceUnderTheComposerDoesNotMove() {
        let f = FirstMessageFlight()
        f.arm(runId: "run_1", from: CGRect(x: 0, y: 100, width: 390, height: 60))
        #expect(f.take("local_run_1", place: place) == nil)
    }

    /// On the Mac the rows of the chat take the message along: the page of the host joins them on the way.
    @Test func aMessageThatLeavesWithItsRowsHoldsNothing() {
        let f = FirstMessageFlight(), home = CGRect(x: 0, y: 100, width: 390, height: 60)
        f.arm(runId: "run_1", from: home)
        #expect(f.departure("local_run_1") == home && f.departure("local_run_2") == nil && f.departure(nil) == nil)
        f.left("local_run_2")
        #expect(f.isFlying("local_run_1"), "until it leaves")
        f.left("local_run_1")
        #expect(!f.isFlying("local_run_1") && f.departure("local_run_1") == nil, "once")
        f.arm(runId: "run_3")
        #expect(f.departure("local_run_3") == nil, "the iPhone: the message starts from the composer of its chat")
    }

    /// With Reduce Motion the message fades in at its place: the page of the host comes when it is ready.
    @Test func aMessageThatDoesNotMoveHoldsNothing() {
        let f = FirstMessageFlight()
        f.arm(runId: "run_1", from: CGRect(x: 0, y: 100, width: 390, height: 60))
        #expect(f.isFlying("local_run_1"), "until its place is known")
        #expect(f.take("local_run_1", place: place) == nil && !f.isFlying("local_run_1"))
    }
}
