import Foundation
import VitalsCore

/// What the samplers know now. nil: not measured yet, or not available on this Mac. Histories are
/// oldest first, one point per second, `Readings.points` at most.
public struct Readings: Sendable {
    public static let points = 60

    public var cpu: CPUSnapshot?
    public var cpuHistory: [CPUSnapshot] = []
    public var processes: ProcessList?
    public var gpu: GPUSnapshot?
    public var memory: MemorySnapshot?
    public var memoryHistory: [MemorySnapshot] = []
    public var disk: DiskSnapshot?
    /// Without the first reading: its rates have nothing to compare with.
    public var diskHistory: [DiskSnapshot] = []
    public var network: NetworkSnapshot?
    public var networkHistory: [NetworkSnapshot] = []
    public var battery: BatterySnapshot?
    public var sensors: SensorsSnapshot?
    /// Readable names of the network interfaces ("Wi-Fi"), by BSD name.
    public var interfaceNames: [String: String] = [:]
    /// Seconds since the program started measuring.
    public var age: TimeInterval = 0
    public var fahrenheit = false

    public init() {}
}
