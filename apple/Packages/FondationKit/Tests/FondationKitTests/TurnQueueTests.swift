import Foundation
import Testing
@testable import FondationKit

/// File d'attente iOS : décodage de la route du daemon et Move up / Move down.
struct TurnQueueTests {
    private let q = ["a", "b", "c"].map { QueuedTurnDTO(runId: $0, text: $0) }

    @Test func decodesTheDaemonQueue() throws {
        let json = #"{"queued":[{"run_id":"q1","text":"one","attachments":[],"queued_at_ms":5}],"send_now":"steer","can_send_now":false,"can_promote_to_steer":true}"#
        let v = try JSONDecoder().decode(TurnQueueDTO.self, from: Data(json.utf8))
        #expect(v.queued == [QueuedTurnDTO(runId: "q1", text: "one", queuedAtMs: 5)])
        #expect(v.canPromoteToSteer && !v.canSendNow)
    }

    @Test func moveUpGoesBeforeThePreviousMessage() {
        let m = TurnQueueMoves.moves(q, index: 2)
        #expect(m.first { $0.id == "moveUp" } == .init(id: "moveUp", title: "Move up", beforeRunId: "b", enabled: true))
        #expect(m.first { $0.id == "moveDown" }?.enabled == false)
    }

    @Test func moveDownGoesAfterTheNextMessage() {
        #expect(TurnQueueMoves.moves(q, index: 0).first { $0.id == "moveDown" }?.beforeRunId == "c")
        // Second to last: down means to the end (no message to go before).
        let m = TurnQueueMoves.moves(q, index: 1).first { $0.id == "moveDown" }
        #expect(m?.beforeRunId == nil && m?.enabled == true)
        #expect(TurnQueueMoves.moves([q[0]], index: 0).isEmpty)
    }

    /// An edit made on another device keeps the count: the event alone says that the queue changed (#16).
    @MainActor @Test func everyEventOfAChatWithAQueueAsksForANewRead() {
        let c = TurnQueueChanges()
        c.note(["id": "t1", "queued_turns": 2])
        c.note(["id": "t1", "queued_turns": 2])
        c.note(["id": "t2", "queued_turns": 0])
        #expect(c.revision("t1") == 2)
        #expect(c.revision("t2") == 0)
        #expect(c.revision(nil) == 0)
    }
}
