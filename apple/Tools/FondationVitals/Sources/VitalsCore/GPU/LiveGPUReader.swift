import Foundation
import IOKit

public struct LiveGPUReader: GPUReader {
    public init() {}

    public func performanceStatistics() -> [[String: Any]] {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iter) }
        var out: [[String: Any]] = []
        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            if let v = IORegistryEntryCreateCFProperty(svc, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue(), let d = v as? [String: Any] {
                out.append(d)
            }
        }
        return out
    }
}
