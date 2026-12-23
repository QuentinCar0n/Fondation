import Foundation

public protocol GPUReader {
    /// One PerformanceStatistics dictionary per accelerator.
    func performanceStatistics() -> [[String: Any]]
}

public final class GPUSampler: Sampler {
    // Only touched on the engine queue.
    public typealias Value = GPUSnapshot

    private let reader: GPUReader

    public init(reader: GPUReader = LiveGPUReader()) {
        self.reader = reader
    }

    public func reset() {}

    public func sample(now: UInt64) throws -> GPUSnapshot? {
        var util: Double?
        var memory: UInt64 = 0
        for stats in reader.performanceStatistics() {
            if let u = BatterySampler.number(stats["Device Utilization %"]), u.isFinite {
                util = Swift.max(util ?? 0, u)
            }
            // Non-finite values are skipped and huge ones clamped: UInt64(_:) traps on both.
            if let m = BatterySampler.number(stats["In use system memory"]), m.isFinite, m > 0 {
                let bytes = m >= 0x1p64 ? UInt64.max : UInt64(m)
                let (sum, overflow) = memory.addingReportingOverflow(bytes)
                memory = overflow ? UInt64.max : sum
            }
        }
        guard let util else { throw SamplerError.unsupported }
        return GPUSnapshot(utilization: Swift.min(Swift.max(util / 100, 0), 1), memoryInUse: memory)
    }
}
