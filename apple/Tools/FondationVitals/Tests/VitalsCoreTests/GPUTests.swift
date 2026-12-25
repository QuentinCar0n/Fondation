import Foundation
import Testing
@testable import VitalsCore

private struct FakeGPU: GPUReader {
    var stats: [[String: Any]]
    func performanceStatistics() -> [[String: Any]] { stats }
}

@Test func gpuMaxAcrossDevices() throws {
    let r = FakeGPU(stats: [
        ["Device Utilization %": 12, "In use system memory": 1000],
        ["Device Utilization %": 40, "In use system memory": 3000],
    ])
    let s = try #require(try GPUSampler(reader: r).sample(now: 0))
    #expect(s.utilization == 0.40)
    #expect(s.memoryInUse == 4000)
}

@Test func gpuMissingKeysUnsupported() {
    #expect(throws: SamplerError.self) { _ = try GPUSampler(reader: FakeGPU(stats: [])).sample(now: 0) }
    #expect(throws: SamplerError.self) { _ = try GPUSampler(reader: FakeGPU(stats: [["x": 1]])).sample(now: 0) }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["VITALS_LIVE"] == "1"))
func liveGPUSample() throws {
    let s = try #require(try GPUSampler().sample(now: Clock.nowNanos()))
    #expect((0...1).contains(s.utilization))
    #expect(s.memoryInUse > 0)
}

@Test func gpuNonFiniteOrHugeValuesNeverTrap() throws {
    let r = FakeGPU(stats: [
        ["Device Utilization %": Double.nan, "In use system memory": Double.infinity],
        ["Device Utilization %": 30, "In use system memory": 1e30],
        ["In use system memory": Double.nan],
        ["In use system memory": 2048.0],
    ])
    let s = try #require(try GPUSampler(reader: r).sample(now: 0))
    #expect(s.utilization == 0.30)
    #expect(s.memoryInUse == UInt64.max)
}
