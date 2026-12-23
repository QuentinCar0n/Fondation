import Foundation
import Testing
@testable import VitalsCore

/// A 512-byte SMART log page: little-endian fields at their NVMe offsets, 128-bit counters as (low, high) words.
private func page(warning: UInt8 = 0, kelvin: UInt16 = 306, spare: UInt8 = 100, threshold: UInt8 = 99, used: UInt8 = 3,
                  read: (UInt64, UInt64) = (394_861_748, 0), written: (UInt64, UInt64) = (232_646_482, 0),
                  cycles: UInt64 = 247, hours: UInt64 = 1_301, unsafe: UInt64 = 13, media: UInt64 = 0) -> [UInt8] {
    var p = [UInt8](repeating: 0, count: 512)
    func put(_ v: UInt64, at o: Int) { for i in 0..<8 { p[o + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) } }
    p[0] = warning
    p[1] = UInt8(kelvin & 0xFF)
    p[2] = UInt8(kelvin >> 8)
    (p[3], p[4], p[5]) = (spare, threshold, used)
    put(read.0, at: 32); put(read.1, at: 40)
    put(written.0, at: 48); put(written.1, at: 56)
    put(cycles, at: 112); put(hours, at: 128); put(unsafe, at: 144); put(media, at: 160)
    return p
}

private final class FakeSMARTDisk: DiskReader, @unchecked Sendable {
    // @unchecked Sendable: test double, mutated only from the test body.
    var smart: [UInt8]? = page()
    var smartCalls = 0
    func volumes() -> [VolumeUsage] { [] }
    func ioTotals() throws -> DiskIOTotals { DiskIOTotals(read: 0, write: 0) }
    func smartLogPage() -> [UInt8]? {
        smartCalls += 1
        return smart
    }
}

private let sec: UInt64 = 1_000_000_000

@Suite struct SSDHealthTests {
    /// The values this M5 Max's internal SSD returned (serial left out).
    @Test func parsesTheLogPage() throws {
        let h = try #require(SSDHealth.parse(page()))
        #expect(h.criticalWarning == 0)
        #expect(abs(h.temperatureC! - 32.85) < 1e-9)
        #expect(h.availableSpare == 100 && h.spareThreshold == 99 && h.percentUsed == 3)
        #expect(h.bytesWritten == 232_646_482 * 512_000)
        #expect(h.bytesRead == 394_861_748 * 512_000)
        #expect(h.powerCycles == 247 && h.powerOnHours == 1_301 && h.unsafeShutdowns == 13 && h.mediaErrors == 0)
        #expect(h.healthPercent == 97)
    }

    @Test func counterHighWordCounts() throws {
        let h = try #require(SSDHealth.parse(page(written: (5, 1))))
        #expect(h.bytesWritten == (0x1p64 + 5) * 512_000)
    }

    @Test func shortPageAndNoTemperature() {
        #expect(SSDHealth.parse([UInt8](repeating: 0, count: 511)) == nil)
        #expect(SSDHealth.parse(page(kelvin: 0))?.temperatureC == nil)
    }

    @Test func wearToHealth() {
        #expect(SSDHealth.health(percentUsed: 0) == 100)
        #expect(SSDHealth.health(percentUsed: 2) == 98)
        #expect(SSDHealth.health(percentUsed: 100) == 0)
        #expect(SSDHealth.health(percentUsed: 255) == 0)   // the estimate may pass 100
    }

    @Test func healthReadHourlyAndOnRequest() throws {
        let f = FakeSMARTDisk()
        let s = DiskSampler(reader: f)
        #expect(try s.sample(now: 10 * sec)?.health?.percentUsed == 3)
        _ = try s.sample(now: 11 * sec)
        _ = try s.sample(now: (10 + 3_599) * sec)
        #expect(f.smartCalls == 1)
        f.smart = page(used: 4)
        #expect(try s.sample(now: (10 + 3_600) * sec)?.health?.percentUsed == 4)
        #expect(f.smartCalls == 2)
        s.requestHealthRefresh()
        f.smart = nil
        #expect(try s.sample(now: (11 + 3_600) * sec)?.health == nil)
        #expect(f.smartCalls == 3)
        // A failed read is cached too: no retry every tick.
        _ = try s.sample(now: (12 + 3_600) * sec)
        #expect(f.smartCalls == 3)
    }

    @Test func historyDropsHealth() {
        let d = DiskSnapshot(volumes: [], readBps: 1, writeBps: 2, health: SSDHealth.parse(page()))
        #expect(d.forHistory.health == nil)
    }
}

// Vitals Lite has no SMART reader.
#if !APPSTORE
@Test(.enabled(if: ProcessInfo.processInfo.environment["VITALS_LIVE"] == "1"))
func liveSSDHealth() throws {
    let h = try #require(LiveDiskReader().smartLogPage().flatMap(SSDHealth.parse))
    print("LIVE ssd: used=\(h.percentUsed)% spare=\(h.availableSpare)%/\(h.spareThreshold)% temp=\(String(describing: h.temperatureC)) written=\(h.bytesWritten) read=\(h.bytesRead) hours=\(h.powerOnHours) cycles=\(h.powerCycles) unsafe=\(h.unsafeShutdowns) media=\(h.mediaErrors) warning=\(h.criticalWarning)")
}
#endif
