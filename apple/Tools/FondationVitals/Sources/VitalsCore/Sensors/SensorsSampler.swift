import Foundation

public protocol SensorsReader {
    /// Raw temperatures in Celsius, unfiltered. Key = SMC key or HID product name.
    func rawTemps() throws -> [(key: String, celsius: Double)]
    func fans() throws -> [FanReading]
    /// Raw power rails in watts, unfiltered. Default: none.
    func power() throws -> [PowerReading]
    /// The system thermal state. Default: none.
    func thermalState() -> ThermalState?
}

/// Reads nothing: the sensors reader of Vitals Lite, which has no SMC or HID access.
public struct NoSensorsReader: SensorsReader {
    public init() {}
    public func rawTemps() throws -> [(key: String, celsius: Double)] { [] }
    public func fans() throws -> [FanReading] { [] }
}

public extension SensorsReader {
    func power() throws -> [PowerReading] { [] }
    func thermalState() -> ThermalState? { nil }
}

// The SMC and HID key rules and the sampler are left out of Vitals Lite (APPSTORE), which has no sensors reader.
#if !APPSTORE
public enum SensorClassifier {
    /// SMC keys are four chars starting with "T"; the second char gives the group.
    /// Anything else is a HID product name.
    public static func group(forKey key: String) -> SensorGroup {
        if isSMCKey(key) {
            let second = key.dropFirst().first
            #if arch(x86_64)
            // R22: Intel Macs name CPU and GPU temperatures TC.. and TG.. (untested on hardware).
            if second == "C" { return .cpu }
            if second == "G" { return .gpu }
            #endif
            switch second {
            case "p", "e", "f", "c": return .cpu
            case "g": return .gpu
            case "B": return .battery
            case "H": return .ssd
            case "A": return .ambient
            default: return .soc
            }
        }
        let lower = key.lowercased()
        if lower.contains("battery") { return .battery }
        if lower.contains("nand") { return .ssd }
        return .soc
    }

    public static func displayName(forKey key: String) -> String {
        guard isSMCKey(key) else { return key }
        let label: String
        switch group(forKey: key) {
        case .cpu: label = "CPU"
        case .gpu: label = "GPU"
        case .soc: label = "SoC"
        case .battery: label = "Battery"
        case .ssd: label = "SSD"
        case .ambient: label = "Ambient"
        }
        return "\(label) \(key)"
    }

    /// SMC key prefixes read every tick (ruling R11). Other T keys are enumerated but never
    /// read per tick and never enter a snapshot.
    /// Intel prefixes (TC CPU, TG GPU) are added on x86_64 only (R22).
    #if arch(x86_64)
    public static let allowedPrefixes = ["Tp", "Te", "Tg0", "TB", "TH", "TA", "Ts0", "TC", "TG"]
    #else
    public static let allowedPrefixes = ["Tp", "Te", "Tg0", "TB", "TH", "TA", "Ts0"]
    #endif

    /// SMC power keys (`flt`, watts), read every tick. Separate from `allowedPrefixes`, which
    /// only gates `T` keys. Probed on the M5 Max: PSTR reads; PC0C, PCPC, PG0C and PGPC do not.
    public static let powerKeys: [(key: String, name: String)] = [("PSTR", "System")]

    /// True for allowlisted SMC keys and for every HID name (not an SMC key).
    public static func isAllowed(_ key: String) -> Bool {
        !isSMCKey(key) || allowedPrefixes.contains { key.hasPrefix($0) }
    }

    static func isSMCKey(_ key: String) -> Bool {
        key.utf8.count == 4 && key.first == "T"
    }
}

public final class SensorsSampler: Sampler {
    // Only touched on the engine queue.
    public typealias Value = SensorsSnapshot

    private let reader: SensorsReader

    public init(reader: SensorsReader) {
        self.reader = reader
    }

    public func reset() {}

    public static func isValid(_ celsius: Double) -> Bool {
        celsius.isFinite && celsius > 0 && celsius <= 150
    }

    public func sample(now: UInt64) throws -> SensorsSnapshot? {
        var firstError: Error?
        var raw: [(key: String, celsius: Double)] = []
        var fans: [FanReading] = []
        do { raw = try reader.rawTemps() } catch { firstError = error }
        do { fans = try reader.fans() } catch { firstError = firstError ?? error }

        var power: [PowerReading] = []
        // A failing power read must not fail the sample: temperatures and fans still count.
        if let rails = try? reader.power() {
            power = rails.filter { $0.watts.isFinite && $0.watts >= 0 }
        }

        let temps = raw.filter { Self.isValid($0.celsius) && SensorClassifier.isAllowed($0.key) }.map {
            TempReading(key: $0.key, name: SensorClassifier.displayName(forKey: $0.key),
                        group: SensorClassifier.group(forKey: $0.key), celsius: $0.celsius)
        }
        if temps.isEmpty && fans.isEmpty {
            if case SamplerError.readFailed? = firstError { throw firstError! }
            throw SamplerError.unsupported
        }
        return SensorsSnapshot(temps: temps, fans: fans, power: power, thermal: reader.thermalState())
    }
}
#endif // !APPSTORE
