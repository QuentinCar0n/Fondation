import Foundation

/// Counter delta that survives a wrap of a 32 or 64 bit counter.
public func wrappingDelta(old: UInt64, new: UInt64, width: Int) -> UInt64 {
    if new >= old { return new - old }
    if width == 32 { return (UInt64(UInt32.max) - old) + new + 1 }
    return (UInt64.max - old) &+ new &+ 1
}

public protocol NetworkReader {
    func counters() throws -> [InterfaceCounters]
    func primaryInterface() -> String?
    func localIP(for: String) -> String?
    /// First non link-local (fe80::/10) IPv6 address of the interface.
    func localIPv6(for: String) -> String?
    func wifi() -> WiFiInfo?
}

public final class NetworkSampler: Sampler {
    // Only touched on the engine queue.
    public typealias Value = NetworkSnapshot

    private static let wifiRefreshNanos: UInt64 = 10_000_000_000
    private static let virtualPrefixes = ["lo", "utun", "ipsec", "awdl", "llw", "bridge", "ap", "anpi", "gif", "stf", "XHC"]

    private let reader: NetworkReader
    private var baseline: [String: InterfaceCounters] = [:]
    private var lastNow: UInt64?
    private var wifiCache: WiFiInfo?
    private var wifiAt: UInt64?

    public init(reader: NetworkReader = LiveNetworkReader()) {
        self.reader = reader
    }

    /// Loopback, tunnels and other virtual links would double count real traffic.
    public static func countsInTotal(_ name: String) -> Bool {
        !virtualPrefixes.contains { name.hasPrefix($0) }
    }

    public func reset() {
        baseline = [:]
        lastNow = nil
    }

    public func sample(now: UInt64) throws -> NetworkSnapshot? {
        let current = try reader.counters()
        let previous = baseline
        let previousNow = lastNow
        baseline = Dictionary(current.map { ($0.name, $0) }, uniquingKeysWith: { _, last in last })
        lastNow = now

        guard let previousNow, now > previousNow else { return nil }
        let elapsed = Double(now - previousNow) / 1e9

        var rates: [InterfaceRate] = []
        var totalIn = 0.0, totalOut = 0.0
        for c in current {
            // A new interface has no baseline yet: no rate this round.
            guard let old = previous[c.name] else { continue }
            var inBps = 0.0, outBps = 0.0
            if c.isUp, old.isUp {
                inBps = Double(delta(old.inBytes, c.inBytes, c.width)) / elapsed
                outBps = Double(delta(old.outBytes, c.outBytes, c.width)) / elapsed
            }
            rates.append(InterfaceRate(name: c.name, inBps: inBps, outBps: outBps))
            if Self.countsInTotal(c.name) {
                totalIn += inBps
                totalOut += outBps
            }
        }

        let primary = reader.primaryInterface()
        return NetworkSnapshot(
            interfaces: rates, totalIn: totalIn, totalOut: totalOut, primary: primary,
            localIP: primary.flatMap { reader.localIP(for: $0) },
            localIPv6: primary.flatMap { reader.localIPv6(for: $0) }, wifi: currentWiFi(now: now))
    }

    /// 64 bit counters do not wrap in practice, so a drop means the interface was reset: rate 0.
    private func delta(_ old: UInt64, _ new: UInt64, _ width: Int) -> UInt64 {
        if width == 64 { return new >= old ? new - old : 0 }
        return wrappingDelta(old: old, new: new, width: width)
    }

    private func currentWiFi(now: UInt64) -> WiFiInfo? {
        if let wifiAt, now >= wifiAt, now - wifiAt < Self.wifiRefreshNanos { return wifiCache }
        wifiCache = reader.wifi()
        wifiAt = now
        return wifiCache
    }
}
