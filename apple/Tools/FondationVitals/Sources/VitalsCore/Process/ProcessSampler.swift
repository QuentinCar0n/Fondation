import Foundation

public struct ProcessRecord: Sendable {
    public var pid: Int32
    /// Start time in mach absolute units; together with pid it identifies one process lifetime.
    public var startTime: UInt64
    public var cpuNanos: UInt64
    public var footprint: UInt64
    public var name: String
    /// Cumulative bytes read from and written to storage since the process started.
    public var diskRead: UInt64
    public var diskWrite: UInt64
    public init(pid: Int32, startTime: UInt64, cpuNanos: UInt64, footprint: UInt64, name: String,
                diskRead: UInt64 = 0, diskWrite: UInt64 = 0) {
        self.pid = pid
        self.startTime = startTime
        self.cpuNanos = cpuNanos
        self.footprint = footprint
        self.name = name
        self.diskRead = diskRead
        self.diskWrite = diskWrite
    }
}

public protocol ProcessReader {
    func records() -> [ProcessRecord]
}

/// Lists no process: Vitals Lite, where process listing is left out.
public struct NoProcessReader: ProcessReader {
    public init() {}
    public func records() -> [ProcessRecord] { [] }
}

public final class ProcessSampler: Sampler {
    public typealias Value = ProcessList

    private let reader: ProcessReader
    private let limit: Int
    private var previous: [Int32: ProcessRecord] = [:]
    private var previousNow: UInt64?

    public init(reader: ProcessReader = ProcessSampler.liveReader, limit: Int = 5) {
        self.reader = reader
        self.limit = limit
    }

    /// The machine's reader: libproc in the full app, none in Vitals Lite (the sandbox hides other processes).
    public static var liveReader: any ProcessReader {
        #if APPSTORE
        NoProcessReader()
        #else
        LiveProcessReader()
        #endif
    }

    public func reset() {
        previous = [:]
        previousNow = nil
    }

    public func sample(now: UInt64) throws -> ProcessList? {
        let records = reader.records()
        guard let before = previousNow, now > before else {
            // First call stores the baseline; a call with no elapsed time keeps the old one.
            if previousNow == nil { store(records, now) }
            return nil
        }
        let elapsed = Double(now - before)
        var usages: [ProcessUsage] = []
        usages.reserveCapacity(records.count)
        var withCPU: [ProcessUsage] = []
        for r in records {
            var cpu: Double?
            var readBps = 0.0
            var writeBps = 0.0
            // A reused pid has a different start time; a smaller counter means the same. Both are new.
            if let p = previous[r.pid], p.startTime == r.startTime {
                if r.cpuNanos >= p.cpuNanos { cpu = Double(r.cpuNanos - p.cpuNanos) / elapsed }
                // Disk counters are in bytes and elapsed is in nanoseconds.
                if r.diskRead >= p.diskRead { readBps = Double(r.diskRead - p.diskRead) * 1e9 / elapsed }
                if r.diskWrite >= p.diskWrite { writeBps = Double(r.diskWrite - p.diskWrite) * 1e9 / elapsed }
            }
            usages.append(ProcessUsage(pid: r.pid, name: r.name, cpu: cpu ?? 0, footprint: r.footprint,
                                       readBps: readBps, writeBps: writeBps))
            if let cpu {
                withCPU.append(ProcessUsage(pid: r.pid, name: r.name, cpu: cpu, footprint: r.footprint,
                                            readBps: readBps, writeBps: writeBps))
            }
        }
        store(records, now)

        let byCPU = withCPU.sorted { $0.cpu != $1.cpu ? $0.cpu > $1.cpu : $0.pid < $1.pid }
        let byMemory = usages.sorted { $0.footprint != $1.footprint ? $0.footprint > $1.footprint : $0.pid < $1.pid }
        let byDisk = usages.sorted {
            let a = $0.readBps + $0.writeBps, b = $1.readBps + $1.writeBps
            return a != b ? a > b : $0.pid < $1.pid
        }
        return ProcessList(byCPU: Array(byCPU.prefix(limit)), byMemory: Array(byMemory.prefix(limit)),
                           byDisk: Array(byDisk.prefix(limit)))
    }

    private func store(_ records: [ProcessRecord], _ now: UInt64) {
        previous = Dictionary(records.map { ($0.pid, $0) }, uniquingKeysWith: { _, last in last })
        previousNow = now
    }
}
