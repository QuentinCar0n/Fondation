import Foundation

public enum ModuleStatus: Equatable, Sendable { case ok, stale, unsupported }

public struct CoreTicks: Sendable {
    public var user, system, idle, nice: UInt64
    public init(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64) {
        self.user = user
        self.system = system
        self.idle = idle
        self.nice = nice
    }
}

public struct CoreLoad: Sendable, Equatable {
    public var index: Int
    /// 0 = fastest level (sysctl perflevel index).
    public var level: Int
    public var user, system: Double
    public init(index: Int, level: Int, user: Double, system: Double) {
        self.index = index
        self.level = level
        self.user = user
        self.system = system
    }
}

public struct LoadAverage: Sendable, Equatable {
    public var one, five, fifteen: Double
    public init(one: Double, five: Double, fifteen: Double) {
        self.one = one
        self.five = five
        self.fifteen = fifteen
    }
}

public struct CPUSnapshot: Sendable, Equatable {
    public var user, system, idle: Double
    public var total: Double { user + system }
    public var cores: [CoreLoad]
    /// Index = level, e.g. ["Super", "Performance"]; empty on Intel.
    public var levelNames: [String]
    public var load: LoadAverage
    public var uptime: TimeInterval
    public init(user: Double, system: Double, idle: Double, cores: [CoreLoad],
                levelNames: [String] = [], load: LoadAverage, uptime: TimeInterval) {
        self.levelNames = levelNames
        self.user = user
        self.system = system
        self.idle = idle
        self.cores = cores
        self.load = load
        self.uptime = uptime
    }
}

/// Average clock of each CPU perf level and of the GPU over the last sample, from IOReport residencies.
public struct FrequencySnapshot: Sendable, Equatable, Encodable {
    /// MHz per perf level, index = level (fastest first, like `CPUSnapshot.levelNames`); nil for a level
    /// whose clusters were not read.
    public var cpuMHz: [Double?]
    /// nil while the GPU was off for the whole sample, or when unread.
    public var gpuMHz: Double?
    public init(cpuMHz: [Double?], gpuMHz: Double?) {
        self.cpuMHz = cpuMHz
        self.gpuMHz = gpuMHz
    }
}

public struct ProcessUsage: Sendable, Equatable, Identifiable {
    public var pid: Int32
    public var name: String
    /// Fraction of one core (1.0 = one full core, can exceed 1 for multithreaded processes).
    public var cpu: Double
    public var footprint: UInt64
    /// Disk bytes per second read and written since the previous sample.
    public var readBps: Double
    public var writeBps: Double
    public var id: Int32 { pid }
    public init(pid: Int32, name: String, cpu: Double, footprint: UInt64,
                readBps: Double = 0, writeBps: Double = 0) {
        self.pid = pid
        self.name = name
        self.cpu = cpu
        self.footprint = footprint
        self.readBps = readBps
        self.writeBps = writeBps
    }
}

public struct ProcessList: Sendable, Equatable {
    public var byCPU: [ProcessUsage]
    public var byMemory: [ProcessUsage]
    /// Sorted by read plus write rate, highest first.
    public var byDisk: [ProcessUsage]
    public init(byCPU: [ProcessUsage], byMemory: [ProcessUsage], byDisk: [ProcessUsage] = []) {
        self.byCPU = byCPU
        self.byMemory = byMemory
        self.byDisk = byDisk
    }
}

public enum MemoryPressure: Int, Sendable {
    case normal = 1, warning = 2, critical = 4
}

/// Raw VM figures in pages (except the byte fields), as read from the kernel.
public struct VMCounts: Sendable {
    public var pageSize, total, free, active, inactive, speculative, wired, compressor: UInt64
    public var internalPages, externalPages, purgeable: UInt64
    /// kern.memorystatus_vm_pressure_level (1, 2, 4).
    public var pressureLevel: Int
    public var swapUsed, swapTotal: UInt64
    /// Cumulative page ins and outs since boot, in pages.
    public var pageins, pageouts: UInt64
    public init(pageSize: UInt64, total: UInt64, free: UInt64, active: UInt64, inactive: UInt64,
                speculative: UInt64, wired: UInt64, compressor: UInt64, internalPages: UInt64,
                externalPages: UInt64, purgeable: UInt64, pressureLevel: Int,
                swapUsed: UInt64, swapTotal: UInt64, pageins: UInt64 = 0, pageouts: UInt64 = 0) {
        self.pageSize = pageSize
        self.total = total
        self.free = free
        self.active = active
        self.inactive = inactive
        self.speculative = speculative
        self.wired = wired
        self.compressor = compressor
        self.internalPages = internalPages
        self.externalPages = externalPages
        self.purgeable = purgeable
        self.pressureLevel = pressureLevel
        self.swapUsed = swapUsed
        self.swapTotal = swapTotal
        self.pageins = pageins
        self.pageouts = pageouts
    }
}

/// Activity Monitor style breakdown, all in bytes.
public struct MemorySnapshot: Sendable, Equatable {
    public var total, app, wired, compressed, cached, free: UInt64
    public var used: UInt64 { app + wired + compressed }
    public var usedFraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
    public var pressure: MemoryPressure
    public var swapUsed, swapTotal: UInt64
    /// Page ins and outs in bytes since boot.
    public var pageIns, pageOuts: UInt64
    public init(total: UInt64, app: UInt64, wired: UInt64, compressed: UInt64, cached: UInt64,
                free: UInt64, pressure: MemoryPressure, swapUsed: UInt64, swapTotal: UInt64,
                pageIns: UInt64 = 0, pageOuts: UInt64 = 0) {
        self.total = total
        self.app = app
        self.wired = wired
        self.compressed = compressed
        self.cached = cached
        self.free = free
        self.pressure = pressure
        self.swapUsed = swapUsed
        self.swapTotal = swapTotal
        self.pageIns = pageIns
        self.pageOuts = pageOuts
    }
}

public struct InterfaceCounters: Sendable {
    public var name: String
    public var inBytes, outBytes: UInt64
    /// Counter width in bits: 32 or 64.
    public var width: Int
    public var isUp: Bool
    public init(name: String, inBytes: UInt64, outBytes: UInt64, width: Int = 64, isUp: Bool = true) {
        self.name = name
        self.inBytes = inBytes
        self.outBytes = outBytes
        self.width = width
        self.isUp = isUp
    }
}

public struct InterfaceRate: Sendable, Equatable {
    public var name: String
    public var inBps, outBps: Double
    public init(name: String, inBps: Double, outBps: Double) {
        self.name = name
        self.inBps = inBps
        self.outBps = outBps
    }
}

/// Wi-Fi frequency band of the current channel.
public enum WiFiBand: String, Sendable, Equatable {
    case ghz2_4 = "2.4 GHz", ghz5 = "5 GHz", ghz6 = "6 GHz"

    /// From `CWChannelBand`'s raw value (1 = 2.4, 2 = 5, 3 = 6 GHz); nil for unknown.
    public init?(channelBand raw: Int) {
        switch raw {
        case 1: self = .ghz2_4
        case 2: self = .ghz5
        case 3: self = .ghz6
        default: return nil
        }
    }
}

public struct WiFiInfo: Sendable, Equatable {
    public var ssid: String?
    public var rssi: Int
    /// Channel number (149); nil when CoreWLAN has none.
    public var channel: Int?
    public var band: WiFiBand?
    /// Channel width in MHz (20, 40, 80, 160).
    public var channelWidthMHz: Int?
    /// Current transmit rate in Mbps; nil when the interface reports 0.
    public var txRateMbps: Double?
    /// Noise floor in dBm; nil when the interface reports 0.
    public var noise: Int?
    /// "802.11ax" and so on; nil when not associated or unknown.
    public var phyMode: String?
    public init(ssid: String?, rssi: Int, channel: Int? = nil, band: WiFiBand? = nil, channelWidthMHz: Int? = nil,
                txRateMbps: Double? = nil, noise: Int? = nil, phyMode: String? = nil) {
        self.ssid = ssid
        self.rssi = rssi
        self.channel = channel
        self.band = band
        self.channelWidthMHz = channelWidthMHz
        self.txRateMbps = txRateMbps
        self.noise = noise
        self.phyMode = phyMode
    }

    /// Signal to noise ratio in dB (RSSI minus noise); nil without a noise reading.
    public var snr: Int? { noise.map { rssi - $0 } }

    /// MHz of a `CWChannelWidth` raw value (1 = 20, 2 = 40, 3 = 80, 4 = 160); nil for unknown.
    public static func widthMHz(channelWidth raw: Int) -> Int? {
        switch raw {
        case 1: 20
        case 2: 40
        case 3: 80
        case 4: 160
        default: nil
        }
    }

    /// IEEE name of a `CWPHYMode` raw value (1 = 11a ... 6 = 11ax, 7 = 11be); nil for none or unknown.
    public static func phyName(_ raw: Int) -> String? {
        switch raw {
        case 1: "802.11a"
        case 2: "802.11b"
        case 3: "802.11g"
        case 4: "802.11n"
        case 5: "802.11ac"
        case 6: "802.11ax"
        case 7: "802.11be"
        default: nil
        }
    }
}

public struct NetworkSnapshot: Sendable, Equatable {
    public var interfaces: [InterfaceRate]
    public var totalIn, totalOut: Double
    public var primary: String?
    public var localIP: String?
    /// Global (not link-local) IPv6 address of the primary interface.
    public var localIPv6: String?
    public var wifi: WiFiInfo?
    public init(interfaces: [InterfaceRate], totalIn: Double, totalOut: Double, primary: String?,
                localIP: String?, localIPv6: String? = nil, wifi: WiFiInfo?) {
        self.localIPv6 = localIPv6
        self.interfaces = interfaces
        self.totalIn = totalIn
        self.totalOut = totalOut
        self.primary = primary
        self.localIP = localIP
        self.wifi = wifi
    }
}

public struct VolumeUsage: Sendable, Equatable {
    public var name: String
    public var path: String
    public var total, available: UInt64
    /// (total - available) / total, 0 when total is 0.
    public var usedFraction: Double
    public init(name: String, path: String, total: UInt64, available: UInt64) {
        self.name = name
        self.path = path
        self.total = total
        self.available = available
        self.usedFraction = total > 0 ? Double(total &- min(available, total)) / Double(total) : 0
    }
}

public struct DiskSnapshot: Sendable, Equatable {
    public var volumes: [VolumeUsage]
    public var readBps, writeBps: Double
    /// Read and write operations per second; nil when the drivers do not count them.
    public var readOps, writeOps: Double?
    /// The internal SSD's SMART health, read at most once an hour; nil when unreadable.
    public var health: SSDHealth?
    public init(volumes: [VolumeUsage], readBps: Double, writeBps: Double, readOps: Double? = nil,
                writeOps: Double? = nil, health: SSDHealth? = nil) {
        self.volumes = volumes
        self.readBps = readBps
        self.writeBps = writeBps
        self.readOps = readOps
        self.writeOps = writeOps
        self.health = health
    }

    /// Read plus write operations per second; nil when unread.
    public var totalOps: Double? {
        guard readOps != nil || writeOps != nil else { return nil }
        return (readOps ?? 0) + (writeOps ?? 0)
    }
}

public enum PowerState: String, Sendable { case charging, charged, discharging, onAC }

/// A connected accessory's battery (AirPods, Magic Mouse, Keyboard, Trackpad, a game controller).
public struct AccessoryBattery: Sendable, Equatable {
    public var name: String
    /// 0...1.
    public var percent: Double
    /// nil when the device does not say.
    public var charging: Bool?
    public init(name: String, percent: Double, charging: Bool? = nil) {
        self.name = name
        self.percent = percent
        self.charging = charging
    }
}

public struct BatterySnapshot: Sendable, Equatable {
    /// 0...1.
    public var percent: Double
    public var state: PowerState
    public var minutesLeft: Int?
    public var cycles: Int
    /// Nominal (or raw max) capacity over design capacity; nil when the registry has neither.
    public var health: Double?
    /// nil when the registry has no Temperature key.
    public var temperatureC: Double?
    /// Watts the adapter offers (AdapterDetails "Watts"); nil while unplugged.
    public var adapterWatts: Int?
    /// The adapter's name ("96W USB-C Power Adapter"), else its description; nil while unplugged.
    public var adapterName: String?
    /// Battery power in watts, voltage times signed amperage: positive while charging, negative while
    /// discharging; nil when the registry lacks either figure.
    public var powerWatts: Double?
    /// Connected accessories with a battery, read at most once a minute; nil when never read.
    public var accessories: [AccessoryBattery]?
    /// Capacity when new, in mAh (`DesignCapacity`); nil when the registry lacks it.
    public var designCapacity: Int?
    /// What a full charge holds today, in mAh: `NominalChargeCapacity`, else `AppleRawMaxCapacity`.
    public var fullChargeCapacity: Int?
    /// Cycles the battery is rated for (`DesignCycleCount9C`, 1000 on recent Macs); nil when unknown.
    public var designCycles: Int?
    /// The battery reports a permanent failure (`PermanentFailureStatus` non-zero).
    public var permanentFailure = false
    public init(percent: Double, state: PowerState, minutesLeft: Int?, cycles: Int, health: Double?,
                temperatureC: Double?, adapterWatts: Int?, adapterName: String? = nil, powerWatts: Double? = nil,
                accessories: [AccessoryBattery]? = nil) {
        self.accessories = accessories
        self.percent = percent
        self.state = state
        self.minutesLeft = minutesLeft
        self.cycles = cycles
        self.health = health
        self.temperatureC = temperatureC
        self.adapterWatts = adapterWatts
        self.adapterName = adapterName
        self.powerWatts = powerWatts
    }
}

public struct GPUSnapshot: Sendable, Equatable {
    /// 0...1, the busiest device.
    public var utilization: Double
    /// Bytes of system memory in use, summed over devices.
    public var memoryInUse: UInt64
    public init(utilization: Double, memoryInUse: UInt64) {
        self.utilization = utilization
        self.memoryInUse = memoryInUse
    }
}

public enum SensorGroup: String, Codable, CaseIterable, Sendable {
    case cpu, gpu, soc, battery, ssd, ambient
}

public struct TempReading: Sendable, Equatable {
    /// SMC four-char key (e.g. "Tp01") or HID product name.
    public var key: String
    public var name: String
    public var group: SensorGroup
    public var celsius: Double
    public init(key: String, name: String, group: SensorGroup, celsius: Double) {
        self.key = key
        self.name = name
        self.group = group
        self.celsius = celsius
    }
}

public struct FanReading: Sendable, Equatable {
    public var index: Int
    public var rpm, min, max: Double
    public init(index: Int, rpm: Double, min: Double, max: Double) {
        self.index = index
        self.rpm = rpm
        self.min = min
        self.max = max
    }
}

/// A power rail in watts, from the SMC (System, CPU, GPU).
public struct PowerReading: Sendable, Equatable {
    public var name: String
    public var watts: Double
    public init(name: String, watts: Double) {
        self.name = name
        self.watts = watts
    }
}

/// macOS thermal pressure (`ProcessInfo.thermalState`): how hard the system throttles to cool down.
public enum ThermalState: String, CaseIterable, Sendable {
    case nominal, fair, serious, critical

    /// nil for a state newer than this build knows.
    public init?(_ s: ProcessInfo.ThermalState) {
        switch s {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: return nil
        }
    }
}

public struct SensorsSnapshot: Sendable, Equatable {
    public var temps: [TempReading]
    public var fans: [FanReading]
    public var power: [PowerReading]
    /// nil when the reader has none (fakes, an unknown state).
    public var thermal: ThermalState?
    public init(temps: [TempReading], fans: [FanReading], power: [PowerReading] = [], thermal: ThermalState? = nil) {
        self.temps = temps
        self.fans = fans
        self.power = power
        self.thermal = thermal
    }

    /// Hottest reading in `g`, or over all groups when `g` is nil.
    public func hottest(_ g: SensorGroup?) -> Double? {
        temps.lazy.filter { g == nil || $0.group == g }.map(\.celsius).max()
    }

    public func average(_ g: SensorGroup) -> Double? {
        let values = temps.filter { $0.group == g }.map(\.celsius)
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }
}

// MARK: - Encodable, for `Vitals --dump-json`
// Synthesised conformances must sit in the file that declares the type.

extension CoreLoad: Encodable {}
extension LoadAverage: Encodable {}
extension CPUSnapshot: Encodable {}
extension ProcessUsage: Encodable {}
extension ProcessList: Encodable {}
extension MemoryPressure: Encodable {}
extension MemorySnapshot: Encodable {}
extension InterfaceRate: Encodable {}
extension WiFiBand: Encodable {}
extension WiFiInfo: Encodable {}
extension NetworkSnapshot: Encodable {}
extension VolumeUsage: Encodable {}
extension DiskSnapshot: Encodable {}
extension PowerState: Encodable {}
extension AccessoryBattery: Encodable {}
extension BatterySnapshot: Encodable {}
extension GPUSnapshot: Encodable {}
extension TempReading: Encodable {}
extension FanReading: Encodable {}
extension PowerReading: Encodable {}
extension ThermalState: Encodable {}
extension SensorsSnapshot: Encodable {}

// MARK: - History compaction (Task 14 perf gate)

/// A snapshot as kept in history: only what graphs read. The full snapshot stays in `latest`.
/// Per-core, per-interface and per-key lists cost about 6 KB a second with every module on, which
/// over an hour of history (3,600 points) would take the footprint past its 60 MB budget.
protocol HistoryCompactable {
    var forHistory: Self { get }
}

enum HistoryCompaction {
    static func compact<T>(_ v: T) -> T {
        guard let c = v as? any HistoryCompactable, let out = c.forHistory as? T else { return v }
        return out
    }
}

extension CPUSnapshot: HistoryCompactable {
    /// Graphs read user and system.
    var forHistory: CPUSnapshot {
        CPUSnapshot(user: user, system: system, idle: idle, cores: [], load: load, uptime: uptime)
    }
}

extension NetworkSnapshot: HistoryCompactable {
    /// Graphs read the totals.
    var forHistory: NetworkSnapshot {
        NetworkSnapshot(interfaces: [], totalIn: totalIn, totalOut: totalOut, primary: nil, localIP: nil, wifi: nil)
    }
}

extension DiskSnapshot: HistoryCompactable {
    /// Graphs read the rates (bytes and operations) and the first (boot) volume's used fraction.
    var forHistory: DiskSnapshot {
        DiskSnapshot(volumes: Array(volumes.prefix(1)), readBps: readBps, writeBps: writeBps, readOps: readOps,
                     writeOps: writeOps)
    }
}

extension BatterySnapshot: HistoryCompactable {
    /// Graphs read the charge level and state; names and accessories stay in `latest`.
    var forHistory: BatterySnapshot {
        var out = self
        out.adapterName = nil
        out.accessories = nil
        return out
    }
}

extension SensorsSnapshot: HistoryCompactable {
    /// Graphs read the hottest reading overall and per group, and the fastest fan.
    var forHistory: SensorsSnapshot {
        var hottest: [SensorGroup: TempReading] = [:]
        for t in temps where t.celsius > (hottest[t.group]?.celsius ?? -.infinity) { hottest[t.group] = t }
        return SensorsSnapshot(temps: SensorGroup.allCases.compactMap { hottest[$0] }, fans: fans, power: power,
                               thermal: thermal)
    }
}
