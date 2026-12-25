import Darwin
import Foundation

public struct LiveCPUReader: CPUReader {
    public init() {}

    public func ticks() throws -> [CoreTicks] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount)
        guard kr == KERN_SUCCESS, let info else {
            throw SamplerError.readFailed("host_processor_info \(kr)")
        }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size))
        }
        let stride = Int(CPU_STATE_MAX)
        return (0..<Int(count)).map { i in
            let base = i * stride
            // The kernel counters are 32-bit and wrap; widen as unsigned.
            func tick(_ state: Int32) -> UInt64 { UInt64(UInt32(bitPattern: info[base + Int(state)])) }
            return CoreTicks(user: tick(CPU_STATE_USER), system: tick(CPU_STATE_SYSTEM),
                             idle: tick(CPU_STATE_IDLE), nice: tick(CPU_STATE_NICE))
        }
    }

    /// Perf levels from sysctl, fastest first. M5 Max: ["Super" 6, "Performance" 12].
    public var levels: [(name: String, count: Int)] {
        var n: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.nperflevels", &n, &size, nil, 0) == 0 else { return [] }
        var out: [(name: String, count: Int)] = []
        for level in 0..<Int(n) {
            var name = [CChar](repeating: 0, count: 64)
            var nameSize = name.count
            var count: Int32 = 0
            size = MemoryLayout<Int32>.size
            guard sysctlbyname("hw.perflevel\(level).name", &name, &nameSize, nil, 0) == 0,
                  sysctlbyname("hw.perflevel\(level).logicalcpu", &count, &size, nil, 0) == 0
            else { return [] }
            out.append((String(cString: name), Int(count)))
        }
        return out
    }

    public func loadAverage() -> LoadAverage {
        var l = [Double](repeating: 0, count: 3)
        guard getloadavg(&l, 3) == 3 else { return LoadAverage(one: 0, five: 0, fifteen: 0) }
        return LoadAverage(one: l[0], five: l[1], fifteen: l[2])
    }

    public func bootTime() -> Date {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 else { return Date() }
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec) + TimeInterval(tv.tv_usec) / 1e6)
    }
}
