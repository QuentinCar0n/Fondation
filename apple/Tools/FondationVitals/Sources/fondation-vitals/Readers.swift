import Foundation
import VitalsCore

// The Vitals readers without what the screen does not show.

/// Counters only: no Wi-Fi details and no IP address.
struct TrafficReader: NetworkReader {
    private let live = LiveNetworkReader()
    func counters() throws -> [InterfaceCounters] { try live.counters() }
    func primaryInterface() -> String? { nil }
    func localIP(for _: String) -> String? { nil }
    func localIPv6(for _: String) -> String? { nil }
    func wifi() -> WiFiInfo? { nil }
}

/// Space and activity, without the SMART page.
struct SpaceReader: DiskReader {
    private let live = LiveDiskReader()
    func ioTotals() throws -> DiskIOTotals { try live.ioTotals() }

    /// Without the read-only volumes (mounted disk images): always full, they would look like an
    /// alert. The boot volume is read-only too and stays. A volume that does not know the "important
    /// usage" space (external disks) reads as 0 bytes free there: it gives its plain free space.
    func volumes() -> [VolumeUsage] {
        live.volumes().compactMap { v in
            let values = try? URL(fileURLWithPath: v.path).resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeAvailableCapacityKey])
            if v.path != "/", values?.volumeIsReadOnly == true { return nil }
            guard v.available == 0, let free = values?.volumeAvailableCapacity else { return v }
            return VolumeUsage(name: v.name, path: v.path, total: v.total, available: UInt64(max(0, free)))
        }
    }
}

/// The Mac's own battery, without the accessories.
struct InternalBatteryReader: BatteryReader {
    private let live = LiveBatteryReader()
    func registry() -> [String: Any]? { live.registry() }
}
