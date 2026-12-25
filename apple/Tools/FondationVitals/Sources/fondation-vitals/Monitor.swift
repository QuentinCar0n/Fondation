import Foundation
import VitalsCore
import VitalsScreen
import VitalsSMC

/// Owns the samplers and their last values. Measures from `start()` to the end of the process: the
/// host ends it when no screen asks for it any more.
@MainActor
final class Monitor {
    private let engine = Engine()
    /// The process list is keyed apart (the engine has no module of its own for it), every 2 s.
    private let processEngine = Engine(queue: DispatchQueue(label: "dev.fondation.vitals.processes"))
    private let cpu = ModuleStore<CPUSnapshot>()
    private let processes = ModuleStore<ProcessList>()
    private let gpu = ModuleStore<GPUSnapshot>()
    private let memory = ModuleStore<MemorySnapshot>()
    private let network = ModuleStore<NetworkSnapshot>()
    private let disk = ModuleStore<DiskSnapshot>()
    private let battery = ModuleStore<BatterySnapshot>()
    private let sensors = ModuleStore<SensorsSnapshot>()
    private let started = Clock.nowNanos()

    init() {
        // One more than shown: the first disk reading has no rate.
        let kept = Readings.points + 1
        cpu.history = History(capacity: kept)
        processes.history = History(capacity: 1)
        gpu.history = History(capacity: 1)
        memory.history = History(capacity: kept)
        network.history = History(capacity: kept)
        disk.history = History(capacity: kept)
        battery.history = History(capacity: 1)
        sensors.history = History(capacity: 1)
        engine.register(.cpu, sampler: CPUSampler(), store: cpu, interval: 1)
        engine.register(.ram, sampler: MemorySampler(), store: memory, interval: 1)
        engine.register(.network, sampler: NetworkSampler(reader: TrafficReader()), store: network, interval: 1)
        engine.register(.disk, sampler: DiskSampler(reader: SpaceReader()), store: disk, interval: 1)
        engine.register(.gpu, sampler: GPUSampler(), store: gpu, interval: 2)
        engine.register(.battery, sampler: BatterySampler(reader: InternalBatteryReader()), store: battery, interval: 10)
        processEngine.register(.cpu, sampler: ProcessSampler(), store: processes, interval: 2)
    }

    func start() {
        engine.start()
        processEngine.start()
        // Listing the SMC keys takes tens of milliseconds: off the main thread, which answers the host.
        DispatchQueue.global(qos: .utility).async { [engine, sensors] in
            engine.register(.sensors, sampler: SensorsSampler(reader: LiveSensorsReader()), store: sensors, interval: 2)
        }
    }

    /// A reading that fails now is not shown: its section goes away until it works again.
    private func now<V>(_ s: ModuleStore<V>) -> V? { s.status == .ok ? s.latest : nil }

    func readings() -> Readings {
        var r = Readings()
        r.cpu = now(cpu)
        r.cpuHistory = cpu.history.suffix(Readings.points)
        r.processes = now(processes)
        r.gpu = now(gpu)
        r.memory = now(memory)
        r.memoryHistory = memory.history.suffix(Readings.points)
        r.network = now(network)
        r.networkHistory = network.history.suffix(Readings.points)
        r.disk = now(disk)
        r.diskHistory = disk.history.count > Readings.points ? disk.history.suffix(Readings.points) : Array(disk.history.values.dropFirst())
        r.battery = now(battery)
        r.sensors = now(sensors)
        for i in network.latest?.interfaces ?? [] where i.inBps + i.outBps > 0 && NetworkSampler.countsInTotal(i.name) {
            r.interfaceNames[i.name] = InterfaceNames.shared.label(for: i.name)
        }
        r.age = Double(Clock.nowNanos() &- started) / 1e9
        r.fahrenheit = UnitTemperature(forLocale: .current) == .fahrenheit
        return r
    }
}
