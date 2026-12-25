import Foundation
import Testing
@testable import VitalsCore

private final class FakeNet: NetworkReader, @unchecked Sendable {
    // @unchecked Sendable: test double, mutated only from the test body.
    var reads: [[InterfaceCounters]] = []
    var wifiCalls = 0
    var wifiValue: WiFiInfo? = WiFiInfo(ssid: "home", rssi: -50)
    private var index = 0

    func counters() throws -> [InterfaceCounters] {
        let r = reads[min(index, reads.count - 1)]
        index += 1
        return r
    }
    func primaryInterface() -> String? { "en0" }
    func localIP(for name: String) -> String? { name == "en0" ? "192.168.1.5" : nil }
    func localIPv6(for name: String) -> String? { name == "en0" ? "2001:db8::5" : nil }
    func wifi() -> WiFiInfo? { wifiCalls += 1; return wifiValue }
}

private func nic(_ name: String, _ i: UInt64, _ o: UInt64 = 0, width: Int = 64, up: Bool = true) -> InterfaceCounters {
    InterfaceCounters(name: name, inBytes: i, outBytes: o, width: width, isUp: up)
}

private let sec: UInt64 = 1_000_000_000

@Test func wrap32() {
    #expect(wrappingDelta(old: 4_294_967_000, new: 200, width: 32) == 496)
}

@Test func wrap64() {
    #expect(wrappingDelta(old: UInt64.max - 9, new: 5, width: 64) == 15)
}

@Test func ratesUseElapsed() throws {
    let f = FakeNet()
    f.reads = [[nic("en0", 0)], [nic("en0", 3000)]]
    let s = NetworkSampler(reader: f)
    #expect(try s.sample(now: 10 * sec) == nil)
    let v = try #require(try s.sample(now: 12 * sec))
    #expect(v.interfaces.first?.inBps == 1500)
    #expect(v.totalIn == 1500)
    #expect(v.primary == "en0" && v.localIP == "192.168.1.5")
    #expect(v.localIPv6 == "2001:db8::5")
}

@Test func newInterfaceNoRate() throws {
    let f = FakeNet()
    f.reads = [[nic("en0", 0)], [nic("en0", 100), nic("utun4", 500)], [nic("en0", 200), nic("utun4", 1500)]]
    let s = NetworkSampler(reader: f)
    _ = try s.sample(now: 0)
    let second = try #require(try s.sample(now: sec))
    #expect(second.interfaces.map(\.name) == ["en0"])
    let third = try #require(try s.sample(now: 2 * sec))
    #expect(third.interfaces.first { $0.name == "utun4" }?.inBps == 1000)
}

@Test func vanishedInterfaceDropped() throws {
    let f = FakeNet()
    f.reads = [[nic("en0", 0), nic("en5", 0)], [nic("en0", 100)]]
    let s = NetworkSampler(reader: f)
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(v.interfaces.map(\.name) == ["en0"])
}

@Test func totalExcludesVirtual() throws {
    for n in ["lo0", "utun0", "ipsec0", "awdl0", "llw0", "bridge0", "ap1", "anpi0"] {
        #expect(!NetworkSampler.countsInTotal(n), "\(n)")
    }
    for n in ["en0", "en7"] { #expect(NetworkSampler.countsInTotal(n), "\(n)") }
    let f = FakeNet()
    f.reads = [[nic("en0", 0), nic("lo0", 0), nic("utun0", 0)], [nic("en0", 100), nic("lo0", 900), nic("utun0", 900)]]
    let s = NetworkSampler(reader: f)
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(v.totalIn == 100)
    #expect(v.interfaces.count == 3)
}

@Test func downInterfaceZero() throws {
    let f = FakeNet()
    f.reads = [[nic("en1", 0)], [nic("en1", 5000, up: false)]]
    let s = NetworkSampler(reader: f)
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(v.totalIn == 0 && v.interfaces.first?.inBps == 0)
}

@Test func counterResetRebaselines() throws {
    let f = FakeNet()
    f.reads = [[nic("en0", 9000)], [nic("en0", 100)], [nic("en0", 300)]]
    let s = NetworkSampler(reader: f)
    _ = try s.sample(now: 0)
    let reset = try #require(try s.sample(now: sec))
    #expect(reset.interfaces.first?.inBps == 0)
    let next = try #require(try s.sample(now: 2 * sec))
    #expect(next.interfaces.first?.inBps == 200)
}

@Test func width32WrapGivesRate() throws {
    let f = FakeNet()
    f.reads = [[nic("en0", 4_294_967_000, width: 32)], [nic("en0", 200, width: 32)]]
    let s = NetworkSampler(reader: f)
    _ = try s.sample(now: 0)
    let v = try #require(try s.sample(now: sec))
    #expect(v.interfaces.first?.inBps == 496)
}

@Test func wifiRefreshesEveryTenSeconds() throws {
    let f = FakeNet()
    f.reads = [[nic("en0", 0)]]
    let s = NetworkSampler(reader: f)
    _ = try s.sample(now: 0)
    _ = try s.sample(now: 4 * sec)
    _ = try s.sample(now: 9 * sec)
    _ = try s.sample(now: 13 * sec)
    #expect(f.wifiCalls == 1)
    let v = try #require(try s.sample(now: 14 * sec))
    #expect(f.wifiCalls == 2)
    #expect(v.wifi == WiFiInfo(ssid: "home", rssi: -50))
    f.wifiValue = nil
    let w = try #require(try s.sample(now: 25 * sec))
    #expect(w.wifi == nil)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["VITALS_LIVE"] == "1"))
func liveNetworkSampler() throws {
    let s = NetworkSampler()
    #expect(try s.sample(now: Clock.nowNanos()) == nil)
    Thread.sleep(forTimeInterval: 1)
    let v = try #require(try s.sample(now: Clock.nowNanos()))
    #expect(v.totalIn >= 0 && v.totalOut >= 0)
    #expect(v.primary != nil)
}
