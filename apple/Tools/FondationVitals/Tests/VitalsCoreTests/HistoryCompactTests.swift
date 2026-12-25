import Testing
@testable import VitalsCore

/// Task 14 perf gate: history keeps only what graphs read, so an hour of history (3,600 points)
/// stays within the footprint budget; `latest` keeps everything.
@MainActor
struct HistoryCompactTests {
    @Test func sensorsHistoryKeepsTheHottestPerGroupAndFans() {
        let temps = (0..<54).map { i in
            TempReading(key: "Tp\(i)", name: "CPU \(i)", group: [.cpu, .gpu, .ssd][i % 3], celsius: Double(30 + i))
        }
        let fans = [FanReading(index: 0, rpm: 1300, min: 1000, max: 5000)]
        let snap = SensorsSnapshot(temps: temps, fans: fans)
        let store = ModuleStore<SensorsSnapshot>()
        store.record(snap, at: 1)
        #expect(store.latest == snap)
        let h = try! #require(store.history.last)
        #expect(h.temps.count == 3)
        for g in [SensorGroup?.none, .cpu, .gpu, .ssd] { #expect(h.hottest(g) == snap.hottest(g)) }
        #expect(h.fans == fans)
    }

    @Test func cpuNetworkDiskHistoryDropTheirLists() {
        let cpu = CPUSnapshot(user: 0.2, system: 0.1, idle: 0.7,
                              cores: (0..<18).map { CoreLoad(index: $0, level: 0, user: 0.1, system: 0.1) },
                              levelNames: ["Super"], load: LoadAverage(one: 1, five: 1, fifteen: 1), uptime: 9)
        let cs = ModuleStore<CPUSnapshot>()
        cs.record(cpu, at: 1)
        #expect(cs.latest?.cores.count == 18)
        #expect(cs.history.last?.cores.isEmpty == true)
        #expect(cs.history.last?.total == cpu.total)

        let net = NetworkSnapshot(interfaces: [InterfaceRate(name: "en0", inBps: 5, outBps: 6)], totalIn: 5,
                                  totalOut: 6, primary: "en0", localIP: "10.0.0.2", wifi: WiFiInfo(ssid: "x", rssi: -50))
        let ns = ModuleStore<NetworkSnapshot>()
        ns.record(net, at: 1)
        #expect(ns.latest == net)
        #expect(ns.history.last?.interfaces.isEmpty == true)
        #expect(ns.history.last?.totalIn == 5 && ns.history.last?.totalOut == 6)

        let disk = DiskSnapshot(volumes: [VolumeUsage(name: "Macintosh HD", path: "/", total: 100, available: 40),
                                          VolumeUsage(name: "B", path: "/Volumes/B", total: 10, available: 1)],
                                readBps: 7, writeBps: 8)
        let ds = ModuleStore<DiskSnapshot>()
        ds.record(disk, at: 1)
        #expect(ds.latest == disk)
        #expect(ds.history.last?.volumes.count == 1)
        #expect(ds.history.last?.volumes.first?.usedFraction == disk.volumes[0].usedFraction)
    }
}
