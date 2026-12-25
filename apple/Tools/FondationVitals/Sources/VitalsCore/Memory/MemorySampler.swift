import Foundation

public protocol MemoryReader {
    func counts() throws -> VMCounts
}

public final class MemorySampler: Sampler {
    // Only touched on the engine queue.
    public typealias Value = MemorySnapshot

    private let reader: MemoryReader

    public init(reader: MemoryReader = LiveMemoryReader()) {
        self.reader = reader
    }

    /// No baseline state: memory is an instantaneous reading.
    public func reset() {}

    public func sample(now _: UInt64) throws -> MemorySnapshot? {
        let c = try reader.counts()
        let ps = c.pageSize
        // Activity Monitor math: app = anonymous minus purgeable; cached = file-backed plus purgeable;
        // free excludes speculative pages (the kernel's free_count includes them).
        let app = (c.internalPages &- min(c.purgeable, c.internalPages)) &* ps
        let cached = (c.externalPages &+ c.purgeable) &* ps
        let free = (c.free &- min(c.speculative, c.free)) &* ps
        return MemorySnapshot(
            total: c.total,
            app: app,
            wired: c.wired &* ps,
            compressed: c.compressor &* ps,
            cached: cached,
            free: free,
            pressure: MemoryPressure(rawValue: c.pressureLevel) ?? .normal,
            swapUsed: c.swapUsed,
            swapTotal: c.swapTotal,
            pageIns: c.pageins &* ps, pageOuts: c.pageouts &* ps)
    }
}
