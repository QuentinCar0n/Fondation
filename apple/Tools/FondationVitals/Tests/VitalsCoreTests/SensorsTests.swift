import Foundation
import Testing
@testable import VitalsCore

private struct FakeSensors: SensorsReader {
    var temps: [(key: String, celsius: Double)] = []
    var fanList: [FanReading] = []
    var rails: [PowerReading] = []
    var powerThrows = false
    var thermal: ThermalState?
    func thermalState() -> ThermalState? { thermal }
    func rawTemps() throws -> [(key: String, celsius: Double)] { temps }
    func fans() throws -> [FanReading] { fanList }
    func power() throws -> [PowerReading] {
        if powerThrows { throw SamplerError.readFailed("power") }
        return rails
    }
}

// SensorClassifier and SensorsSampler are left out of Vitals Lite (APPSTORE).
#if !APPSTORE
@Test func classifyPrefixes() {
    #expect(SensorClassifier.group(forKey: "Tp01") == .cpu)
    #expect(SensorClassifier.group(forKey: "Te05") == .cpu)
    #expect(SensorClassifier.group(forKey: "Tf04") == .cpu)
    #expect(SensorClassifier.group(forKey: "Tc0a") == .cpu)
    #expect(SensorClassifier.group(forKey: "Tg0f") == .gpu)
    #expect(SensorClassifier.group(forKey: "TB1T") == .battery)
    #expect(SensorClassifier.group(forKey: "TH0x") == .ssd)
    #expect(SensorClassifier.group(forKey: "TA0P") == .ambient)
    #expect(SensorClassifier.group(forKey: "Ts0S") == .soc)
    #expect(SensorClassifier.group(forKey: "TZzz") == .soc)
}

@Test func classifyHIDNames() {
    #expect(SensorClassifier.group(forKey: "gas gauge battery") == .battery)
    #expect(SensorClassifier.group(forKey: "NAND CH0 temp") == .ssd)
    #expect(SensorClassifier.group(forKey: "PMU tdie1") == .soc)
    #expect(SensorClassifier.displayName(forKey: "PMU tdie1") == "PMU tdie1")
    #expect(SensorClassifier.displayName(forKey: "Tp01").contains("Tp01"))
}

@Test func dropsInvalid() throws {
    let r = FakeSensors(temps: [("Tp01", 0), ("Tp02", -5), ("Tp03", 151), ("Tp04", .nan),
                                ("Tp05", .infinity), ("Tp06", 45.2)])
    let s = try #require(try SensorsSampler(reader: r).sample(now: 0))
    #expect(s.temps.map(\.key) == ["Tp06"])
    #expect(s.temps.first?.celsius == 45.2)
    #expect(s.temps.first?.group == .cpu)
}

@Test func hottestAndAverage() throws {
    let r = FakeSensors(temps: [("Tp01", 50), ("Tp02", 70), ("Tg0C", 40), ("TB0T", 80)])
    let s = try #require(try SensorsSampler(reader: r).sample(now: 0))
    #expect(s.hottest(.cpu) == 70)
    #expect(s.average(.cpu) == 60)
    #expect(s.hottest(nil) == 80)
    #expect(s.hottest(.ssd) == nil)
    #expect(s.average(.ssd) == nil)
}

@Test func noTempsNoFansUnsupported() {
    #expect(throws: SamplerError.self) { _ = try SensorsSampler(reader: FakeSensors()).sample(now: 0) }
}

@Test func fansOnly() throws {
    let fan = FanReading(index: 0, rpm: 1200, min: 1000, max: 5000)
    let s = try #require(try SensorsSampler(reader: FakeSensors(fanList: [fan])).sample(now: 0))
    #expect(s.temps.isEmpty)
    #expect(s.fans == [fan])
}

@Test func tempsOnly() throws {
    let s = try #require(try SensorsSampler(reader: FakeSensors(temps: [("Tg0C", 42)])).sample(now: 0))
    #expect(s.fans.isEmpty)
    #expect(s.temps.count == 1)
}

@Test func allowlistExcludesOthers() throws {
    let excluded = ["Tf06", "TV0A", "TN00", "Tg1A", "Ts1P"]
    let included = ["Tp00", "Tg0C", "Ts0K"]
    for k in excluded { #expect(!SensorClassifier.isAllowed(k), "\(k)") }
    for k in included { #expect(SensorClassifier.isAllowed(k), "\(k)") }
    #expect(SensorClassifier.isAllowed("PMU tdie1"))
    let r = FakeSensors(temps: (excluded + included).map { ($0, 50) })
    let s = try #require(try SensorsSampler(reader: r).sample(now: 0))
    #expect(s.temps.map(\.key) == included)
    #expect(s.temps.map(\.group) == [.cpu, .gpu, .soc])
}

/// R22: Intel CPU (TC) and GPU (TG) keys count on x86_64 only; on Apple silicon they stay out.
@Test func intelPrefixesPerArch() {
    #if arch(x86_64)
    #expect(SensorClassifier.group(forKey: "TC0P") == .cpu)
    #expect(SensorClassifier.group(forKey: "TC1C") == .cpu)
    #expect(SensorClassifier.group(forKey: "TG0D") == .gpu)
    #expect(SensorClassifier.isAllowed("TC0P"))
    #expect(SensorClassifier.isAllowed("TG0P"))
    #else
    #expect(SensorClassifier.group(forKey: "TC0P") == .soc)
    #expect(SensorClassifier.group(forKey: "TG0D") == .soc)
    #expect(!SensorClassifier.isAllowed("TC0P"))
    #expect(!SensorClassifier.isAllowed("TG0P"))
    #endif
    // Apple silicon keys classify the same on both.
    #expect(SensorClassifier.group(forKey: "Tp01") == .cpu)
    #expect(SensorClassifier.group(forKey: "Tg0f") == .gpu)
}

@Test func powerReadingsKeepFiniteOnly() throws {
    let rails = [PowerReading(name: "System", watts: 18.4), PowerReading(name: "CPU", watts: .nan),
                 PowerReading(name: "GPU", watts: -1)]
    let r = FakeSensors(temps: [("Tp01", 45)], rails: rails)
    let s = try #require(try SensorsSampler(reader: r).sample(now: 0))
    #expect(s.power == [PowerReading(name: "System", watts: 18.4)])
}

@Test func powerMissingIsEmpty() throws {
    let r = FakeSensors(temps: [("Tp01", 45)], powerThrows: true)
    let s = try #require(try SensorsSampler(reader: r).sample(now: 0))
    #expect(s.power.isEmpty)
    #expect(s.temps.map(\.key) == ["Tp01"])
}

@Test func powerKeysStayOutOfTemperatures() {
    for entry in SensorClassifier.powerKeys {
        #expect(!entry.key.hasPrefix("T"))
        #expect(entry.key.utf8.count == 4)
    }
}

#endif

@Test func thermalStateMapsEveryProcessInfoState() {
    #expect(ThermalState(ProcessInfo.ThermalState.nominal) == .nominal)
    #expect(ThermalState(ProcessInfo.ThermalState.fair) == .fair)
    #expect(ThermalState(ProcessInfo.ThermalState.serious) == .serious)
    #expect(ThermalState(ProcessInfo.ThermalState.critical) == .critical)
}

#if !APPSTORE
@Test func thermalStateReachesTheSnapshotAndHistory() throws {
    let r = FakeSensors(temps: [("Tp01", 50)], thermal: .serious)
    let s = try #require(try SensorsSampler(reader: r).sample(now: 0))
    #expect(s.thermal == .serious)
    #expect(s.forHistory.thermal == .serious)
    // A reader without a thermal state leaves it nil and the sample stands.
    let none = try #require(try SensorsSampler(reader: FakeSensors(temps: [("Tp01", 50)])).sample(now: 0))
    #expect(none.thermal == nil && none.temps.count == 1)
}
#endif
