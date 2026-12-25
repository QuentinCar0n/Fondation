import Foundation

public protocol CPUReader {
    /// Cumulative ticks per logical CPU, in kernel order.
    func ticks() throws -> [CoreTicks]
    /// Perf levels, fastest first (sysctl perflevel0 first); empty on Intel. The slowest level
    /// occupies the lowest logical CPU indices.
    var levels: [(name: String, count: Int)] { get }
    func loadAverage() -> LoadAverage
    func bootTime() -> Date
}

public final class CPUSampler: Sampler {
    // @unchecked Sendable is not needed: the class is only touched on the engine queue.
    public typealias Value = CPUSnapshot

    private let reader: CPUReader
    private let now: () -> Date
    private var previous: [CoreTicks]?

    public init(reader: CPUReader = LiveCPUReader(), now: @escaping () -> Date = Date.init) {
        self.reader = reader
        self.now = now
    }

    public func reset() { previous = nil }

    public func sample(now _: UInt64) throws -> CPUSnapshot? {
        let current = try reader.ticks()
        defer { previous = current }
        guard let prev = previous, prev.count == current.count, !current.isEmpty else { return nil }

        let levels = reader.levels
        let levelOf = Self.levelAssignment(levels: levels.map(\.count), cores: current.count)
        var sumUser = 0.0, sumSystem = 0.0, sumTotal = 0.0
        var cores: [CoreLoad] = []
        cores.reserveCapacity(current.count)
        for (i, (p, c)) in zip(prev, current).enumerated() {
            let user = Double(delta(c.user, p.user) + delta(c.nice, p.nice))
            let system = Double(delta(c.system, p.system))
            let idle = Double(delta(c.idle, p.idle))
            let total = user + system + idle
            sumUser += user
            sumSystem += system
            sumTotal += total
            cores.append(CoreLoad(
                index: i,
                level: levelOf[i],
                user: total > 0 ? user / total : 0,
                system: total > 0 ? system / total : 0))
        }
        let u = sumTotal > 0 ? sumUser / sumTotal : 0
        let s = sumTotal > 0 ? sumSystem / sumTotal : 0
        let idle = sumTotal > 0 ? 1 - u - s : 1
        return CPUSnapshot(
            user: u, system: s, idle: max(idle, 0), cores: cores,
            levelNames: levels.map(\.name),
            load: reader.loadAverage(),
            uptime: max(now().timeIntervalSince(reader.bootTime()), 0))
    }

    /// Walks levels from the slowest to the fastest, giving consecutive indices from 0.
    /// Counts that do not sum to the core count put every core on level 0.
    static func levelAssignment(levels counts: [Int], cores: Int) -> [Int] {
        guard counts.reduce(0, +) == cores, counts.allSatisfy({ $0 >= 0 }) else {
            return [Int](repeating: 0, count: cores)
        }
        var out: [Int] = []
        out.reserveCapacity(cores)
        for level in counts.indices.reversed() {
            out.append(contentsOf: repeatElement(level, count: counts[level]))
        }
        return out
    }

    /// Counters only grow; a smaller value (wrap or glitch) counts as no progress.
    private func delta(_ current: UInt64, _ previous: UInt64) -> UInt64 {
        current >= previous ? current - previous : 0
    }
}
