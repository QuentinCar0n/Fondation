import Foundation

public protocol BatteryReader {
    /// The AppleSmartBattery registry properties; nil = no battery.
    func registry() -> [String: Any]?
    /// Registry entries of accessories that report a battery (`BatteryPercent`), raw. Default: none.
    func accessoryEntries() -> [[String: Any]]
}

public extension BatteryReader {
    func accessoryEntries() -> [[String: Any]] { [] }
}

public final class BatterySampler: Sampler {
    // Only touched on the engine queue.
    public typealias Value = BatterySnapshot

    private let reader: BatteryReader
    /// The last accessory read and when (engine clock): a registry walk, so at most once per `accessoryInterval`.
    private var accessoryCache: (at: UInt64, value: [AccessoryBattery])?
    public static let accessoryInterval: UInt64 = 60_000_000_000

    /// Minutes from the power-source API (IOPS "Time to Empty" / "Time to Full Charge"), added to
    /// the registry dictionary by the live reader: the figure pmset and the macOS battery menu show.
    public static let timeToEmptyKey = "VitalsPSTimeToEmpty"
    public static let timeToFullKey = "VitalsPSTimeToFull"

    public init(reader: BatteryReader = LiveBatteryReader()) {
        self.reader = reader
    }

    public func reset() {}

    public func sample(now: UInt64) throws -> BatterySnapshot? {
        guard let raw = reader.registry() else { throw SamplerError.unsupported }
        // Apple silicon keeps capacities in the nested BatteryData dictionary; top-level keys win.
        var d = raw["BatteryData"] as? [String: Any] ?? [:]
        for (k, v) in raw where k != "BatteryData" { d[k] = v }

        let current = Self.number(d["CurrentCapacity"]) ?? 0
        let max = Self.number(d["MaxCapacity"])
        let percent = Self.clamp01((max ?? 0) > 0 ? current / max! : current / 100)

        let external = Self.bool(d["ExternalConnected"])
        let state: PowerState
        if Self.bool(d["FullyCharged"]) && external { state = .charged }
        else if Self.bool(d["IsCharging"]) { state = .charging }
        else if external { state = .onAC }
        else { state = .discharging }

        var minutes: Int?
        if d[Self.timeToEmptyKey] != nil || d[Self.timeToFullKey] != nil {
            // Power-source estimate: to empty while discharging, to full while charging, none on
            // AC; 0 or -1 = still computing.
            let t: Double? = switch state {
            case .discharging: Self.number(d[Self.timeToEmptyKey])
            case .charging: Self.number(d[Self.timeToFullKey])
            case .charged, .onAC: nil
            }
            if let t, t > 0, t < 65535 { minutes = Int(t) }
        } else if let t = Self.number(d["TimeRemaining"]), t >= 0, t < 65535 {
            minutes = Int(t)
        }

        let design = Self.number(d["DesignCapacity"])
        var health: Double?
        if let design, design > 0 {
            if let nominal = Self.number(d["NominalChargeCapacity"]) { health = nominal / design }
            else if let rawMax = Self.number(d["AppleRawMaxCapacity"]) { health = rawMax / design }
        }

        let temp = Self.number(d["Temperature"]).map { $0 / 100 }
        let adapter = external ? Self.adapter(d) : nil

        var snapshot = BatterySnapshot(
            percent: percent, state: state, minutesLeft: minutes,
            cycles: Int(Self.number(d["CycleCount"]) ?? 0), health: health,
            temperatureC: temp, adapterWatts: adapter?.watts, adapterName: adapter?.name,
            powerWatts: Self.powerWatts(d), accessories: accessories(now: now))
        snapshot.designCapacity = Self.mAh(design)
        snapshot.fullChargeCapacity = Self.mAh(Self.number(d["NominalChargeCapacity"]) ?? Self.number(d["AppleRawMaxCapacity"]))
        snapshot.designCycles = Self.number(d["DesignCycleCount9C"]).flatMap { $0 > 0 && $0 < 100_000 ? Int($0) : nil }
        snapshot.permanentFailure = (Self.number(d["PermanentFailureStatus"]) ?? 0) != 0
        return snapshot
    }

    /// A capacity in mAh, nil when missing or out of range (no Mac battery passes 30 Ah).
    static func mAh(_ v: Double?) -> Int? {
        guard let v, v.isFinite, v > 0, v < 30_000 else { return nil }
        return Int(v.rounded())
    }

    /// The cached accessories while younger than a minute, else a fresh read.
    private func accessories(now: UInt64) -> [AccessoryBattery] {
        if let c = accessoryCache, now >= c.at, now - c.at < Self.accessoryInterval { return c.value }
        let value = Self.accessories(from: reader.accessoryEntries())
        accessoryCache = (now, value)
        return value
    }

    /// Accessories from raw registry entries: name from `Product`, level from `BatteryPercent` (0 to 100), charging
    /// from `BatteryStatusFlags` (bit 1, value 2) or a boolean `IsCharging`. An entry without a name or with a level
    /// outside 0...100 is skipped. One device often shows up under several services: entries sharing a
    /// `SerialNumber` or `DeviceAddress` (else a name) are kept once, the first with a charging flag winning.
    /// Sorted by name.
    public static func accessories(from entries: [[String: Any]]) -> [AccessoryBattery] {
        var out: [(key: String, value: AccessoryBattery)] = []
        for e in entries {
            guard let name = (e["Product"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  let level = number(e["BatteryPercent"]), level.isFinite, level >= 0, level <= 100 else { continue }
            var charging: Bool?
            if let flags = number(e["BatteryStatusFlags"]), flags.isFinite, flags >= 0 {
                charging = Int(flags) & 2 != 0
            } else if e["IsCharging"] != nil {
                charging = bool(e["IsCharging"])
            }
            let id = [e["SerialNumber"], e["DeviceAddress"]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty }
            let key = id.map { "id:\($0)" } ?? "name:\(name)"
            let device = AccessoryBattery(name: name, percent: level / 100, charging: charging)
            if let i = out.firstIndex(where: { $0.key == key }) {
                if out[i].value.charging == nil, charging != nil { out[i].value = device }
                continue
            }
            out.append((key, device))
        }
        return out.map(\.value).sorted { ($0.name.lowercased(), $0.percent) < ($1.name.lowercased(), $1.percent) }
    }

    /// Volts times amps: `Voltage` (else `AppleRawBatteryVoltage`) in mV, `InstantAmperage` (else `Amperage`) in
    /// signed mA. nil when either is missing or out of range (a battery pack never passes 30 A or 30 V).
    static func powerWatts(_ d: [String: Any]) -> Double? {
        guard let mV = number(d["Voltage"]) ?? number(d["AppleRawBatteryVoltage"]), mV > 0, mV < 30_000,
              let mA = signedMilliamps(d["InstantAmperage"]) ?? signedMilliamps(d["Amperage"]) else { return nil }
        return mV * Double(mA) / 1e6
    }

    /// A signed amperage. The registry may hand a negative value over as its unsigned 64-bit (or 32-bit) wrap,
    /// e.g. 18446744073709550616 for -1000: those convert back by bit pattern. nil past +-30 A or for a non-number.
    static func signedMilliamps(_ v: Any?) -> Int? {
        let raw: Int64?
        switch v {
        case let n as NSNumber:
            // "Q": an unsigned 64-bit CFNumber; anything else reads signed.
            if String(cString: n.objCType) == "Q" { raw = Int64(bitPattern: n.uint64Value) }
            else if n.doubleValue >= 0x1p63 { raw = Int64(bitPattern: UInt64(n.doubleValue)) }
            else { raw = n.int64Value }
        case let u as UInt64: raw = Int64(bitPattern: u)
        case let i as Int: raw = Int64(i)
        default: raw = nil
        }
        guard var value = raw else { return nil }
        if value > Int64(Int32.max) && value <= Int64(UInt32.max) { value = Int64(Int32(bitPattern: UInt32(value))) }
        guard abs(value) <= 30_000 else { return nil }
        return Int(value)
    }

    /// Watts and name from `AdapterDetails`, else the first `AppleRawAdapterDetails` entry. The name is `Name`
    /// ("96W USB-C Power Adapter"), else `Description`; an empty string counts as missing.
    static func adapter(_ d: [String: Any]) -> (watts: Int?, name: String?)? {
        let details = [d["AdapterDetails"] as? [String: Any], (d["AppleRawAdapterDetails"] as? [[String: Any]])?.first]
            .compactMap { $0 }
        guard !details.isEmpty else { return nil }
        func text(_ key: String) -> String? {
            details.lazy.compactMap { ($0[key] as? String)?.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        }
        let watts = details.lazy.compactMap { number($0["Watts"]) }.first { $0 > 0 && $0 < 1000 }.map { Int($0) }
        let name = text("Name") ?? text("Description")
        guard watts != nil || name != nil else { return nil }
        return (watts, name)
    }

    private static func clamp01(_ v: Double) -> Double { Swift.min(Swift.max(v, 0), 1) }

    static func number(_ v: Any?) -> Double? {
        switch v {
        case let n as NSNumber: return n.doubleValue
        case let i as Int: return Double(i)
        case let x as Double: return x
        default: return nil
        }
    }

    static func bool(_ v: Any?) -> Bool {
        switch v {
        case let b as Bool: return b
        case let n as NSNumber: return n.boolValue
        default: return false
        }
    }
}
