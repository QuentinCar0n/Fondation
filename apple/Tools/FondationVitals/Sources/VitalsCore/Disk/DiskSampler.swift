import Foundation

/// Cumulative counters summed over the block storage drivers.
public struct DiskIOTotals: Sendable, Equatable {
    public var read, write: UInt64
    /// Read and write operations; nil when no driver reports them.
    public var readOps, writeOps: UInt64?
    public init(read: UInt64, write: UInt64, readOps: UInt64? = nil, writeOps: UInt64? = nil) {
        self.read = read
        self.write = write
        self.readOps = readOps
        self.writeOps = writeOps
    }
}

public protocol DiskReader {
    func volumes() -> [VolumeUsage]
    func ioTotals() throws -> DiskIOTotals
    /// The internal NVMe drive's 512-byte SMART log page; nil when unreadable. Default: none.
    func smartLogPage() -> [UInt8]?
}

public extension DiskReader {
    func smartLogPage() -> [UInt8]? { nil }
}

public final class DiskSampler: Sampler {
    // Only touched on the engine queue.
    public typealias Value = DiskSnapshot

    /// 30 s: Finder's free space comes from CacheDelete, too costly for every tick (Task 14 perf gate).
    private static let volumeRefreshNanos: UInt64 = 30_000_000_000

    private let reader: DiskReader
    private var baseline: DiskIOTotals?
    private var lastNow: UInt64?
    private var volumeCache: [VolumeUsage] = []
    private var volumesAt: UInt64?
    /// The last SMART read and when (engine clock); a failed read is kept too, so it is not retried every tick.
    private var healthCache: (at: UInt64, value: SSDHealth?)?
    /// Set from the main thread when the disk dropdown opens: the next sample reads SMART again.
    private let refreshLock = NSLock()
    private var refreshRequested = false
    public static let healthInterval: UInt64 = 3_600_000_000_000

    public init(reader: DiskReader = LiveDiskReader()) {
        self.reader = reader
    }

    public func reset() {
        baseline = nil
        lastNow = nil
        volumesAt = nil
    }

    /// The next sample reads SMART again, whatever the cache's age. Safe from any thread.
    public func requestHealthRefresh() {
        refreshLock.lock(); defer { refreshLock.unlock() }
        refreshRequested = true
    }

    /// The cached health while younger than an hour and no refresh was requested, else a fresh read.
    private func health(now: UInt64) -> SSDHealth? {
        refreshLock.lock()
        let forced = refreshRequested
        refreshRequested = false
        refreshLock.unlock()
        if !forced, let c = healthCache, now >= c.at, now - c.at < Self.healthInterval { return c.value }
        let value = reader.smartLogPage().flatMap(SSDHealth.parse)
        healthCache = (now, value)
        return value
    }

    public func sample(now: UInt64) throws -> DiskSnapshot? {
        let totals = try reader.ioTotals()
        let previous = baseline
        let previousNow = lastNow
        baseline = totals
        lastNow = now

        if volumesAt == nil || now >= volumesAt! &+ Self.volumeRefreshNanos {
            volumeCache = reader.volumes().sorted { a, b in
                if (a.path == "/") != (b.path == "/") { return a.path == "/" }
                if a.name != b.name { return a.name < b.name }
                return a.path < b.path
            }
            volumesAt = now
        }

        let elapsed = previousNow.flatMap { now > $0 ? Double(now - $0) / 1e9 : nil }
        return DiskSnapshot(
            volumes: volumeCache,
            readBps: Self.rate(totals.read, previous?.read, seconds: elapsed) ?? 0,
            writeBps: Self.rate(totals.write, previous?.write, seconds: elapsed) ?? 0,
            readOps: Self.rate(totals.readOps, previous?.readOps, seconds: elapsed),
            writeOps: Self.rate(totals.writeOps, previous?.writeOps, seconds: elapsed),
            health: health(now: now))
    }

    /// Per second change of a counter: nil when the counter is unread, 0 without a previous reading or elapsed
    /// time, and 0 when it went down (disk ejected): never treated as a wrap.
    public static func rate(_ current: UInt64?, _ previous: UInt64?, seconds: Double?) -> Double? {
        guard let current else { return nil }
        guard let previous, let seconds, seconds > 0, current >= previous else { return 0 }
        return Double(current - previous) / seconds
    }
}
