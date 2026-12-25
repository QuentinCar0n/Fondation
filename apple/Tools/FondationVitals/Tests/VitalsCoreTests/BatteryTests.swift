import Foundation
import Testing
@testable import VitalsCore

private struct FakeBattery: BatteryReader {
    var dict: [String: Any]?
    func registry() -> [String: Any]? { dict }
}

private func snap(_ d: [String: Any]?) throws -> BatterySnapshot {
    try #require(try BatterySampler(reader: FakeBattery(dict: d)).sample(now: 0))
}

@Test func batteryFromRegistry() throws {
    let s = try snap([
        "CurrentCapacity": 80, "AppleRawMaxCapacity": 4500, "DesignCapacity": 5000, "CycleCount": 123,
        "Temperature": 3050, "IsCharging": true, "ExternalConnected": true, "FullyCharged": false,
        "TimeRemaining": 45, "AdapterDetails": ["Watts": 96],
    ])
    #expect(s.percent == 0.80)
    #expect(s.health == 0.90)
    #expect(s.cycles == 123)
    #expect(s.temperatureC == 30.5)
    #expect(s.state == .charging)
    #expect(s.minutesLeft == 45)
    #expect(s.adapterWatts == 96)
}

@Test func nestedBatteryDataMerged() throws {
    let s = try snap([
        "CurrentCapacity": 80, "MaxCapacity": 100, "CycleCount": 7,
        "BatteryData": ["AppleRawMaxCapacity": 8030, "NominalChargeCapacity": 8274, "DesignCapacity": 8579],
    ])
    #expect(s.health == 8274.0 / 8579.0)
    #expect(s.percent == 0.80)
}

@Test func rawMaxFallbackAndNoCapacities() throws {
    let a = try snap(["CurrentCapacity": 50, "BatteryData": ["AppleRawMaxCapacity": 400, "DesignCapacity": 500]])
    #expect(a.health == 0.8)
    #expect(try snap(["CurrentCapacity": 50]).health == nil)
}

@Test func noTemperatureIsNil() throws {
    #expect(try snap(["CurrentCapacity": 50]).temperatureC == nil)
}

@Test func percentUsesMaxCapacity() throws {
    #expect(try snap(["CurrentCapacity": 2000, "MaxCapacity": 4000]).percent == 0.5)
}

@Test func chargedState() throws {
    #expect(try snap(["FullyCharged": true, "ExternalConnected": true]).state == .charged)
    #expect(try snap(["ExternalConnected": true, "IsCharging": false, "FullyCharged": false]).state == .onAC)
    #expect(try snap(["ExternalConnected": false]).state == .discharging)
}

@Test func timeRemainingUnknown() throws {
    #expect(try snap(["TimeRemaining": 65535]).minutesLeft == nil)
}

@Test func noBatteryUnsupported() {
    #expect(throws: SamplerError.self) {
        _ = try BatterySampler(reader: FakeBattery(dict: nil)).sample(now: 0)
    }
    do {
        _ = try BatterySampler(reader: FakeBattery(dict: nil)).sample(now: 0)
        Issue.record("expected throw")
    } catch SamplerError.unsupported {
    } catch { Issue.record("wrong error \(error)") }
}

private func shell(_ path: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["VITALS_LIVE"] == "1"))
func liveBatterySample() throws {
    guard LiveBatteryReader.hasBattery else { return }
    let s = try #require(try BatterySampler().sample(now: Clock.nowNanos()))
    let pm = shell("/usr/bin/pmset", ["-g", "batt"])
    let m = try #require(pm.firstMatch(of: /(\d+)%/))
    #expect(Int((s.percent * 100).rounded()) == Int(m.1))
    let io = shell("/usr/sbin/ioreg", ["-rn", "AppleSmartBattery"])
    let c = try #require(io.firstMatch(of: /"CycleCount" = (\d+)/))
    #expect(s.cycles == Int(c.1))
}

/// Task 14 accuracy: the time left is the power-source estimate pmset and the macOS battery menu
/// print (IOPS "Time to Empty" / "Time to Full Charge"), not the registry's raw TimeRemaining.
@Test func timeLeftFollowsThePowerSourceEstimate() throws {
    let empty = BatterySampler.timeToEmptyKey, full = BatterySampler.timeToFullKey
    #expect(try snap(["ExternalConnected": false, "TimeRemaining": 117, empty: 134, full: 0]).minutesLeft == 134)
    #expect(try snap(["ExternalConnected": true, "IsCharging": true, "TimeRemaining": 30, empty: 0, full: 52]).minutesLeft == 52)
    // On AC and not charging, macOS shows no estimate.
    #expect(try snap(["ExternalConnected": true, "IsCharging": false, "TimeRemaining": 1318, empty: 0, full: 0]).minutesLeft == nil)
    // Still computing (-1): no estimate.
    #expect(try snap(["ExternalConnected": false, "TimeRemaining": 117, empty: -1, full: -1]).minutesLeft == nil)
}

// MARK: Charge rate and adapter

/// Shaped like this Mac's AppleSmartBattery while charging on a 140 W USB-C adapter (no serial numbers).
private var chargingRegistry: [String: Any] { [
    "CurrentCapacity": 79, "MaxCapacity": 100, "IsCharging": true, "ExternalConnected": true, "FullyCharged": false,
    "Voltage": 12258, "AppleRawBatteryVoltage": 12258, "Amperage": 237, "InstantAmperage": 237,
    "AdapterDetails": ["Watts": 94, "Description": "pd charger", "Name": "140W USB-C Power Adapter",
                       "AdapterVoltage": 20000, "Current": 4700, "IsWireless": false],
    "AppleRawAdapterDetails": [["Watts": 94, "Description": "pd charger", "Name": "140W USB-C Power Adapter"]],
] }

@Test func chargingPowerFromVoltageAndAmperage() throws {
    let s = try snap(chargingRegistry)
    #expect(abs(s.powerWatts! - 12258.0 * 237 / 1e6) < 1e-9)   // +2.905 W
    #expect(s.adapterWatts == 94)
    #expect(s.adapterName == "140W USB-C Power Adapter")
}

@Test func dischargingAmperageWrappedAsUnsigned64() throws {
    // -1045 mA handed over as its unsigned 64-bit wrap, as ioreg prints it.
    let wrapped = UInt64(bitPattern: -1045)
    #expect(wrapped == 18_446_744_073_709_550_571)
    let d: [String: Any] = ["CurrentCapacity": 60, "ExternalConnected": false, "Voltage": 11_800,
                            "InstantAmperage": NSNumber(value: wrapped), "Amperage": NSNumber(value: wrapped)]
    let s = try snap(d)
    #expect(abs(s.powerWatts! - (-11_800.0 * 1045 / 1e6)) < 1e-9)   // -12.331 W
    #expect(s.adapterWatts == nil && s.adapterName == nil)
}

@Test func signedAmperageConversions() {
    #expect(BatterySampler.signedMilliamps(237) == 237)
    #expect(BatterySampler.signedMilliamps(-1045) == -1045)
    #expect(BatterySampler.signedMilliamps(NSNumber(value: Int64(-2000))) == -2000)
    #expect(BatterySampler.signedMilliamps(NSNumber(value: UInt64(bitPattern: -2000))) == -2000)
    #expect(BatterySampler.signedMilliamps(UInt64(bitPattern: -3)) == -3)
    // A 32-bit wrap (older firmware): 4294966251 is -1045.
    #expect(BatterySampler.signedMilliamps(NSNumber(value: UInt32(bitPattern: -1045))) == -1045)
    // The wrap as a Double (a plist round trip).
    #expect(BatterySampler.signedMilliamps(NSNumber(value: 18_446_744_073_709_550_571.0)) != nil)
    // Nonsense: past 30 A, or not a number.
    #expect(BatterySampler.signedMilliamps(50_000) == nil)
    #expect(BatterySampler.signedMilliamps("237") == nil)
    #expect(BatterySampler.signedMilliamps(nil) == nil)
}

@Test func powerPrefersInstantAmperageAndFallsBack() {
    #expect(BatterySampler.powerWatts(["Voltage": 12_000, "InstantAmperage": 1000, "Amperage": 500]) == 12)
    #expect(BatterySampler.powerWatts(["Voltage": 12_000, "Amperage": -500]) == -6)
    #expect(BatterySampler.powerWatts(["AppleRawBatteryVoltage": 10_000, "Amperage": 0]) == 0)
    // Either figure missing or absurd: no rate, the rest of the sample stands.
    #expect(BatterySampler.powerWatts(["Amperage": 500]) == nil)
    #expect(BatterySampler.powerWatts(["Voltage": 12_000]) == nil)
    #expect(BatterySampler.powerWatts(["Voltage": 0, "Amperage": 500]) == nil)
    #expect(BatterySampler.powerWatts(["Voltage": 12_000, "Amperage": 99_999]) == nil)
}

@Test func adapterDetailsFallbacks() throws {
    // Raw details only, Description when there is no Name.
    let raw = BatterySampler.adapter(["AppleRawAdapterDetails": [["Watts": 30, "Description": "pd charger"]]])
    #expect(raw?.watts == 30 && raw?.name == "pd charger")
    // Empty or zero values count as missing; nothing usable is no adapter.
    let blank = BatterySampler.adapter(["AdapterDetails": ["Watts": 0, "Name": "  ", "FamilyCode": 0]])
    #expect(blank == nil)
    #expect(BatterySampler.adapter([:]) == nil)
    // Unplugged: no adapter even if stale details linger.
    var d = chargingRegistry
    d["ExternalConnected"] = false
    d["IsCharging"] = false
    let s = try snap(d)
    #expect(s.adapterWatts == nil && s.adapterName == nil)
    #expect(s.powerWatts != nil)
}

// MARK: Accessory batteries

@Test func accessoriesFromRegistryEntries() {
    let entries: [[String: Any]] = [
        // Magic devices through AppleDeviceManagementHIDEventService.
        ["Product": "Magic Mouse", "BatteryPercent": 18, "BatteryStatusFlags": 0, "DeviceAddress": "aa-01"],
        ["Product": "Magic Keyboard", "BatteryPercent": 95, "BatteryStatusFlags": 3, "SerialNumber": "K1"],
        // A game controller reporting a boolean instead of flags.
        ["Product": "Wireless Controller", "BatteryPercent": NSNumber(value: 40), "IsCharging": true],
        // No flags at all: charging unknown.
        ["Product": "Magic Trackpad", "BatteryPercent": 0],
    ]
    let a = BatterySampler.accessories(from: entries)
    #expect(a.map(\.name) == ["Magic Keyboard", "Magic Mouse", "Magic Trackpad", "Wireless Controller"])
    #expect(a.map(\.percent) == [0.95, 0.18, 0, 0.40])
    #expect(a.map(\.charging) == [true, false, nil, true])
}

@Test func accessoriesSkipMissingKeysAndOutOfRangeLevels() {
    let entries: [[String: Any]] = [
        ["BatteryPercent": 50],                               // no name
        ["Product": "  ", "BatteryPercent": 50],              // blank name
        ["Product": "Magic Mouse"],                           // no level
        ["Product": "Magic Mouse", "BatteryPercent": "50"],   // not a number
        ["Product": "Magic Mouse", "BatteryPercent": 101],    // out of range
        ["Product": "Magic Mouse", "BatteryPercent": -1],
        ["Product": "Magic Mouse", "BatteryPercent": 255],    // "unknown" on some firmware
        ["Product": "Magic Mouse", "BatteryPercent": Double.nan],
        ["Product": "Magic Mouse", "BatteryPercent": 100],    // the one good entry
    ]
    let a = BatterySampler.accessories(from: entries)
    #expect(a == [AccessoryBattery(name: "Magic Mouse", percent: 1, charging: nil)])
    #expect(BatterySampler.accessories(from: []).isEmpty)
}

@Test func duplicateAccessoriesAreKeptOnce() {
    let entries: [[String: Any]] = [
        // One keyboard seen through two services: same serial, the second knows it charges.
        ["Product": "Magic Keyboard", "BatteryPercent": 95, "SerialNumber": "K1"],
        ["Product": "Magic Keyboard", "BatteryPercent": 95, "BatteryStatusFlags": 3, "SerialNumber": "K1"],
        // Two different mice with the same name: two addresses, two rows.
        ["Product": "Magic Mouse", "BatteryPercent": 18, "DeviceAddress": "aa-01"],
        ["Product": "Magic Mouse", "BatteryPercent": 64, "DeviceAddress": "aa-02"],
        // No identifier: the name merges them, the first wins.
        ["Product": "Magic Trackpad", "BatteryPercent": 70, "BatteryStatusFlags": 0],
        ["Product": "Magic Trackpad", "BatteryPercent": 71, "BatteryStatusFlags": 0],
    ]
    let a = BatterySampler.accessories(from: entries)
    #expect(a.count == 4)
    #expect(a[0] == AccessoryBattery(name: "Magic Keyboard", percent: 0.95, charging: true))
    #expect(a.filter { $0.name == "Magic Mouse" }.map(\.percent) == [0.18, 0.64])
    #expect(a.last == AccessoryBattery(name: "Magic Trackpad", percent: 0.70, charging: false))
}

private final class CountingBattery: BatteryReader {
    var reads = 0
    var entries: [[String: Any]] = [["Product": "Magic Mouse", "BatteryPercent": 50]]
    func registry() -> [String: Any]? { ["CurrentCapacity": 50] }
    func accessoryEntries() -> [[String: Any]] {
        reads += 1
        return entries
    }
}

@Test func accessoriesAreReadAtMostOnceAMinute() throws {
    let reader = CountingBattery()
    let sampler = BatterySampler(reader: reader)
    let s = 1_000_000_000 as UInt64
    #expect(try sampler.sample(now: 10 * s)?.accessories?.first?.percent == 0.5)
    reader.entries = [["Product": "Magic Mouse", "BatteryPercent": 40]]
    #expect(try sampler.sample(now: 15 * s)?.accessories?.first?.percent == 0.5)   // cached
    #expect(try sampler.sample(now: 69 * s)?.accessories?.first?.percent == 0.5)
    #expect(reader.reads == 1)
    #expect(try sampler.sample(now: 70 * s)?.accessories?.first?.percent == 0.4)   // a minute on: fresh
    #expect(reader.reads == 2)
    // A clock that went back reads again rather than trusting the cache.
    _ = try sampler.sample(now: 5 * s)
    #expect(reader.reads == 3)
}

@Test func readerWithoutAccessoriesGivesAnEmptyList() throws {
    #expect(try snap(["CurrentCapacity": 50]).accessories == [])
    // History keeps neither the accessories nor the adapter name.
    var b = try snap(["CurrentCapacity": 50, "ExternalConnected": true, "AdapterDetails": ["Watts": 96, "Name": "x"]])
    b.accessories = [AccessoryBattery(name: "Magic Mouse", percent: 0.5)]
    #expect(b.forHistory.accessories == nil && b.forHistory.adapterName == nil && b.forHistory.adapterWatts == 96)
}

// MARK: - Health details (2026-11-30)

@Test func healthDetailsFromAppleSiliconBatteryData() throws {
    // Shape of an Apple silicon registry: capacities nested in BatteryData, the rated count at top level.
    let s = try snap(["CurrentCapacity": 80, "MaxCapacity": 100, "CycleCount": 185, "DesignCycleCount9C": 1000,
                      "BatteryData": ["DesignCapacity": 8579, "NominalChargeCapacity": 7929, "AppleRawMaxCapacity": 7685]])
    #expect(s.designCapacity == 8579)
    #expect(s.fullChargeCapacity == 7929)
    #expect(s.designCycles == 1000)
    #expect(!s.permanentFailure)
    #expect(abs((s.health ?? 0) - 7929.0 / 8579.0) < 1e-9)
}

@Test func healthDetailsFallBackAndRejectNonsense() throws {
    let raw = try snap(["CurrentCapacity": 50, "DesignCapacity": 5000, "AppleRawMaxCapacity": 4100,
                        "DesignCycleCount9C": 0, "PermanentFailureStatus": 2])
    #expect(raw.fullChargeCapacity == 4100)
    #expect(raw.designCycles == nil)
    #expect(raw.permanentFailure)
    let none = try snap(["CurrentCapacity": 50, "DesignCapacity": -1, "NominalChargeCapacity": 99_999])
    #expect(none.designCapacity == nil)
    #expect(none.fullChargeCapacity == nil)
    #expect(none.designCycles == nil)
}
