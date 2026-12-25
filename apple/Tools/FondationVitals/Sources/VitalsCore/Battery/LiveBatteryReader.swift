import Foundation
import IOKit
import IOKit.ps

public struct LiveBatteryReader: BatteryReader {
    public init() {}

    public static var hasBattery: Bool {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard svc != 0 else { return false }
        IOObjectRelease(svc)
        return true
    }

    public func registry() -> [String: Any]? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              var dict = props?.takeRetainedValue() as? [String: Any] else { return nil }
        if let ps = Self.internalPowerSource() {
            dict[BatterySampler.timeToEmptyKey] = ps[kIOPSTimeToEmptyKey] ?? -1
            dict[BatterySampler.timeToFullKey] = ps[kIOPSTimeToFullChargeKey] ?? -1
        }
        return dict
    }

    /// Keys read from an accessory entry; nothing else (addresses and serials only serve to merge duplicates).
    static let accessoryKeys = ["Product", "BatteryPercent", "BatteryStatusFlags", "IsCharging", "SerialNumber",
                                "DeviceAddress"]

    /// Every service in the registry with a `BatteryPercent` property (Magic Mouse, Keyboard and Trackpad through
    /// AppleDeviceManagementHIDEventService, some game controllers). AirPods are not there: their levels live in
    /// bluetoothd. A walk of the service plane reading one property per entry; the sampler calls it once a minute.
    public func accessoryEntries() -> [[String: Any]] {
        var iter: io_iterator_t = 0
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively),
                                       &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }
        var out: [[String: Any]] = []
        while case let entry = IOIteratorNext(iter), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard IORegistryEntryCreateCFProperty(entry, "BatteryPercent" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() != nil else { continue }
            var d: [String: Any] = [:]
            for key in Self.accessoryKeys {
                if let v = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() { d[key] = v }
            }
            out.append(d)
        }
        return out
    }

    /// The internal battery's power-source description (what pmset -g batt prints).
    static func internalPowerSource() -> [String: Any]? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            return d
        }
        return nil
    }
}
