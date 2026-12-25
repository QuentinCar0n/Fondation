import Foundation
import Testing
@testable import VitalsCore

private struct FakeMemory: MemoryReader {
    var c: VMCounts
    func counts() throws -> VMCounts { c }
}

private func counts(pressure: Int = 1) -> VMCounts {
    VMCounts(pageSize: 16384, total: 16 << 30, free: 40, active: 0, inactive: 0, speculative: 0,
             wired: 50, compressor: 20, internalPages: 100, externalPages: 30, purgeable: 10,
             pressureLevel: pressure, swapUsed: 7, swapTotal: 9)
}

@Test func activityMonitorMath() throws {
    let s = MemorySampler(reader: FakeMemory(c: counts()))
    let v = try #require(try s.sample(now: 0))
    let ps: UInt64 = 16384
    #expect(v.app == 90 * ps)
    #expect(v.wired == 50 * ps)
    #expect(v.compressed == 20 * ps)
    #expect(v.cached == 40 * ps)
    #expect(v.free == 40 * ps)
    #expect(v.usedFraction == Double(160 * ps) / Double(16 << 30))
    #expect(v.total == 16 << 30)
    #expect(v.swapUsed == 7 && v.swapTotal == 9)
}

@Test func pressureMapping() throws {
    for (level, expected) in [(1, MemoryPressure.normal), (2, .warning), (4, .critical), (0, .normal)] {
        let s = MemorySampler(reader: FakeMemory(c: counts(pressure: level)))
        #expect(try #require(try s.sample(now: 0)).pressure == expected)
    }
}

@Test func firstSampleNotNil() throws {
    let s = MemorySampler(reader: FakeMemory(c: counts()))
    #expect(try s.sample(now: 0) != nil)
}

private func vmStatPages() throws -> (pageSize: UInt64, pages: [String: UInt64]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/vm_stat")
    let pipe = Pipe()
    p.standardOutput = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    var pageSize: UInt64 = 0
    var pages: [String: UInt64] = [:]
    for line in text.split(separator: "\n") {
        if line.hasPrefix("Mach Virtual Memory Statistics") {
            // "... (page size of 16384 bytes)"
            let digits = line.split(whereSeparator: { !$0.isNumber })
            pageSize = digits.last.flatMap { UInt64($0) } ?? 0
            continue
        }
        guard let colon = line.firstIndex(of: ":") else { continue }
        let key = String(line[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        let value = line[line.index(after: colon)...].filter(\.isNumber)
        if let n = UInt64(value) { pages[key] = n }
    }
    return (pageSize, pages)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["VITALS_LIVE"] == "1"))
func liveMemorySample() throws {
    let v = try #require(try MemorySampler().sample(now: Clock.nowNanos()))
    let parts = v.app + v.wired + v.compressed + v.cached + v.free
    #expect(abs(Double(parts) - Double(v.total)) <= 0.05 * Double(v.total))

    let (ps, pages) = try vmStatPages()
    let anon = try #require(pages["Anonymous pages"])
    let purgeable = try #require(pages["Pages purgeable"])
    let wired = try #require(pages["Pages wired down"])
    let comp = try #require(pages["Pages occupied by compressor"])
    let expected = Double((anon - purgeable + wired + comp) * ps)
    #expect(abs(Double(v.used) - expected) <= 0.03 * expected)
}

@Test func pageInsOutsInBytes() throws {
    var c = counts()
    c.pageins = 10
    c.pageouts = 2
    let s = MemorySampler(reader: FakeMemory(c: c))
    let v = try #require(try s.sample(now: 0))
    #expect(v.pageIns == 163_840)
    #expect(v.pageOuts == 32_768)
}
