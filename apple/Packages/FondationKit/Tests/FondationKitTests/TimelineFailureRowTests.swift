import Foundation
import Testing
@testable import FondationKit

/// Failure rows of the feed: repeated failures collapse into one row with a count, and the row
/// names the account that failed even after the thread switched account.
struct TimelineFailureRowTests {
    private func item(_ id: String, _ ordinal: UInt64, _ kind: [String: Any]) -> TurnItem {
        let json: [String: Any] = [
            "id": id, "thread_id": "thr_1", "run_id": "run_\(id)", "ordinal": ordinal,
            "created_at_ms": 1_797_290_000_000 + Int64(ordinal) * 1000,
            "updated_at_ms": 1_797_290_000_000 + Int64(ordinal) * 1000, "kind": kind,
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(TurnItem.self, from: data)
    }

    /// Each message has its own text unless given one (the same text again is a re-sent copy).
    private func user(_ id: String, _ o: UInt64, _ text: String? = nil) -> TurnItem {
        item(id, o, ["type": "user_message", "text": text ?? "message \(id)", "attachments": [Any](), "is_steer": false])
    }

    private func failure(_ id: String, _ o: UInt64, message: String = "Claude Code rejected the option `--x`.",
                         provider: String? = nil) -> TurnItem {
        var k: [String: Any] = ["type": "error", "code": "cli_option", "message": message]
        if let provider { k["provider_instance_id"] = provider }
        return item(id, o, k)
    }

    @Test func identicalFailuresInARowCollapseIntoTheLastOne() {
        let items = [user("u1", 1), failure("e1", 2), user("u2", 3), failure("e2", 4), user("u3", 5), failure("e3", 6)]
        let streaks = TimelineFailureStreaks(items)
        #expect(streaks.hidden == ["e1", "e2"])
        #expect(streaks.counts == ["e3": 3])
        #expect(TimelineFailureStreaks.visible(items).map(\.id) == ["u1", "u2", "u3", "e3"])
    }

    /// The old Retry sent the failed message again: those copies leave the feed, so a chat whose
    /// first turn failed twice shows the question once, then one failure row "2 times".
    @Test func copiesOfTheFailedMessageSentByRetryLeaveTheFeed() {
        let q = "Look at my steps over the last 30 days."
        let items = [user("u1", 1, q), failure("e1", 2), user("u2", 3, q), failure("e2", 4)]
        let streaks = TimelineFailureStreaks(items)
        #expect(streaks.counts == ["e2": 2])
        #expect(TimelineFailureStreaks.visible(items).map(\.id) == ["u1", "e2"])
        // A retry that then worked: the question once, the failure, the answer.
        let reply = item("a1", 5, ["type": "assistant_message", "text": "ok", "streaming": false])
        let worked = [user("u1", 1, q), failure("e1", 2), user("u2", 3, q), reply]
        #expect(TimelineFailureStreaks.visible(worked).map(\.id) == ["u1", "e1", "a1"])
    }

    @Test func theSameTextAskedAgainAfterAnAnswerStays() {
        let reply = item("a1", 2, ["type": "assistant_message", "text": "ok", "streaming": false])
        let items = [user("u1", 1, "again?"), reply, user("u2", 3, "again?"), failure("e2", 4)]
        #expect(TimelineFailureStreaks.visible(items).map(\.id) == ["u1", "a1", "u2", "e2"])
    }

    /// The daemon's retry adds no message: the row's Retry goes away once a newer run exists.
    @Test func aRetryRunCountsAsHandled() {
        let e1 = failure("e1", 2)
        let retried = item("e2", 3, ["type": "error", "code": "cli_option", "message": "again"])
        #expect(!TimelineFailureItemRow.handledSince(e1, in: [user("u1", 1), e1]))
        #expect(TimelineFailureItemRow.handledSince(e1, in: [user("u1", 1), e1, retried]))
        #expect(TimelineFailureItemRow.handledSince(e1, in: [user("u1", 1), e1, user("u2", 3)]))
        // A media names its tool as its run (#29): it is not a retry.
        #expect(!TimelineFailureItemRow.handledSince(e1, in: [user("u1", 1), e1, item("m1", 3, ["type": "media", "media": [Any]()])]))
    }

    @Test func retryOutcomeFromStatus() {
        #expect(FondationStoreViewModel.retryOutcome(status: 200) == .started)
        #expect(FondationStoreViewModel.retryOutcome(status: 404) == .unsupported)
        #expect(FondationStoreViewModel.retryOutcome(status: 409) == .refused)
        // Issue #6: the daemon's stop (backoff, attempts cap, no account) is said; a double tap is not.
        #expect(FondationStoreViewModel.retryRefusalIsShown(status: 429))
        #expect(FondationStoreViewModel.retryRefusalIsShown(status: 422))
        #expect(!FondationStoreViewModel.retryRefusalIsShown(status: 409))
        #expect(FondationStoreViewModel.actionFailureMessage(status: 429, body: Data("Stopped after 5 failed attempts.".utf8))
                == "Stopped after 5 failed attempts.")
    }

    @Test func aMissingAccountOffersAnotherAccount() {
        #expect(TimelineFailureRow.suggestsSwitch(code: "provider_not_found"))
        #expect(TimelineFailureRow.suggestsSwitch(code: "account_not_found"))
    }

    @Test func stepsOfTheFailedRunsKeepTheStreakAndLeaveWithIt() {
        // A failed run often logs a step before failing ("Worked for" block): same streak, and the
        // earlier attempts' steps leave the feed with their failure.
        func step(_ id: String, _ o: UInt64, run: String) -> TurnItem {
            let json: [String: Any] = ["id": id, "thread_id": "thr_1", "run_id": run, "ordinal": o,
                                       "created_at_ms": 1, "updated_at_ms": 1,
                                       "kind": ["type": "reasoning", "text": "thinking", "collapsed": true]]
            return try! JSONDecoder().decode(TurnItem.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let items = [user("u1", 1), step("s1", 2, run: "run_e1"), failure("e1", 3),
                     user("u2", 4), step("s2", 5, run: "run_e2"), failure("e2", 6)]
        let streaks = TimelineFailureStreaks(items)
        #expect(streaks.counts == ["e2": 2])
        #expect(TimelineFailureStreaks.visible(items).map(\.id) == ["u1", "u2", "s2", "e2"])
    }

    @Test func aReplyOrAnotherCauseBreaksTheStreak() {
        let reply = item("a1", 4, ["type": "assistant_message", "text": "ok", "streaming": false])
        let items = [user("u1", 1), failure("e1", 2), user("u2", 3), reply, user("u3", 5), failure("e3", 6),
                     user("u4", 7), failure("e4", 8, message: "Not signed in.")]
        let streaks = TimelineFailureStreaks(items)
        #expect(streaks.hidden.isEmpty)
        #expect(streaks.counts.isEmpty)
        #expect(TimelineFailureStreaks.visible(items).count == items.count)
    }

    @Test func differentAccountsAreDifferentFailures() {
        let items = [user("u1", 1), failure("e1", 2, provider: "claude-default"),
                     user("u2", 3), failure("e2", 4, provider: "claude-work")]
        #expect(TimelineFailureStreaks(items).hidden.isEmpty)
    }

    @Test func olderFailuresTakeTheAccountTheThreadLeftAtTheNextHandoff() {
        let handoff = item("h1", 5, ["type": "handoff", "from_provider": "claude-default", "to_provider": "claude-work",
                                     "summary": "x"])
        let items = [user("u1", 1), failure("e1", 2), user("u2", 3), handoff, user("u3", 6)]
        #expect(TimelineFailureStreaks.failedProvider(items[1], in: items, current: "claude-work") == "claude-default")
        // Without a handoff after it, the thread's current account; the item's own field wins.
        #expect(TimelineFailureStreaks.failedProvider(items[1], in: Array(items.prefix(3)), current: "claude-work")
            == "claude-work")
        let tagged = failure("e9", 9, provider: "claude-personal")
        #expect(TimelineFailureStreaks.failedProvider(tagged, in: items, current: "claude-work") == "claude-personal")
    }

    @MainActor @Test func rowReadsAsOneSentenceWithDetails() {
        var k: [String: Any] = ["type": "error", "code": "auth",
                                "message": "Not signed in for the account in ~/.claude-work.",
                                "detail": "Exit code: 1\nstderr (last lines):\nNot logged in"]
        k["provider_instance_id"] = "claude-work"
        let row = TimelineFailureRow(item: item("e1", 2, k), providerName: "Claude Work", modelId: "claude-opus-5-5",
                                     repeatCount: 3)
        #expect(row.title == "Sign in to Claude Work")
        #expect(row.reason == "Not signed in for the account in ~/.claude-work.")
        #expect(row.details.contains("Exit code: 1"))
        #expect(row.details.contains("Happened 3 times in a row."))
        #expect(row.details.contains("Provider: claude-work"))
        #expect(TimelineFailureRow.suggestsSwitch(code: "auth"))
        #expect(!TimelineFailureRow.suggestsSwitch(code: "cli_option"))
    }

    /// A daemon restart is not the agent's failure: compact "Interrupted by restart" row.
    @MainActor @Test func restartRowSaysInterruptedByRestart() {
        let k: [String: Any] = ["type": "error", "code": RestartResume.code,
                                "message": "Fondation restarted while this turn was running."]
        let row = TimelineFailureRow(item: item("e2", 4, k), providerName: "Claude")
        #expect(row.title == "Interrupted by restart")
        #expect(row.reason == "Fondation restarted while this turn was running.")
        #expect(!TimelineFailureRow.suggestsSwitch(code: RestartResume.code))
    }

    @Test func relativeTimeIsShort() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(TimelineFailureRow.relative(now.addingTimeInterval(-20), now: now) == "now")
        #expect(TimelineFailureRow.relative(now.addingTimeInterval(-300), now: now) == "5 min ago")
        #expect(TimelineFailureRow.relative(now.addingTimeInterval(-7200), now: now) == "2 hr ago")
    }
}
