import Darwin
import Foundation

public struct LiveMemoryReader: MemoryReader {
    public init() {}

    public func counts() throws -> VMCounts {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { throw SamplerError.readFailed("host_statistics64 \(kr)") }

        // vm_kernel_page_size is a mutable C global (rejected by Swift 6 strict concurrency);
        // host_page_size returns the same value for a native process.
        var pageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS else {
            throw SamplerError.readFailed("host_page_size")
        }

        var total: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        guard sysctlbyname("hw.memsize", &total, &size, nil, 0) == 0 else {
            throw SamplerError.readFailed("hw.memsize")
        }

        var level: Int32 = 1
        size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) != 0 { level = 1 }

        var swap = xsw_usage()
        size = MemoryLayout<xsw_usage>.size
        let haveSwap = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0

        return VMCounts(
            pageSize: UInt64(pageSize), total: total,
            free: UInt64(stats.free_count), active: UInt64(stats.active_count),
            inactive: UInt64(stats.inactive_count), speculative: UInt64(stats.speculative_count),
            wired: UInt64(stats.wire_count), compressor: UInt64(stats.compressor_page_count),
            internalPages: UInt64(stats.internal_page_count),
            externalPages: UInt64(stats.external_page_count),
            purgeable: UInt64(stats.purgeable_count),
            pressureLevel: Int(level),
            swapUsed: haveSwap ? swap.xsu_used : 0, swapTotal: haveSwap ? swap.xsu_total : 0,
            pageins: UInt64(stats.pageins), pageouts: UInt64(stats.pageouts))
    }
}
