import Foundation

/// The internal NVMe drive's SMART / Health Information log page (NVMe log 02h), as read without root through
/// the IONVMeFamily SMART plug-in.
public struct SSDHealth: Sendable, Equatable, Encodable {
    /// Critical warning bits; 0 when none is set.
    public var criticalWarning: UInt8
    /// Composite temperature; nil when the drive reports 0 K.
    public var temperatureC: Double?
    /// Percent of spare capacity left, and the threshold under which the drive warns.
    public var availableSpare: Int
    public var spareThreshold: Int
    /// The vendor's wear estimate; may exceed 100.
    public var percentUsed: Int
    /// Bytes read and written by the host (data units of 512,000 bytes).
    public var bytesRead: Double
    public var bytesWritten: Double
    public var powerCycles: Double
    public var powerOnHours: Double
    public var unsafeShutdowns: Double
    public var mediaErrors: Double

    public init(criticalWarning: UInt8 = 0, temperatureC: Double?, availableSpare: Int, spareThreshold: Int,
                percentUsed: Int, bytesRead: Double, bytesWritten: Double, powerCycles: Double, powerOnHours: Double,
                unsafeShutdowns: Double, mediaErrors: Double) {
        self.criticalWarning = criticalWarning
        self.temperatureC = temperatureC
        self.availableSpare = availableSpare
        self.spareThreshold = spareThreshold
        self.percentUsed = percentUsed
        self.bytesRead = bytesRead
        self.bytesWritten = bytesWritten
        self.powerCycles = powerCycles
        self.powerOnHours = powerOnHours
        self.unsafeShutdowns = unsafeShutdowns
        self.mediaErrors = mediaErrors
    }

    /// Life left in percent, 100 minus the wear estimate, never below 0.
    public var healthPercent: Int { Self.health(percentUsed: percentUsed) }

    public static func health(percentUsed: Int) -> Int { max(0, 100 - percentUsed) }

    /// NVMe data unit: 1,000 blocks of 512 bytes.
    public static let dataUnitBytes = 512_000.0

    /// Fields of a 512-byte log page; nil when shorter. Counters are 128-bit little-endian, read as Double.
    public static func parse(_ page: [UInt8]) -> SSDHealth? {
        guard page.count >= 512 else { return nil }
        func u128(_ at: Int) -> Double {
            func u64(_ o: Int) -> UInt64 { (0..<8).reduce(UInt64(0)) { $0 | UInt64(page[o + $1]) << (8 * $1) } }
            return Double(u64(at + 8)) * 0x1p64 + Double(u64(at))
        }
        let kelvin = Int(page[1]) | Int(page[2]) << 8
        return SSDHealth(
            criticalWarning: page[0], temperatureC: kelvin > 0 ? Double(kelvin) - 273.15 : nil,
            availableSpare: Int(page[3]), spareThreshold: Int(page[4]), percentUsed: Int(page[5]),
            bytesRead: u128(32) * dataUnitBytes, bytesWritten: u128(48) * dataUnitBytes,
            powerCycles: u128(112), powerOnHours: u128(128), unsafeShutdowns: u128(144), mediaErrors: u128(160))
    }
}
