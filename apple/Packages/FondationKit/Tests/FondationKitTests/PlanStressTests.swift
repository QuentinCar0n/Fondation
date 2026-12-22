import Foundation
import Testing
@testable import FondationKit

/// The plan row under load: emptied plans, thousands of random timelines, very long chats.
struct PlanStressTests {
    /// Small seeded generator, so that a failing timeline can be replayed from its seed.
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test func aPlanTheAgentEmptiedDoesNotBringTheOldOneBack() {
        // "Forget it": the agent deletes its tasks in the new turn.
        let items = PlanCardTests.secondTurn() + [PlanCardTests.item("todo_list", id: "p2", run: "r2", at: 12, steps: [])]
        #expect(TimelinePlanRows.arranged(items, workingRunId: "r2").map(\.id) == ["u1", "p1", "a1", "u2", "c2"])
        // The same after a message sent during that turn.
        let steered = items + [PlanCardTests.message("steer", run: "r2", at: 20)]
        #expect(TimelinePlanRows.arranged(steered, workingRunId: "r2").map(\.id) == ["u1", "p1", "a1", "u2", "c2", "steer"])
    }

    /// One random chat: turns with messages sent along the way, plans posted, updated or emptied, and other rows.
    static func randomChat(_ rng: inout Seeded) -> (items: [TurnItem], running: String?) {
        var items: [TurnItem] = []
        var ms: Int64 = 0
        let turns = Int.random(in: 0...6, using: &rng)
        for t in 0..<turns {
            let run = "r\(t)"
            // A turn may start without a message (automation, bot).
            if Int.random(in: 0..<8, using: &rng) > 0 { ms += 1; items.append(PlanCardTests.message("u\(ms)", run: run, at: ms)) }
            for _ in 0..<Int.random(in: 0...7, using: &rng) {
                // Two rows can carry the same date.
                if Bool.random(using: &rng) { ms += 1 }
                let id = "i\(items.count)"
                switch Int.random(in: 0..<7, using: &rng) {
                case 0: items.append(PlanCardTests.message(id, run: run, at: ms))
                case 1, 2:
                    let states = (0..<Int.random(in: 0...4, using: &rng)).map { _ in
                        ["pending", "in_progress", "completed", "done", "", "later"].randomElement(using: &rng)!
                    }
                    let updated = ms + Int64.random(in: 0...6, using: &rng)
                    items.append(PlanCardTests.item("todo_list", id: id, run: run, at: ms, updated: updated, steps: states))
                case 3: items.append(PlanCardTests.item("assistant_message", id: id, run: run, at: ms))
                default: items.append(PlanCardTests.item("command_execution", id: id, run: run, at: ms))
                }
            }
        }
        // The running turn is the last one, none, or one whose rows have not arrived.
        let running = [turns > 0 ? "r\(turns - 1)" : nil, nil, "r\(turns)"].randomElement(using: &rng)!
        return (items, running)
    }

    @Test func noChatLosesDoublesOrReordersARow() {
        for seed in UInt64(0)..<4000 {
            var rng = Seeded(state: seed)
            let (items, running) = Self.randomChat(&rng)
            let out = TimelinePlanRows.arranged(items, workingRunId: running)
            let note = Comment(rawValue: "seed \(seed)")
            #expect(Set(out.map(\.id)).count == out.count, note)
            // Every other row is there, in its order.
            #expect(out.filter { $0.kind.type != "todo_list" } == items.filter { $0.kind.type != "todo_list" }, note)
            let plans = out.filter { $0.kind.type == "todo_list" }
            #expect(plans.allSatisfy { !($0.kind.items ?? []).isEmpty }, note)
            // The moved plan keeps its steps, is alone, ends the chat and never shows twice.
            let known = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            #expect(plans.allSatisfy { known[TimelinePlanRows.sourceId($0)]?.kind.items == $0.kind.items }, note)
            #expect(Set(plans.map { TimelinePlanRows.sourceId($0) }).count == plans.count, note)
            let moved = plans.filter { known[$0.id] == nil }
            #expect(moved.count <= 1, note)
            if let row = moved.first {
                #expect(out.last?.id == row.id && row.runId == running, note)
                // Never next to a plan of the running turn, emptied or not.
                let last = items.lastIndex { $0.kind.type == "user_message" }!
                #expect(!items[last...].contains { $0.kind.type == "todo_list" }, note)
            }
            if running == nil { #expect(moved.isEmpty, note) }
        }
    }

    @Test func aVeryLongChatStaysCheap() {
        var items: [TurnItem] = []
        for t in 0..<400 {
            items.append(PlanCardTests.message("u\(t)", run: "r\(t)", at: Int64(t * 100)))
            items.append(PlanCardTests.item("todo_list", id: "p\(t)", run: "r\(t)", at: Int64(t * 100 + 1), steps: ["done", "pending"]))
            for i in 0..<23 { items.append(PlanCardTests.item("command_execution", id: "c\(t)_\(i)", run: "r\(t)", at: Int64(t * 100 + 2 + i))) }
        }
        items.append(PlanCardTests.message("last", run: "now", at: 1_000_000))
        #expect(TimelinePlanRows.arranged(items, workingRunId: "now").last?.id == "plan_carried_p399")
        let clock = ContinuousClock()
        let best = (0..<10).map { _ in clock.measure { _ = TimelinePlanRows.arranged(items, workingRunId: "now") } }.min()!
        // 24 ms for 10,000 rows in a debug build on an M-series Mac. The limit only catches a cost that
        // grows with the square of the chat, on a slow runner too.
        #expect(best < .milliseconds(500))
    }

    @Test func aHugePlanIsCountedRight() {
        let entries = (0..<500).map { TodoEntryDTO(title: $0 == 137 ? "" : String(repeating: "é👩‍👩‍👧 ", count: 200), status: $0 < 137 ? "completed" : "pending") }
        let summary = FPlanSummary(FChecklist.steps(entries))
        #expect(summary.count == "137 of 500")
        #expect(summary.current == 138)
    }
}
