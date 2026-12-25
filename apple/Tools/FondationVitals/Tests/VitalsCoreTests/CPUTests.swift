import Foundation
import Testing
@testable import VitalsCore

private final class FakeCPU: CPUReader {
    var script: [[CoreTicks]] = []
    var levels: [(name: String, count: Int)] = []
    var load = LoadAverage(one: 1, five: 2, fifteen: 3)
    var boot = Date(timeIntervalSince1970: 1_000)
    func ticks() throws -> [CoreTicks] { script.removeFirst() }
    func loadAverage() -> LoadAverage { load }
    func bootTime() -> Date { boot }
}

private func t(_ u: UInt64, _ s: UInt64, _ i: UInt64, _ n: UInt64 = 0) -> CoreTicks {
    CoreTicks(user: u, system: s, idle: i, nice: n)
}

private func make(_ script: [[CoreTicks]], levels: [(name: String, count: Int)] = []) -> (CPUSampler, FakeCPU) {
    let r = FakeCPU()
    r.script = script
    r.levels = levels
    return (CPUSampler(reader: r, now: { Date(timeIntervalSince1970: 1_500) }), r)
}

@Test func firstSampleIsBaseline() throws {
    let (s, _) = make([[t(1, 1, 1)]])
    #expect(try s.sample(now: 0) == nil)
}

@Test func usageFromDeltas() throws {
    let (s, _) = make([
        [t(100, 100, 100), t(100, 100, 100)],
        [t(130, 110, 160), t(110, 100, 190)],
    ])
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: 1))
    #expect(abs(v.user - 0.20) < 1e-9)
    #expect(abs(v.system - 0.05) < 1e-9)
    #expect(abs(v.idle - 0.75) < 1e-9)
    #expect(abs(v.total - 0.25) < 1e-9)
    #expect(abs(v.cores[0].user - 0.30) < 1e-9)
    #expect(abs(v.cores[0].system - 0.10) < 1e-9)
    #expect(v.load == LoadAverage(one: 1, five: 2, fifteen: 3))
    #expect(v.uptime == 500)
}

@Test func niceFoldsIntoUser() throws {
    let (s, _) = make([[t(0, 0, 0, 0)], [t(10, 0, 50, 40)]])
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: 1))
    #expect(abs(v.user - 0.5) < 1e-9)
    #expect(abs(v.idle - 0.5) < 1e-9)
}

private func levelsFor(_ levels: [(name: String, count: Int)], cores: Int) throws -> [Int] {
    let z = t(0, 0, 0)
    let row = [CoreTicks](repeating: z, count: cores)
    let (s, _) = make([row, row], levels: levels)
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: 1))
    #expect(v.levelNames == levels.map(\.name))
    #expect(v.cores.map(\.index) == Array(0..<cores))
    return v.cores.map(\.level)
}

@Test func levelsAssignedSlowestFirst() throws {
    let l = try levelsFor([("Super", 6), ("Performance", 12)], cores: 18)
    #expect(l == [Int](repeating: 1, count: 12) + [Int](repeating: 0, count: 6))
}

@Test func olderChipLevels() throws {
    let l = try levelsFor([("Performance", 4), ("Efficiency", 4)], cores: 8)
    #expect(l == [1, 1, 1, 1, 0, 0, 0, 0])
}

@Test func intelHasNoLevels() throws {
    #expect(try levelsFor([], cores: 4) == [0, 0, 0, 0])
}

@Test func levelCountMismatchFallsBackToZero() throws {
    let l = try levelsFor([("Super", 6), ("Performance", 12)], cores: 16)
    #expect(l == [Int](repeating: 0, count: 16))
}

@Test func coreCountChangeResets() throws {
    let a = t(1, 1, 1)
    let (s, _) = make([[a, a], [a, a, a], [a, a, a]])
    _ = try s.sample(now: 0)
    #expect(try s.sample(now: 1) == nil)
    #expect(try s.sample(now: 2) != nil)
}

@Test func zeroDeltaIsIdle() throws {
    let a = t(5, 5, 5)
    let (s, _) = make([[a, a], [a, a]])
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: 1))
    #expect(v.idle == 1)
    #expect(v.total == 0)
    #expect(v.cores.allSatisfy { $0.user == 0 && $0.system == 0 })
}

@Test func resetDropsBaseline() throws {
    let a = t(1, 1, 1)
    let (s, _) = make([[a], [a]])
    _ = try s.sample(now: 0)
    s.reset()
    #expect(try s.sample(now: 1) == nil)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["VITALS_LIVE"] == "1"))
func liveCPUSample() async throws {
    let s = CPUSampler()
    _ = try s.sample(now: Clock.nowNanos())
    try await Task.sleep(for: .seconds(1))
    let v = try #require(try s.sample(now: Clock.nowNanos()))
    var n32: Int32 = 0
    var size = MemoryLayout<Int32>.size
    #expect(sysctlbyname("hw.logicalcpu", &n32, &size, nil, 0) == 0)
    #expect(v.cores.count == Int(n32))
    #expect((0.0...1.0).contains(v.total))
    #expect((0.0...1.0).contains(v.idle))
    #expect(v.uptime > 0)
    var nl: Int32 = 0
    size = MemoryLayout<Int32>.size
    sysctlbyname("hw.nperflevels", &nl, &size, nil, 0)
    #expect(v.levelNames.count == Int(nl))
    print("LIVE cpu: cores=\(v.cores.count) levels=\(v.levelNames) total=\(v.total) load=\(v.load) uptime=\(v.uptime)")
}
