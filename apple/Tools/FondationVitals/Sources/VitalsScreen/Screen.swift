import Foundation
import VitalsCore

/// Builds the screen from the readings: five tabs, one section per measure. A measure that does not
/// exist removes its section, never shows a zero. Each value shows once per tab.
public enum VitalsScreen {
    private static let locale = Locale(identifier: "en_US")
    private static let period = "Last \(Readings.points) s"
    private static let load: [(String, Node.Tone)] = [("User", .primary), ("System", .secondary)]
    /// A process or volume name is cut here, so that no name can grow the answer.
    private static let nameLimit = 48
    /// Past this, a tab without any value says so instead of "Measuring".
    private static let measuringLimit: TimeInterval = 10

    public static func build(_ r: Readings) -> JSON {
        var tabs = [
            tab("cpu", "CPU", cpu(r), r), tab("memory", "Memory", memory(r), r),
            tab("disk", "Disk", disk(r), r), tab("network", "Network", network(r), r),
        ]
        // A Mac without battery and readable sensors has no such tab.
        let sensors = sensors(r)
        if !sensors.isEmpty { tabs.append(tab("sensors", "Sensors", sensors, r)) }
        return Node.tabs(tabs)
    }

    private static func tab(_ id: String, _ title: String, _ sections: [JSON], _ r: Readings) -> (id: String, title: String, child: JSON) {
        let empty = r.age < measuringLimit ? "Measuring" : "Not available on this Mac"
        return (id, title, sections.isEmpty ? Node.text(empty, style: "secondary") : Node.stack(sections))
    }

    // MARK: CPU

    private static func cpu(_ r: Readings) -> [JSON] {
        var out: [JSON] = []
        if let c = r.cpu {
            let totals = r.cpuHistory.map(\.total)
            out.append(Node.section("CPU", Format.percent(c.total), Node.bars(
                load, padded(r.cpuHistory.map { [$0.user, $0.system] }), max: 1, maxLabel: "100%", period: period,
                summary: "\(Format.percent(c.total)) now, \(Format.percent(totals.max() ?? c.total)) at most")))
            for level in Set(c.cores.map(\.level)).sorted() {
                let cores = c.cores.filter { $0.level == level }
                let name = c.levelNames.indices.contains(level) ? "\(c.levelNames[level]) cores" : "Cores"
                let mean = cores.reduce(0) { $0 + $1.user + $1.system } / Double(cores.count)
                let busiest = cores.map { $0.user + $0.system }.max() ?? 0
                out.append(Node.section(name, Format.percent(mean), Node.bars(
                    load.map { ("", $0.1) }, cores.map { [$0.user, $0.system] }, max: 1,
                    summary: "\(cores.count) cores, the busiest at \(Format.percent(busiest))")))
            }
        }
        if let list = r.processes?.byCPU.filter({ $0.cpu >= 0.001 }), !list.isEmpty {
            // Percent of one core, like Activity Monitor: it can pass 100%.
            out.append(Node.section("Top processes", nil, Node.meters(list.map {
                Node.Row(name($0.name), "\(String(format: "%.1f", locale: locale, $0.cpu * 100))%")
            })))
        }
        if let g = r.gpu {
            out.append(Node.section("GPU", Format.percent(g.utilization), Node.meters([Node.Row("Memory", memorySize(g.memoryInUse))])))
        }
        if let c = r.cpu {
            let l = c.load
            out.append(Node.section("System", nil, Node.meters([
                Node.Row("Load average", [l.one, l.five, l.fifteen].map { String(format: "%.2f", locale: locale, $0) }.joined(separator: "  ")),
                Node.Row("Uptime", Format.uptime(c.uptime)),
            ])))
        }
        return out
    }

    // MARK: Memory

    private static func memory(_ r: Readings) -> [JSON] {
        guard let m = r.memory, m.total > 0 else { return [] }
        let used = r.memoryHistory.map(\.usedFraction)
        let (word, tone): (String, Node.Tone) = switch m.pressure {
        case .normal: ("Normal", .primary)
        case .warning: ("High", .warning)
        case .critical: ("Critical", .critical)
        }
        var out = [
            Node.section("Memory used", memorySize(m.used), Node.bars(
                [("Used", tone)], padded(used.map { [$0] }), max: 1, maxLabel: memorySize(m.total), period: period,
                summary: "\(Format.percent(m.usedFraction)) now, \(Format.percent(used.max() ?? m.usedFraction)) at most")),
            Node.section("Breakdown", nil, Node.stack([
                Node.ring(m.usedFraction, label: "Memory used", value: Format.percent(m.usedFraction), tone: tone),
                Node.meters([Node.Row("Apps", memorySize(m.app)), Node.Row("Wired", memorySize(m.wired)),
                             Node.Row("Compressed", memorySize(m.compressed)), Node.Row("Cached files", memorySize(m.cached)),
                             Node.Row("Free", memorySize(m.free))]),
            ], horizontal: true)),
            Node.section("Pressure", word, Node.meters([Node.Row("Swap used", memorySize(m.swapUsed))])),
        ]
        if let list = r.processes?.byMemory, !list.isEmpty {
            out.append(Node.section("Top processes", nil, Node.meters(list.map { Node.Row(name($0.name), memorySize($0.footprint)) })))
        }
        return out
    }

    // MARK: Disk

    private static func disk(_ r: Readings) -> [JSON] {
        guard let d = r.disk else { return [] }
        var out: [JSON] = []
        func tone(_ v: VolumeUsage) -> Node.Tone { v.usedFraction >= 0.97 ? .critical : v.usedFraction >= 0.9 ? .warning : .primary }
        if let v = d.volumes.first, v.total > 0 {
            out.append(Node.section(name(v.name), "\(diskSize(v.available)) free", Node.stack([
                Node.ring(v.usedFraction, label: "Space used", value: Format.percent(v.usedFraction), tone: tone(v)),
                Node.meters([Node.Row("Used", diskSize(v.total - min(v.available, v.total))), Node.Row("Capacity", diskSize(v.total))]),
            ], horizontal: true)))
        }
        let others = d.volumes.dropFirst().filter { $0.total > 0 }.prefix(8)
        if !others.isEmpty {
            out.append(Node.section("Other volumes", nil, Node.meters(others.map {
                Node.Row(name($0.name), "\(diskSize($0.available)) free", $0.usedFraction, tone: tone($0))
            })))
        }
        if let last = r.diskHistory.last {
            out.append(traffic("Activity", r.diskHistory.map { ($0.readBps, $0.writeBps) }, ("Read", last.readBps), ("Write", last.writeBps)))
        }
        if let list = r.processes?.byDisk.filter({ $0.readBps + $0.writeBps >= 500 }), !list.isEmpty {
            out.append(Node.section("Top processes", nil, Node.meters(list.map { Node.Row(name($0.name), rate($0.readBps + $0.writeBps)) })))
        }
        return out
    }

    // MARK: Network

    private static func network(_ r: Readings) -> [JSON] {
        guard let n = r.network else { return [] }
        var out = [traffic("Traffic", r.networkHistory.map { ($0.totalIn, $0.totalOut) }, ("Download", n.totalIn), ("Upload", n.totalOut))]
        // One active interface only repeats the totals.
        let active = n.interfaces.filter { NetworkSampler.countsInTotal($0.name) && $0.inBps + $0.outBps > 0 }
            .sorted { $0.inBps + $0.outBps > $1.inBps + $1.outBps }
        if active.count > 1 {
            out.append(Node.section("Interfaces", nil, Node.meters(active.prefix(6).map {
                Node.Row(name(r.interfaceNames[$0.name] ?? $0.name), "\(rate($0.inBps)) in, \(rate($0.outBps)) out")
            })))
        }
        return out
    }

    /// Two rates over the last minute, scaled to the highest second.
    private static func traffic(_ title: String, _ history: [(Double, Double)], _ first: (String, Double), _ second: (String, Double)) -> JSON {
        let top = history.map { $0.0 + $0.1 }.max() ?? 0
        return Node.section(title, nil, Node.stack([
            Node.bars([(first.0, .primary), (second.0, .secondary)],
                      padded(history.map { top > 0 ? [$0.0 / top, $0.1 / top] : [0, 0] }), max: 1, maxLabel: rate(top), period: period,
                      summary: "\(first.0) \(rate(first.1)), \(second.0.lowercased()) \(rate(second.1)), \(rate(top)) at most"),
            Node.meters([Node.Row(first.0, rate(first.1)), Node.Row(second.0, rate(second.1))]),
        ]))
    }

    // MARK: Sensors

    private static func sensors(_ r: Readings) -> [JSON] {
        var out: [JSON] = []
        if let b = r.battery {
            let state = switch b.state {
            case .charging: "Charging"
            case .charged: "Charged"
            case .discharging: "On battery"
            case .onAC: "Plugged in"
            }
            let unplugged = b.state == .discharging
            var rows: [Node.Row] = []
            if let m = b.minutesLeft { rows.append(Node.Row(b.state == .charging ? "Full in" : "Time left", Format.duration(Double(m) * 60))) }
            if let h = b.health { rows.append(Node.Row("Health", Format.percent(h))) }
            if b.cycles > 0 { rows.append(Node.Row("Cycles", "\(b.cycles)")) }
            let ring = Node.ring(b.percent, label: "Charge", value: Format.percent(b.percent),
                                 tone: unplugged && b.percent <= 0.1 ? .critical : unplugged && b.percent <= 0.2 ? .warning : .primary)
            out.append(Node.section("Battery", state, rows.isEmpty ? ring : Node.stack([ring, Node.meters(rows)], horizontal: true)))
        }
        guard let s = r.sensors else { return out }
        let groups: [(SensorGroup, String)] = [(.cpu, "CPU"), (.gpu, "GPU"), (.soc, "Chip"), (.ssd, "SSD"), (.battery, "Battery"), (.ambient, "Ambient")]
        let temps = groups.compactMap { g, label in s.hottest(g).map { Node.Row(label, temperature($0, r.fahrenheit)) } }
        if !temps.isEmpty { out.append(Node.section("Temperatures", nil, Node.meters(temps))) }
        if !s.fans.isEmpty {
            out.append(Node.section("Fans", nil, Node.meters(s.fans.prefix(8).map { f in
                Node.Row(s.fans.count == 1 ? "Fan" : "Fan \(f.index + 1)", "\(whole(f.rpm)) rpm", f.max > 0 ? f.rpm / f.max : nil)
            })))
        }
        if !s.power.isEmpty {
            out.append(Node.section("Power", nil, Node.meters(s.power.prefix(4).map { Node.Row($0.name, "\(String(format: "%.1f", locale: locale, $0.watts)) W") })))
        }
        return out
    }

    // MARK: Values

    /// The history on the right of a full minute: a second without a measure is an empty bar, not a zero.
    private static func padded(_ bars: [[Double]]) -> [[Double]] {
        let last = bars.suffix(Readings.points)
        return Array(repeating: [], count: Readings.points - last.count) + last
    }

    private static func name(_ s: String) -> String { s.count > nameLimit ? s.prefix(nameLimit - 1) + "…" : s }
    private static func memorySize(_ v: UInt64) -> String { Format.bytes(v, locale: locale) }
    private static func rate(_ v: Double) -> String { Format.rate(v, unit: .bytes, locale: locale) }
    private static func whole(_ v: Double) -> Int { v.isFinite && abs(v) < 1e9 ? Int(v.rounded()) : 0 }
    private static func temperature(_ c: Double, _ fahrenheit: Bool) -> String {
        Format.temperature(c, unit: fahrenheit ? .fahrenheit : .celsius) + (fahrenheit ? "F" : "C")
    }

    /// Disk sizes in powers of 1000, like Finder.
    private static func diskSize(_ v: UInt64) -> String {
        Int64(clamping: v).formatted(.byteCount(style: .file, allowedUnits: [.mb, .gb, .tb], spellsOutZero: false).locale(locale))
    }
}
