import Foundation
import Testing
@testable import VitalsCore

private final class FakeProc: ProcessReader {
    var script: [[ProcessRecord]] = []
    func records() -> [ProcessRecord] { script.removeFirst() }
}

private func rec(_ pid: Int32, start: UInt64 = 1, cpu: UInt64 = 0, mem: UInt64 = 0) -> ProcessRecord {
    ProcessRecord(pid: pid, startTime: start, cpuNanos: cpu, footprint: mem, name: "p\(pid)")
}

private func recDisk(_ pid: Int32, start: UInt64 = 1, read: UInt64 = 0, write: UInt64 = 0) -> ProcessRecord {
    ProcessRecord(pid: pid, startTime: start, cpuNanos: 0, footprint: 0, name: "p\(pid)",
                  diskRead: read, diskWrite: write)
}

private let sec: UInt64 = 1_000_000_000

private func make(_ script: [[ProcessRecord]], limit: Int = 5) -> ProcessSampler {
    let r = FakeProc()
    r.script = script
    return ProcessSampler(reader: r, limit: limit)
}

@Test func processBaselineIsNil() {
    let s = make([[rec(10)]])
    #expect((try? s.sample(now: 0)) == nil)
}

@Test func processCPUFromDeltas() throws {
    let s = make([
        [rec(10, cpu: 0), rec(11, cpu: 0), rec(12, cpu: 0)],
        [rec(10, cpu: 500_000_000), rec(11, cpu: 900_000_000), rec(12, cpu: 100_000_000)],
    ], limit: 2)
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(v.byCPU.map(\.pid) == [11, 10])
    #expect(abs(v.byCPU[1].cpu - 0.5) < 1e-9)
    #expect(v.byCPU.count == 2)
}

@Test func pidReuseIgnored() throws {
    let s = make([
        [rec(10, start: 1, cpu: 100), rec(11, cpu: 0)],
        [rec(10, start: 2, cpu: 900_000_000), rec(11, cpu: 100_000_000)],
    ])
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(!v.byCPU.contains { $0.pid == 10 })
    #expect(v.byCPU.map(\.pid) == [11])
}

@Test func cpuCounterGoingBackwardsIsNew() throws {
    let s = make([[rec(10, cpu: 900)], [rec(10, cpu: 100)]])
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(v.byCPU.isEmpty)
}

@Test func exitedProcessDropped() throws {
    let s = make([[rec(10), rec(11)], [rec(11, cpu: 1)]])
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(!v.byCPU.contains { $0.pid == 10 })
    #expect(!v.byMemory.contains { $0.pid == 10 })
}

@Test func byMemorySortedByFootprint() throws {
    let recs = (1...8).map { rec(Int32($0), mem: UInt64($0) * 100) }
    let s = make([recs.shuffled(), recs.shuffled()])
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(v.byMemory.map(\.pid) == [8, 7, 6, 5, 4])
    #expect(v.byMemory.first?.footprint == 800)
}

@Test func zeroElapsedIsBaseline() throws {
    let s = make([[rec(10)], [rec(10, cpu: 5)]])
    _ = try s.sample(now: 5)
    #expect(try s.sample(now: 5) == nil)
}

// Vitals Lite has no process reader.
#if !APPSTORE
@Test(.enabled(if: ProcessInfo.processInfo.environment["VITALS_LIVE"] == "1"))
func liveProcessSample() async throws {
    let s = ProcessSampler()
    _ = try s.sample(now: Clock.nowNanos())
    try await Task.sleep(for: .seconds(1))
    let v = try #require(try s.sample(now: Clock.nowNanos()))
    #expect(!v.byCPU.isEmpty)
    #expect(v.byMemory.count == 5)
    #expect(v.byCPU.allSatisfy { $0.cpu >= 0 && $0.cpu < 64 })
    #expect(v.byMemory.first!.footprint > 0)
    // Unreadable (root-owned) pids are skipped by design, so compare with the readable ones.
    var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
    let listed = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
    var ri = rusage_info_v4()
    let readable = pids.prefix(listed).filter { pid in
        pid > 0 && withUnsafeMutablePointer(to: &ri) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        } == 0
    }.count
    let seen = LiveProcessReader().records().count
    #expect(readable > 0 && Double(seen) >= 0.9 * Double(readable), "records \(seen) of \(readable) readable, \(listed) listed")
    print("LIVE proc records=\(seen) readable=\(readable) listed=\(listed): cpu=\(v.byCPU.map { "\($0.name):\($0.cpu)" }) mem=\(v.byMemory.map { "\($0.name):\($0.footprint)" })")
}
#endif

@Test func processDiskRatesFromDeltas() throws {
    let s = make([
        [recDisk(10), recDisk(11)],
        [recDisk(10, read: 2_000_000, write: 500_000), recDisk(11, read: 100)],
    ])
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(v.byDisk.first?.pid == 10)
    #expect(v.byDisk[0].readBps == 2_000_000)
    #expect(v.byDisk[0].writeBps == 500_000)
    #expect(v.byDisk[1].pid == 11)
    #expect(v.byDisk[1].readBps == 100)
}

@Test func diskCounterResetIsNotNegative() throws {
    let s = make([[recDisk(10, read: 5_000)], [recDisk(10, read: 1_000)]])
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(v.byDisk.first?.readBps == 0)
}
