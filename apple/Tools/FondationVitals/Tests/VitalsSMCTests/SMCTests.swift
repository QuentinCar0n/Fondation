// VitalsSMC is left out of Vitals Lite (APPSTORE).
#if !APPSTORE

import Foundation
import Testing
@testable import VitalsCore
@testable import VitalsSMC

@Test func smcKeyDataLayoutMatchesC() {
    #expect(MemoryLayout<SMCKeyData>.size == 80)
    #expect(MemoryLayout<SMCKeyData>.offset(of: \SMCKeyData.keyInfo.dataSize) == 28)
    #expect(MemoryLayout<SMCKeyData>.offset(of: \SMCKeyData.result) == 40)
    #expect(MemoryLayout<SMCKeyData>.offset(of: \SMCKeyData.data8) == 42)
    #expect(MemoryLayout<SMCKeyData>.offset(of: \SMCKeyData.data32) == 44)
    #expect(MemoryLayout<SMCKeyData>.offset(of: \SMCKeyData.bytes) == 48)
}

@Test func fourCharCodes() {
    #expect(SMC.fourCC("TC0P") == 0x5443_3050)
    #expect(SMC.string(0x5443_3050) == "TC0P")
}

@Test func decodeTypes() {
    #expect(SMC.decode(type: "flt ", bytes: [0x00, 0x00, 0x34, 0x42]) == 45.0)
    #expect(SMC.decode(type: "sp78", bytes: [0x2D, 0x80]) == 45.5)
    #expect(SMC.decode(type: "fpe2", bytes: [0x12, 0xC0]) == 1200)
    #expect(SMC.decode(type: "ui8 ", bytes: [3]) == 3)
    #expect(SMC.decode(type: "ui16", bytes: [0x01, 0x00]) == 256)
    #expect(SMC.decode(type: "ui32", bytes: [0, 0, 1, 0]) == 256)
    #expect(SMC.decode(type: "flag", bytes: [1]) == nil)
    #expect(SMC.decode(type: "flt ", bytes: [0, 0]) == nil)
}

@Test func hidDuplicateNamesMadeUnique() {
    #expect(HIDTemps.uniqueNames(["a", "b", "a", "a", "c"]) == ["a", "b", "a#2", "a#3", "c"])
}

private let live = ProcessInfo.processInfo.environment["VITALS_LIVE"] == "1"

@Test(.enabled(if: live))
func liveSensorsM5Max() throws {
    let t0 = Clock.nowNanos()
    let reader = LiveSensorsReader()
    let initMs = Double(Clock.nowNanos() - t0) / 1e6
    let sampler = SensorsSampler(reader: reader)
    var s: SensorsSnapshot?
    var times: [Double] = []
    for _ in 0..<5 {
        let t = Clock.nowNanos()
        s = try sampler.sample(now: t)
        times.append(Double(Clock.nowNanos() - t) / 1e6)
    }
    let snap = try #require(s)
    let median = times.sorted()[times.count / 2]
    let f = { (v: Double) in String(format: "%.2f", v) }

    let smc = try SMC()
    let read = Set(reader.temperatureKeys)
    var lines = ["# Vitals sensors on \(hostModel()), \(ProcessInfo.processInfo.operatingSystemVersionString)",
                 "# init (enumeration) \(f(initMs)) ms; per-sample wall ms \(times.map(f).joined(separator: " ")), median \(f(median))",
                 "# per-tick read set: \(read.count) of \(reader.enumeratedKeys.count) T keys, prefixes \(SensorClassifier.allowedPrefixes.joined(separator: " "))",
                 "# key type group celsius-at-init read"]
    for e in reader.enumeratedKeys {
        let type = (try? smc.info(e.key).type) ?? "?"
        let value = e.celsius.map(f) ?? "nil"
        lines.append("\(e.key) \(type) \(SensorClassifier.group(forKey: e.key).rawValue) \(value) read:\(read.contains(e.key) ? "yes" : "no")")
    }
    lines.append("# snapshot (allowlisted, valid): key group celsius")
    for t in snap.temps { lines.append("\(t.key) \(t.group.rawValue) \(f(t.celsius))") }
    lines.append("# fans: index rpm min max")
    for fan in snap.fans { lines.append("fan \(fan.index) \(fan.rpm) \(fan.min) \(fan.max)") }
    for g in SensorGroup.allCases {
        lines.append("# \(g.rawValue): n=\(snap.temps.filter { $0.group == g }.count) hottest=\(snap.hottest(g).map(f) ?? "-") avg=\(snap.average(g).map(f) ?? "-")")
    }
    let hid = (try? LiveSensorsReader.hidTemps()) ?? []
    lines.append("# HID fallback (not used when SMC works): \(hid.count) services")
    for h in hid { lines.append("hid \(h.key) \(SensorClassifier.group(forKey: h.key).rawValue) \(f(h.celsius))") }
    let text = lines.joined(separator: "\n") + "\n"
    print(text)
    if let out = ProcessInfo.processInfo.environment["VITALS_SENSORS_OUT"] {
        try text.write(toFile: out, atomically: true, encoding: .utf8)
    }

    #expect(median < 20, "per-sample wall \(median) ms")
    #expect(snap.temps.contains { $0.group == .cpu })
    #expect(snap.temps.contains { $0.group == .gpu })
    #expect(snap.temps.allSatisfy { SensorClassifier.isAllowed($0.key) })
    #expect(snap.fans.count >= 1)
    #expect(snap.fans.allSatisfy { $0.rpm >= 0 })
    #expect(!hid.isEmpty)
    #expect(Set(hid.map(\.key)).count == hid.count)
}

private func hostModel() -> String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: size)
    sysctlbyname("hw.model", &buf, &size, nil, 0)
    return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

#endif // !APPSTORE
