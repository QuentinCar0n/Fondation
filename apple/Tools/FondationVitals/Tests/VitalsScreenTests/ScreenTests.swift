import Foundation
import Testing
import VitalsCore
@testable import VitalsScreen

struct ScreenTests {
    static func readings(cores: Int = 12, points: Int = 60, process: String = "Xcode") -> Readings {
        var r = Readings()
        let load = LoadAverage(one: 2.1, five: 1.8, fifteen: 1.6)
        let list = (0..<cores).map { CoreLoad(index: $0, level: $0 % 2, user: 0.123456, system: 0.0456789) }
        r.cpu = CPUSnapshot(user: 0.1, system: 0.02, idle: 0.88, cores: list, levelNames: ["Performance", "Efficiency"], load: load, uptime: 90_000)
        r.cpuHistory = (0..<points).map { CPUSnapshot(user: Double($0) / 100, system: 0.0456789, idle: 0, cores: [], load: load, uptime: 0) }
        let p = (0..<5).map { ProcessUsage(pid: Int32($0), name: process, cpu: 1.254, footprint: 3 << 30, readBps: 2e6, writeBps: 1e6) }
        r.processes = ProcessList(byCPU: p, byMemory: p, byDisk: p)
        r.gpu = GPUSnapshot(utilization: 0.4, memoryInUse: 2 << 30)
        let m = MemorySnapshot(total: 64 << 30, app: 20 << 30, wired: 5 << 30, compressed: 7 << 30, cached: 10 << 30, free: 22 << 30,
                               pressure: .normal, swapUsed: 1 << 30, swapTotal: 2 << 30)
        r.memory = m
        r.memoryHistory = Array(repeating: m, count: points)
        let d = DiskSnapshot(volumes: [VolumeUsage(name: "Macintosh HD", path: "/", total: 1_000_000_000_000, available: 60_000_000_000),
                                       VolumeUsage(name: process, path: "/Volumes/a", total: 2_000_000_000, available: 1_000_000_000)],
                             readBps: 3_456_789, writeBps: 1_234_567)
        r.disk = d
        r.diskHistory = Array(repeating: d, count: points)
        let n = NetworkSnapshot(interfaces: [InterfaceRate(name: "en0", inBps: 1e6, outBps: 2e5), InterfaceRate(name: "en7", inBps: 1e3, outBps: 1e3),
                                             InterfaceRate(name: "utun4", inBps: 9e9, outBps: 1), InterfaceRate(name: "en9", inBps: 0, outBps: 0)],
                                totalIn: 1.001e6, totalOut: 2.01e5, primary: nil, localIP: nil, wifi: nil)
        r.network = n
        r.networkHistory = Array(repeating: n, count: points)
        r.interfaceNames = ["en0": "Wi-Fi"]
        r.battery = BatterySnapshot(percent: 0.08, state: .discharging, minutesLeft: 42, cycles: 120, health: 0.91, temperatureC: 30, adapterWatts: nil)
        r.sensors = SensorsSnapshot(temps: [TempReading(key: "Tp01", name: "CPU", group: .cpu, celsius: 61.4), TempReading(key: "Tp02", name: "CPU", group: .cpu, celsius: 70)],
                                    fans: [FanReading(index: 0, rpm: 0, min: 1200, max: 6000), FanReading(index: 1, rpm: 3000, min: 1200, max: 6000)],
                                    power: [PowerReading(name: "System", watts: 12.34)])
        r.age = 60
        return r
    }

    private func tabs(_ j: JSON) -> [String] { (j["items"]?.items ?? []).compactMap { $0["id"]?.text } }
    private func child(_ j: JSON, _ id: String) -> JSON? { j["items"]?.items.first { $0["id"]?.text == id }?["child"] }
    private func section(_ j: JSON, _ tab: String, _ title: String) -> JSON? {
        child(j, tab)?["children"]?.items.first { $0["title"]?.text == title }
    }
    private func sections(_ j: JSON, _ tab: String) -> [String] { child(j, tab)?["children"]?.items.compactMap { $0["title"]?.text } ?? [] }
    /// Label and value of every row under a node.
    private func rows(_ j: JSON?) -> [String] {
        guard let j else { return [] }
        if j["type"]?.text == "meter_list" { return j["rows"]!.items.map { "\($0["label"]!.text!)=\($0["value"]!.text!)" } }
        return (j["children"]?.items ?? []).flatMap(rows) + rows(j["child"])
    }

    @Test func completeMacHasEveryTabAndSection() {
        let j = VitalsScreen.build(Self.readings())
        #expect(tabs(j) == ["cpu", "memory", "disk", "network", "sensors"])
        #expect(sections(j, "cpu") == ["CPU", "Performance cores", "Efficiency cores", "Top processes", "GPU", "System"])
        #expect(sections(j, "memory") == ["Memory used", "Breakdown", "Pressure", "Top processes"])
        #expect(sections(j, "disk") == ["Macintosh HD", "Other volumes", "Activity", "Top processes"])
        #expect(sections(j, "network") == ["Traffic", "Interfaces"])
        #expect(sections(j, "sensors") == ["Battery", "Temperatures", "Fans", "Power"])
        #expect(section(j, "cpu", "CPU")?["trailing"]?.text == "12%")
        #expect(rows(section(j, "cpu", "Top processes")).first == "Xcode=125.4%")
        #expect(rows(section(j, "cpu", "System")) == ["Load average=2.10  1.80  1.60", "Uptime=1 day, 1 hour"])
        #expect(section(j, "memory", "Memory used")?["trailing"]?.text == "32 GB")
        #expect(section(j, "disk", "Macintosh HD")?["trailing"]?.text == "60 GB free")
        #expect(rows(section(j, "disk", "Macintosh HD")) == ["Used=940 GB", "Capacity=1 TB"])
        #expect(rows(section(j, "disk", "Activity")) == ["Read=3.5 MB/s", "Write=1.2 MB/s"])
        // Tunnels and idle links are left out; a link without a readable name keeps its own.
        #expect(rows(section(j, "network", "Interfaces")) == ["Wi-Fi=1.0 MB/s in, 200 KB/s out", "en7=1.0 KB/s in, 1.0 KB/s out"])
        #expect(rows(section(j, "sensors", "Battery")) == ["Time left=42m", "Health=91%", "Cycles=120"])
        #expect(rows(section(j, "sensors", "Temperatures")) == ["CPU=70°C"])
        // A stopped fan is a real reading.
        #expect(rows(section(j, "sensors", "Fans")) == ["Fan 1=0 rpm", "Fan 2=3000 rpm"])
        #expect(rows(section(j, "sensors", "Power")) == ["System=12.3 W"])
    }

    @Test func fahrenheitFollowsTheMac() {
        var r = Self.readings()
        r.fahrenheit = true
        #expect(rows(section(VitalsScreen.build(r), "sensors", "Temperatures")) == ["CPU=158°F"])
    }

    @Test func macWithoutBatteryAndSensorsHasNoSensorsTab() {
        var r = Self.readings()
        r.battery = nil
        #expect(sections(VitalsScreen.build(r), "sensors") == ["Temperatures", "Fans", "Power"])
        r.sensors = SensorsSnapshot(temps: [], fans: [])
        #expect(tabs(VitalsScreen.build(r)) == ["cpu", "memory", "disk", "network"])
        r.sensors = nil
        #expect(tabs(VitalsScreen.build(r)) == ["cpu", "memory", "disk", "network"])
    }

    @Test func firstReadingShowsNoValue() {
        var r = Readings()
        var line = VitalsScreen.build(r).line
        #expect(line.contains("Measuring") && !line.contains("%") && !line.contains("\"0"))
        r.age = 30
        line = VitalsScreen.build(r).line
        #expect(line.contains("Not available on this Mac") && !line.contains("Measuring"))
        // The volumes are known before the rates: no activity section yet.
        r.disk = Self.readings().disk
        #expect(sections(VitalsScreen.build(r), "disk") == ["Macintosh HD", "Other volumes"])
    }

    @Test func missingSecondsAreEmptyBars() {
        let j = VitalsScreen.build(Self.readings(points: 2))
        let bars = section(j, "cpu", "CPU")?["child"]?["bars"]?.items ?? []
        #expect(bars.count == 60)
        #expect(bars[57] == .array([]) && bars[58] == .array([.number(0), .number(0.0456789)]))
        // An idle minute is not a division by zero.
        var r = Self.readings()
        r.networkHistory = r.networkHistory.map { _ in NetworkSnapshot(interfaces: [], totalIn: 0, totalOut: 0, primary: nil, localIP: nil, wifi: nil) }
        #expect(!VitalsScreen.build(r).line.contains("null"))
    }

    @Test func answerStaysUnderTheBudget() throws {
        let long = String(repeating: "\"é🧠\\", count: 50)
        let line = VitalsScreen.build(Self.readings(cores: 64, process: long)).line
        #expect(line.utf8.count < 16 * 1024, "\(line.utf8.count) bytes")
        #expect(!line.contains("\n"))
        let back = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        #expect(back?["type"] as? String == "tabs")
    }

    @Test func namesSurviveTheTrip() throws {
        let name = "My \"App\" 🧠 \\ é"
        let line = VitalsScreen.build(Self.readings(process: name)).line
        struct Row: Decodable { let label: String }
        #expect(rows(section(VitalsScreen.build(Self.readings(process: name)), "cpu", "Top processes")).first == "\(name)=125.4%")
        let back = String(decoding: try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: Data(line.utf8))), as: UTF8.self)
        #expect(back.contains("🧠"))
    }
}
