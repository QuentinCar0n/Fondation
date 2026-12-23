import Darwin
import Foundation
import Testing
@testable import VitalsCore

private final class FakeDisk: DiskReader, @unchecked Sendable {
    // @unchecked Sendable: test double, mutated only from the test body.
    var vols: [VolumeUsage] = []
    var io: [(read: UInt64, write: UInt64)] = []
    var volumeCalls = 0
    private var index = 0

    func volumes() -> [VolumeUsage] {
        volumeCalls += 1
        return vols
    }
    /// Operation counters, parallel to `io`; empty = the reader has none.
    var ops: [(read: UInt64, write: UInt64)] = []
    func ioTotals() throws -> DiskIOTotals {
        let r = io[min(index, io.count - 1)]
        let o = ops.isEmpty ? nil : ops[min(index, ops.count - 1)]
        index += 1
        return DiskIOTotals(read: r.read, write: r.write, readOps: o?.read, writeOps: o?.write)
    }
}

private func vol(_ name: String, _ path: String, total: UInt64 = 100, available: UInt64 = 40) -> VolumeUsage {
    VolumeUsage(name: name, path: path, total: total, available: available)
}

private let sec: UInt64 = 1_000_000_000

@Test func ioRatesFromDeltas() throws {
    let f = FakeDisk()
    f.vols = [vol("Macintosh HD", "/")]
    f.io = [(0, 0), (6_000_000, 2_000_000)]
    let s = DiskSampler(reader: f)
    let first = try #require(try s.sample(now: 10 * sec))
    #expect(first.volumes.count == 1)
    #expect(first.readBps == 0)
    #expect(first.writeBps == 0)
    let second = try #require(try s.sample(now: 12 * sec))
    #expect(second.readBps == 3_000_000)
    #expect(second.writeBps == 1_000_000)
}

@Test func ioCounterDropResets() throws {
    let f = FakeDisk()
    f.io = [(5_000_000, 5_000_000), (1_000, 1_000), (3_000, 5_000)]
    let s = DiskSampler(reader: f)
    _ = try s.sample(now: 10 * sec)
    let dropped = try #require(try s.sample(now: 11 * sec))
    #expect(dropped.readBps == 0)
    #expect(dropped.writeBps == 0)
    // Baseline moved to the lower totals, so the next round is a normal delta.
    let next = try #require(try s.sample(now: 12 * sec))
    #expect(next.readBps == 2_000)
    #expect(next.writeBps == 4_000)
}

@Test func opsRatesFromDeltas() throws {
    let f = FakeDisk()
    f.io = [(0, 0), (0, 0), (0, 0)]
    f.ops = [(1_000, 500), (3_400, 900), (3_400, 900)]
    let s = DiskSampler(reader: f)
    let first = try #require(try s.sample(now: 10 * sec))
    #expect(first.readOps == 0 && first.writeOps == 0)
    let second = try #require(try s.sample(now: 12 * sec))
    #expect(second.readOps == 1_200)
    #expect(second.writeOps == 200)
    #expect(second.totalOps == 1_400)
    let idle = try #require(try s.sample(now: 13 * sec))
    #expect(idle.totalOps == 0)
}

/// A counter that goes down (a disk ejected, its counts gone from the sum) gives 0 that round, never a wrap, and
/// the next round is a normal delta from the lower value.
@Test func opsCounterDropIsNoWrap() throws {
    let f = FakeDisk()
    f.io = [(0, 0)]
    f.ops = [(UInt64.max - 10, 50_000), (100, 40_000), (400, 40_100)]
    let s = DiskSampler(reader: f)
    _ = try s.sample(now: 10 * sec)
    let dropped = try #require(try s.sample(now: 11 * sec))
    #expect(dropped.readOps == 0 && dropped.writeOps == 0)
    let next = try #require(try s.sample(now: 12 * sec))
    #expect(next.readOps == 300 && next.writeOps == 100)
}

@Test func opsUnreadStayNil() throws {
    let f = FakeDisk()
    f.io = [(0, 0), (1_000, 0)]
    let s = DiskSampler(reader: f)
    _ = try s.sample(now: 10 * sec)
    let v = try #require(try s.sample(now: 11 * sec))
    #expect(v.readOps == nil && v.writeOps == nil && v.totalOps == nil)
    #expect(v.readBps == 1_000)
}

@Test func rateHelper() {
    #expect(DiskSampler.rate(nil, 5, seconds: 1) == nil)
    #expect(DiskSampler.rate(10, nil, seconds: 1) == 0)
    #expect(DiskSampler.rate(10, 5, seconds: nil) == 0)
    #expect(DiskSampler.rate(10, 5, seconds: 0) == 0)
    #expect(DiskSampler.rate(4, 5, seconds: 1) == 0)
    #expect(DiskSampler.rate(15, 5, seconds: 2) == 5)
}

@Test func opsFormat() {
    #expect(Format.ops(0) == "0")
    #expect(Format.ops(340.4) == "340")
    #expect(Format.ops(999.4) == "999")
    #expect(Format.ops(999.6) == "1.0k")
    #expect(Format.ops(1_234) == "1.2k")
    #expect(Format.ops(9_960) == "10k")
    #expect(Format.ops(12_400) == "12k")
    #expect(Format.ops(999_700) == "1.0M")
    #expect(Format.ops(3_400_000) == "3.4M")
    #expect(Format.ops(.nan) == "0")
    #expect(Format.ops(-3) == "0")
}

@Test func historyKeepsOps() {
    let d = DiskSnapshot(volumes: [], readBps: 1, writeBps: 2, readOps: 30, writeOps: 40)
    #expect(d.forHistory.readOps == 30 && d.forHistory.writeOps == 40)
}

@Test func bootVolumeFirst() throws {
    let f = FakeDisk()
    f.vols = [vol("Zed", "/Volumes/Zed"), vol("Alpha", "/Volumes/Alpha"), vol("Macintosh HD", "/")]
    f.io = [(0, 0)]
    let s = DiskSampler(reader: f)
    let v = try #require(try s.sample(now: sec))
    #expect(v.volumes.map(\.path) == ["/", "/Volumes/Alpha", "/Volumes/Zed"])
}

/// Task 14 perf gate: the volume list (Finder's "important usage" free space, answered by
/// CacheDelete) was the costliest engine read at a 10 s refresh; free space moves slowly, 30 s.
@Test func volumesRefreshedEvery30s() throws {
    let f = FakeDisk()
    f.vols = [vol("Macintosh HD", "/")]
    f.io = [(0, 0)]
    let s = DiskSampler(reader: f)
    _ = try s.sample(now: 100 * sec)
    #expect(f.volumeCalls == 1)
    _ = try s.sample(now: 110 * sec)
    _ = try s.sample(now: 129 * sec)
    #expect(f.volumeCalls == 1)
    _ = try s.sample(now: 130 * sec)
    #expect(f.volumeCalls == 2)
}

@Test func usedFractionFromTotals() {
    #expect(vol("a", "/", total: 200, available: 50).usedFraction == 0.75)
    #expect(vol("a", "/", total: 0, available: 0).usedFraction == 0)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["VITALS_LIVE"] == "1"))
func liveDiskSample() throws {
    let s = DiskSampler()
    let v = try #require(try s.sample(now: Clock.nowNanos()))
    let boot = try #require(v.volumes.first { $0.path == "/" })
    var st = statfs()
    #expect(statfs("/", &st) == 0)
    let expected = Double(st.f_blocks) * Double(st.f_bsize)
    #expect(abs(Double(boot.total) - expected) <= expected * 0.01)
    #expect(boot.available <= boot.total)
    print("LIVE disk: volumes=\(v.volumes.map(\.path)) boot=\(boot)")
}
