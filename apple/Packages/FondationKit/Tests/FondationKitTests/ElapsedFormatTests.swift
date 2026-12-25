import Foundation
import Testing
@testable import FondationKit

/// Durations read the same everywhere, with no "2,904m" (iPhone home, 2026-12-19).
struct ElapsedFormatTests {
    @Test func timerTicksThroughUnits() {
        #expect(ElapsedFormat.timer(0) == "0s")
        #expect(ElapsedFormat.timer(42) == "42s")
        #expect(ElapsedFormat.timer(264) == "4m 24s")
        #expect(ElapsedFormat.timer(3 * 3600 + 5 * 60) == "3h 5m")
        #expect(ElapsedFormat.timer(48 * 3600 + 25 * 60) == "2d 0h")
        #expect(ElapsedFormat.timer(-5) == "0s")
    }

    @Test func shortNeverPrintsThousandsOfMinutes() {
        #expect(ElapsedFormat.short(30) == "30s")
        #expect(ElapsedFormat.short(12 * 60) == "12m")
        #expect(ElapsedFormat.short(3600) == "1h")
        #expect(ElapsedFormat.short(3 * 3600 + 5 * 60) == "3h 5m")
        // 2,904 minutes, the bug the user saw on the home screen.
        #expect(ElapsedFormat.short(2904 * 60) == "2d")
        #expect(!ElapsedFormat.short(2904 * 60).contains(","))
    }

    @Test func shortFromMilliseconds() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let start = Int64((1_000_000 - 90) * 1000)
        #expect(ElapsedFormat.short(fromMs: start, to: now) == "1m")
    }

    /// A command row said "100,436 ms" on the Mac and "100.4s" on the iPhone (issue #9).
    @Test func exactReadsTheSameOnEveryDevice() {
        #expect(ElapsedFormat.exact(ms: 0) == "0 ms")
        #expect(ElapsedFormat.exact(ms: 999) == "999 ms")
        #expect(ElapsedFormat.exact(ms: 1000) == "1.0s")
        #expect(ElapsedFormat.exact(ms: 100_436) == "100.4s")
        #expect(ElapsedFormat.exact(ms: 3_600_000) == "3600.0s")
    }

    @Test func workingRowFormatUsesTheSharedTimer() {
        #expect(AgentWorkingRow.format(48 * 3600 + 25 * 60) == "2d 0h")
    }
}
