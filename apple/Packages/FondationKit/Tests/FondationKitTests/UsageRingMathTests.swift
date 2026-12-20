import XCTest
@testable import FondationKit

final class UsageRingMathTests: XCTestCase {
    func testLevelThresholds() {
        XCTAssertEqual(UsageRingMath.level(usedPercent: 0), .normal)
        XCTAssertEqual(UsageRingMath.level(usedPercent: 79.9), .normal)
        XCTAssertEqual(UsageRingMath.level(usedPercent: 80), .warning)
        XCTAssertEqual(UsageRingMath.level(usedPercent: 94.9), .warning)
        XCTAssertEqual(UsageRingMath.level(usedPercent: 95), .critical)
        XCTAssertEqual(UsageRingMath.level(usedPercent: 100), .critical)
    }

    func testEffectiveUsedResetsAndClamps() {
        XCTAssertEqual(UsageRingMath.effectiveUsed(70, resetsAtMs: 1_000, nowMs: 2_000), 0)
        XCTAssertEqual(UsageRingMath.effectiveUsed(70, resetsAtMs: 3_000, nowMs: 2_000), 70)
        XCTAssertEqual(UsageRingMath.effectiveUsed(130, resetsAtMs: nil, nowMs: 2_000), 100)
        XCTAssertEqual(UsageRingMath.effectiveUsed(-3, resetsAtMs: nil, nowMs: 2_000), 0)
    }

    func testMostConstrainedPicksHighestThenLatestReset() {
        let now: Int64 = 10_000
        let c = [
            UsageRingMath.Candidate(id: "session", usedPercent: 62, resetsAtMs: 20_000),
            UsageRingMath.Candidate(id: "stale", usedPercent: 99, resetsAtMs: 5_000),
            UsageRingMath.Candidate(id: "weekly", usedPercent: 40, resetsAtMs: 90_000),
        ]
        XCTAssertEqual(UsageRingMath.mostConstrained(c, nowMs: now)?.id, "session")
        let tie = [
            UsageRingMath.Candidate(id: "a", usedPercent: 50, resetsAtMs: 20_000),
            UsageRingMath.Candidate(id: "b", usedPercent: 50, resetsAtMs: 80_000),
        ]
        XCTAssertEqual(UsageRingMath.mostConstrained(tie, nowMs: now)?.id, "b")
        XCTAssertNil(UsageRingMath.mostConstrained([], nowMs: now))
    }

    func testCountdown() {
        let now: Int64 = 0
        XCTAssertNil(UsageRingMath.countdown(resetsAtMs: nil, nowMs: now))
        XCTAssertEqual(UsageRingMath.countdown(resetsAtMs: -5, nowMs: now), "now")
        XCTAssertEqual(UsageRingMath.countdown(resetsAtMs: 20_000, nowMs: now), "1m")
        XCTAssertEqual(UsageRingMath.countdown(resetsAtMs: (2 * 3600 + 14 * 60) * 1000, nowMs: now), "2h 14m")
        XCTAssertEqual(UsageRingMath.countdown(resetsAtMs: (3 * 86400 + 4 * 3600) * 1000, nowMs: now), "3d 4h")
        XCTAssertEqual(UsageRingMath.countdown(resetsAtMs: 2 * 86400 * 1000, nowMs: now), "2d")
    }

    func testSpanLabel() {
        XCTAssertEqual(UsageRingMath.spanLabel(minutes: 300), "5-hour window")
        XCTAssertEqual(UsageRingMath.spanLabel(minutes: 10_080), "7-day window")
        XCTAssertEqual(UsageRingMath.spanLabel(minutes: 1440), "Daily window")
        XCTAssertEqual(UsageRingMath.spanLabel(minutes: 43_200), "Monthly window")
        XCTAssertNil(UsageRingMath.spanLabel(minutes: nil))
    }

    func testIssueFromDaemonMessages() {
        XCTAssertEqual(UsageRingMath.issue(for: "Sign in to Claude Code to see limits."), .notSignedIn)
        XCTAssertEqual(UsageRingMath.issue(for: "Sign in to Codex to see limits."), .notSignedIn)
        XCTAssertEqual(UsageRingMath.issue(for: "The Claude sign-in expired. Open Claude Code to refresh it."), .signInExpired)
        XCTAssertEqual(UsageRingMath.issue(for: "Could not reach Anthropic to read limits."), .unreachable)
        XCTAssertEqual(UsageRingMath.issue(for: "Allow usage access to show this agent's limits."), .usageAccessOff)
        XCTAssertEqual(UsageRingMath.issue(for: "Claude did not return usable limits."), .other)
    }

    func testAccessibilityLabel() {
        XCTAssertEqual(UsageRingMath.accessibilityLabel(usedPercent: 61.6, account: "Claude Personal", window: "5-hour"),
                       "Usage, 62% of Claude Personal 5-hour limit used")
        XCTAssertEqual(UsageRingMath.accessibilityLabel(usedPercent: nil, account: nil, window: nil),
                       "Usage, no limits reported")
    }
}
