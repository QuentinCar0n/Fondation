// Left out of Vitals Lite (APPSTORE): SMC and IOHIDEventSystemClient are private APIs (guideline 2.5.1).
#if !APPSTORE

import Foundation
import VitalsCore

/// SMC temperature keys first; IOHIDEventSystemClient only when SMC fails to open or
/// yields no valid allowlisted `T` key. Keys are enumerated once here; per tick only the
/// allowlisted keys (SensorClassifier.allowedPrefixes) are read.
public final class LiveSensorsReader: SensorsReader {
    // Only touched on the engine queue.
    private let smc: SMC?
    private let hid: HIDTemps?
    /// Allowlisted SMC keys that read a valid temperature at init: the per-tick read set.
    public let temperatureKeys: [String]
    /// Every SMC key starting with "T" and its decoded value at init (nil = undecodable).
    public let enumeratedKeys: [(key: String, celsius: Double?)]
    public let fanCount: Int

    public init() {
        let smc = try? SMC()
        var keys: [String] = []
        var all: [(key: String, celsius: Double?)] = []
        var fans = 0
        if let smc, let count = try? smc.keyCount() {
            for i in 0..<count {
                guard let key = try? smc.key(at: i), key.first == "T" else { continue }
                let v = try? smc.double(key)
                all.append((key, v))
                if let v, SensorsSampler.isValid(v), SensorClassifier.isAllowed(key) { keys.append(key) }
            }
            fans = Int((try? smc.double("FNum")) ?? 0)
        }
        self.smc = smc
        temperatureKeys = keys
        enumeratedKeys = all
        fanCount = max(fans, 0)
        hid = keys.isEmpty ? try? HIDTemps() : nil
    }

    public func rawTemps() throws -> [(key: String, celsius: Double)] {
        if let smc, !temperatureKeys.isEmpty {
            let temps = temperatureKeys.compactMap { key in
                (try? smc.double(key)).map { (key, $0) }
            }
            // Keys that read at init but all fail now: a transient fault, not "unsupported".
            if temps.isEmpty { throw SamplerError.readFailed("SMC: no temperature key read") }
            return temps
        }
        if let hid { return hid.read() }
        throw SamplerError.unsupported
    }

    public func fans() throws -> [FanReading] {
        guard let smc, fanCount > 0 else { return [] }
        return (0..<fanCount).compactMap { i in
            guard let rpm = try? smc.double("F\(i)Ac") else { return nil }
            return FanReading(index: i, rpm: rpm,
                              min: (try? smc.double("F\(i)Mn")) ?? 0,
                              max: (try? smc.double("F\(i)Mx")) ?? 0)
        }
    }

    /// One read per `powerKeys` entry per tick. Keys that fail to read are skipped.
    /// Read each tick: cheap, and it changes as the system heats and cools.
    public func thermalState() -> ThermalState? { ThermalState(ProcessInfo.processInfo.thermalState) }

    public func power() throws -> [PowerReading] {
        guard let smc else { return [] }
        return SensorClassifier.powerKeys.compactMap { entry in
            (try? smc.double(entry.key)).map { PowerReading(name: entry.name, watts: $0) }
        }
    }

    /// HID readings regardless of SMC, for diagnostics and live tests.
    static func hidTemps() throws -> [(key: String, celsius: Double)] {
        try HIDTemps().read()
    }
}

#endif // !APPSTORE
