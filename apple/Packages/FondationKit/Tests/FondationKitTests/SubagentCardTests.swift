import Foundation
import Testing
@testable import FondationKit

/// A sub-agent's card (#12): where its status comes from, and when Retry and Open as Chat show.
struct SubagentCardTests {
    static func item(_ kind: [String: Any]) -> TurnItem {
        var k: [String: Any] = ["type": "subagent", "role": "Agent", "child_thread_id": "c1"]
        k.merge(kind) { $1 }
        let o: [String: Any] = ["id": "i", "thread_id": "p1", "run_id": "r1", "ordinal": 1,
                                "created_at_ms": 1_000, "updated_at_ms": 5_000, "kind": k]
        return try! JSONDecoder().decode(TurnItem.self, from: try! JSONSerialization.data(withJSONObject: o))
    }

    static func thread(_ id: String = "c1", state: [String: Any] = ["kind": "idle"], origin: String? = "delegate",
                       provider: String = "claude-default", mode: String = "normal") -> ThreadSummary {
        let o: [String: Any] = [
            "id": id, "project_id": "prj", "parent_thread_id": "p1", "link_origin": origin ?? NSNull(), "title": "[Agent] Fix the tests",
            "provider_instance_id": provider, "model_id": "m1", "runtime_mode": "auto", "interaction_mode": "default",
            "run_state": state, "pinned": false, "is_side_chat": false, "queued_turns": 0, "last_seq": 1,
            "pending_approvals": 0, "diff_added": 0, "diff_removed": 0, "updated_at_ms": 1, "mode": mode,
        ]
        return try! JSONDecoder().decode(ThreadSummary.self, from: try! JSONSerialization.data(withJSONObject: o))
    }

    @Test func theCardSaysWhatAnIdleThreadCannot() {
        let idle = Self.thread()
        #expect(SubagentCard(Self.item(["status": "waiting_to_start"]), child: idle).state == .queued)
        #expect(SubagentCard(Self.item(["status": "waiting_for_slot"]), child: idle).state == .waitingForSlot)
        #expect(SubagentCard(Self.item(["status": "paused"]), child: idle).state == .paused)
        #expect(SubagentCard(Self.item(["status": "waiting_for_slot", "started_at_ms": 2_000]), child: idle).state == .waitingForSlot)
    }

    @Test func aLiveCardWinsOverTheThread() {
        let running = Self.thread(state: ["kind": "running", "run_id": "x", "started_at_ms": 9_000])
        let card = SubagentCard(Self.item(["status": "completed", "started_at_ms": 2_000, "ended_at_ms": 4_000]), child: running)
        #expect(card.state == .completed)
        #expect(card.startedAtMs == 2_000 && card.endedAtMs == 4_000)
        #expect(!card.canRetry && card.canPromote)
    }

    @Test func anOlderDaemonsCardReadsTheThread() {
        let running = Self.thread(state: ["kind": "running", "run_id": "x", "started_at_ms": 9_000])
        let card = SubagentCard(Self.item(["status": "running"]), child: running)
        #expect(card.state == .working && card.startedAtMs == 9_000)
        // Opened as a chat of its own: the card no longer follows it.
        let promoted = SubagentCard(Self.item(["status": "promoted", "started_at_ms": 2_000]), child: running)
        #expect(promoted.state == .working && promoted.note == "Opened as a chat")
        #expect(!promoted.canPromote && !promoted.canRetry)
    }

    @Test func retryShowsOnceTheAgentFailedOrWasStopped() {
        for (status, retry) in [("failed", true), ("cancelled", true), ("completed", false), ("running", false),
                                ("waiting_for_input", false), ("waiting_to_start", false)] {
            #expect(SubagentCard(Self.item(["status": status, "started_at_ms": 2_000]), child: nil).canRetry == retry, "\(status)")
        }
        // A provider's own agent has no thread to start again.
        #expect(!SubagentCard(Self.item(["status": "failed", "started_at_ms": 2_000, "child_thread_id": NSNull()]), child: nil).canRetry)
    }

    @Test func aWaitingAgentSaysWhatItAsksFor() {
        let card = SubagentCard(Self.item(["status": "waiting_for_input", "started_at_ms": 2_000, "pending_request_kind": "user_input"]), child: nil)
        #expect(card.state == .waiting && card.note == "Has a question")
    }

    @Test func retryStartsTheSameTaskInANewAgent() throws {
        let c = try #require(SubagentRetry.command(child: Self.thread(), task: "Fix the login tests", newThreadId: "thr_new"))
        #expect(c["type"] as? String == "delegate_subagent")
        #expect(c["parent_thread_id"] as? String == "p1")
        #expect(c["child_thread_id"] as? String == "thr_new")
        #expect(c["prompt"] as? String == "Fix the login tests")
        #expect(c["provider_instance_id"] as? String == "claude-default")
        #expect(c["model_id"] as? String == "m1")
        #expect(c["role"] as? String == "Agent")
        #expect(c["title"] as? String == "[Agent] Fix the tests", "with no title the daemon makes one from the task")
        #expect(SubagentRetry.role("Fix the tests") == "Fix the tests")
        #expect(SubagentRetry.command(child: Self.thread(), task: " ", newThreadId: "n") == nil)
        #expect(SubagentRetry.command(child: Self.thread(), task: nil, newThreadId: "n") == nil)
        #expect(SubagentRetry.command(child: Self.thread(origin: nil), task: "x", newThreadId: "n") == nil)
    }
}

/// The coordinator switch of a chat's menu (#12).
struct CoordinatorSwitchTests {
    private func provider(driver: String = "acp", inject: Bool = false, unchecked: Bool? = nil) -> [ProviderInstanceStatus] {
        var caps: [String: Any] = ["can_inject_mcp": inject]
        if let unchecked { caps["mcp_unchecked"] = unchecked }
        let o: [String: Any] = ["instance_id": "opencode", "driver_kind": driver, "label": "OpenCode", "available": true, "models": [String](), "capabilities": caps]
        return [try! JSONDecoder().decode(ProviderInstanceStatus.self, from: try! JSONSerialization.data(withJSONObject: o))]
    }
    private let chat = SubagentCardTests.thread("t1", origin: nil, provider: "opencode")

    @Test func anAgentNobodyAskedLeavesTheSwitchOn() {
        let unchecked = provider(unchecked: true)
        #expect(CoordinatorMode.switchState(chat, providers: unchecked, checking: nil) == .ready)
        #expect(CoordinatorMode.agentToAsk(chat, providers: unchecked) == "OpenCode")
    }

    @Test func whileTheDaemonAsksTheSwitchWaits() {
        let state = CoordinatorMode.switchState(chat, providers: provider(unchecked: true), checking: "OpenCode")
        #expect(state == .checking("Checking OpenCode…") && !state.isEnabled)
    }

    @Test func anAgentThatSaidNoTurnsTheSwitchOffWithItsReason() {
        // No flag at all is an older daemon, which refuses such an agent.
        for providers in [provider(unchecked: false), provider()] {
            let state = CoordinatorMode.switchState(chat, providers: providers, checking: nil)
            #expect(!state.isEnabled && state.line?.contains("OpenCode") == true)
            #expect(CoordinatorMode.agentToAsk(chat, providers: providers) == nil)
        }
    }

    @Test func aKnownAgentSwitchesAtOnce() {
        for providers in [provider(inject: true, unchecked: false), provider(driver: "claude", unchecked: false)] {
            #expect(CoordinatorMode.switchState(chat, providers: providers, checking: nil) == .ready)
            #expect(CoordinatorMode.agentToAsk(chat, providers: providers) == nil)
        }
        // On already: turning it off asks nobody.
        let on = SubagentCardTests.thread("t1", origin: nil, provider: "opencode", mode: "coordinator")
        #expect(CoordinatorMode.agentToAsk(on, providers: provider(unchecked: true)) == nil)
    }
}
