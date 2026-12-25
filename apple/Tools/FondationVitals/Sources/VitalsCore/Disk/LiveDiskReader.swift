import Foundation
import IOKit

public struct LiveDiskReader: DiskReader {
    public init() {}

    public func volumes() -> [VolumeUsage] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else { return [] }
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  let total = values.volumeTotalCapacity, total > 0 else { return nil }
            // Important usage matches what Finder shows (counts purgeable space as free).
            let available = values.volumeAvailableCapacityForImportantUsage ?? 0
            return VolumeUsage(
                name: values.volumeName ?? url.lastPathComponent,
                path: url.path,
                total: UInt64(total),
                available: UInt64(max(0, available)))
        }
    }

    public func ioTotals() throws -> DiskIOTotals {
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator)
        guard kr == KERN_SUCCESS else { throw SamplerError.readFailed("IOServiceGetMatchingServices \(kr)") }
        defer { IOObjectRelease(iterator) }

        var read: UInt64 = 0, write: UInt64 = 0
        var readOps: UInt64?, writeOps: UInt64?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(
                service, "Statistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
            else { continue }
            read &+= (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            write &+= (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            if let n = (stats["Operations (Read)"] as? NSNumber)?.uint64Value { readOps = (readOps ?? 0) &+ n }
            if let n = (stats["Operations (Write)"] as? NSNumber)?.uint64Value { writeOps = (writeOps ?? 0) &+ n }
        }
        return DiskIOTotals(read: read, write: write, readOps: readOps, writeOps: writeOps)
    }

    // Vitals Lite (APPSTORE) leaves the SMART plug-in out (private, guideline 2.5.1): the protocol's default
    // `smartLogPage()` returns nil and the disk panel shows no health.
    #if !APPSTORE
    /// The NVMe SMART plug-in (`NVMeSMARTLib.plugin`, the route smartmontools takes on macOS) on the internal
    /// drive's `IONVMeBlockStorageDevice`: no root needed.
    public func smartLogPage() -> [UInt8]? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IONVMeBlockStorageDevice"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            let protocolInfo = IORegistryEntryCreateCFProperty(
                service, "Protocol Characteristics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
            guard protocolInfo?["Physical Interconnect Location"] as? String == "Internal",
                  IORegistryEntryCreateCFProperty(service, "NVMe SMART Capable" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? Bool == true
            else { continue }
            return Self.readSMART(service)
        }
        return nil
    }

    /// kIONVMeSMARTUserClientTypeID and kIONVMeSMARTInterfaceID (IONVMeFamily, as declared by smartmontools).
    private static var smartType: CFUUID { CFUUIDGetConstantUUIDWithBytes(
        nil, 0xAA, 0x0F, 0xA6, 0xF9, 0xC2, 0xD6, 0x45, 0x7F, 0xB1, 0x0B, 0x59, 0xA1, 0x32, 0x53, 0x29, 0x2F)! }
    private static var smartInterface: CFUUID { CFUUIDGetConstantUUIDWithBytes(
        nil, 0xCC, 0xD1, 0xDB, 0x19, 0xFD, 0x9A, 0x4D, 0xAF, 0xBF, 0x95, 0x12, 0x45, 0x4B, 0x23, 0x0A, 0xB6)! }
    /// kIOCFPlugInInterfaceID: a C macro, not imported.
    private static var plugInInterface: CFUUID { CFUUIDGetConstantUUIDWithBytes(
        nil, 0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4, 0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F)! }

    private static func readSMART(_ service: io_service_t) -> [UInt8]? {
        var plugin: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        guard IOCreatePlugInInterfaceForService(service, smartType, plugInInterface, &plugin, &score) == KERN_SUCCESS,
              let plugin, let vtable = plugin.pointee?.pointee else { return nil }
        defer { IODestroyPlugInInterface(plugin) }
        var raw: LPVOID?
        guard vtable.QueryInterface(plugin, CFUUIDGetUUIDBytes(smartInterface), &raw) == S_OK, let raw else { return nil }
        // IONVMeSMARTInterface: IUnknown's four pointers, UInt16 version and revision (padded to 8 bytes), then
        // SMARTReadData(self, page) at byte 40. Release is IUnknown's fourth slot, at byte 24.
        typealias ReadData = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> IOReturn
        typealias Release = @convention(c) (UnsafeMutableRawPointer?) -> UInt32
        let functions = raw.load(as: UnsafeRawPointer.self)
        defer { _ = functions.load(fromByteOffset: 24, as: Release.self)(raw) }
        var page = [UInt8](repeating: 0, count: 512)
        let status = page.withUnsafeMutableBytes { functions.load(fromByteOffset: 40, as: ReadData.self)(raw, $0.baseAddress) }
        return status == kIOReturnSuccess ? page : nil
    }
    #endif
}
