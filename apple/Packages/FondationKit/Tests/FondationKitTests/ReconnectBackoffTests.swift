import XCTest
@testable import FondationKit

/// Reconnect policy shared by the relay tunnel and the store's event stream.
final class ReconnectBackoffTests: XCTestCase {
    func testFirstRetryAfterAWorkingLinkIsAlmostImmediate() {
        var b = ReconnectBackoff(base: 1, cap: 8, firstRetry: 0.3)
        XCTAssertEqual(b.next(random: 0), 0.3, accuracy: 1e-9)
        XCTAssertEqual(b.failures, 1)
    }

    func testGrowsExponentiallyUpToTheCap() {
        var b = ReconnectBackoff(base: 1, cap: 8, firstRetry: 0.3)
        let delays = (0..<8).map { _ in b.next(random: 0) }
        XCTAssertEqual(delays, [0.3, 2, 4, 8, 8, 8, 8, 8])
    }

    func testJitterAddsAtMostAQuarter() {
        var low = ReconnectBackoff(base: 1, cap: 8)
        var high = ReconnectBackoff(base: 1, cap: 8)
        _ = low.next(random: 0); _ = high.next(random: 1)
        XCTAssertEqual(low.next(random: 0), 2, accuracy: 1e-9)
        XCTAssertEqual(high.next(random: 1), 2.5, accuracy: 1e-9)
        // Out-of-range random values are clamped.
        var odd = ReconnectBackoff(base: 1, cap: 8)
        _ = odd.next(random: 5)
        XCTAssertLessThanOrEqual(odd.next(random: 5), 2.5)
    }

    func testHostOfflineStaysShortSoARestartedMacIsFoundQuickly() {
        var b = ReconnectBackoff(base: 1, cap: 8, firstRetry: 0.3, hostOfflineCap: 2)
        let delays = (0..<10).map { _ in b.next(hostOffline: true, random: 0) }
        XCTAssertEqual(delays.first, 0.3)
        XCTAssertTrue(delays.dropFirst().allSatisfy { $0 == 2 }, "\(delays)")
        // Worst case to find a daemon that restarted 30 s ago: one short wait.
        XCTAssertLessThanOrEqual(delays.max()!, 2.5)
    }

    func testResetAfterSuccessRestartsTheSchedule() {
        var b = ReconnectBackoff(base: 1, cap: 8, firstRetry: 0.3)
        for _ in 0..<6 { _ = b.next(random: 0) }
        XCTAssertEqual(b.next(random: 0), 8)
        b.reset()
        XCTAssertEqual(b.failures, 0)
        XCTAssertEqual(b.next(random: 0), 0.3, accuracy: 1e-9)
    }

    func testHugeFailureCountsDoNotOverflow() {
        var b = ReconnectBackoff(base: 0.4, cap: 2, firstRetry: 0.25)
        for _ in 0..<10_000 { _ = b.next(random: 0) }
        XCTAssertEqual(b.next(random: 0), 2)
    }

    /// The store's schedule: drop, 0.25 s, then 0.8, 1.6, 2 s (a daemon that comes back is
    /// found within 2.5 s at worst).
    func testStoreScheduleMatchesTheEventStreamPolicy() {
        var b = ReconnectBackoff(base: 0.4, cap: 2, firstRetry: 0.25, hostOfflineCap: 2)
        let delays = (0..<6).map { _ in b.next(random: 0) }
        for (got, want) in zip(delays, [0.25, 0.8, 1.6, 2, 2, 2]) {
            XCTAssertEqual(got, want, accuracy: 1e-9)
        }
    }

    /// Daemon restart: a working link lost less than 15 s ago is retried every 0.5 s, so the
    /// client is back under a second after the daemon (pilot 2026-12-15, bug 4).
    func testRestartWindowKeepsAttemptsHalfASecondApart() {
        var b = ReconnectBackoff(base: 0.4, cap: 2, firstRetry: 0.02, hostOfflineCap: 2)
        let worst = (0..<8).map { _ in ReconnectBackoff.restartAware(b.next(random: 1), sinceLost: 3) }
        XCTAssertLessThanOrEqual(worst.max() ?? 0, ReconnectBackoff.restartRetry + 1e-9)
        XCTAssertEqual(worst.first ?? 0, 0.025, accuracy: 1e-9, "a shorter delay is kept")
        // Past the window, or with no working link lost, the backoff is unchanged.
        XCTAssertEqual(ReconnectBackoff.restartAware(2, sinceLost: 16), 2)
        XCTAssertEqual(ReconnectBackoff.restartAware(2, sinceLost: nil), 2)
        // The relay's host-offline schedule (cap 2 s) shrinks the same way.
        var relay = ReconnectBackoff(base: 1, cap: 8, firstRetry: 0.3, hostOfflineCap: 2)
        _ = relay.next(hostOffline: true, random: 1)
        XCTAssertEqual(ReconnectBackoff.restartAware(relay.next(hostOffline: true, random: 1), sinceLost: 1), 0.5)
    }
}
