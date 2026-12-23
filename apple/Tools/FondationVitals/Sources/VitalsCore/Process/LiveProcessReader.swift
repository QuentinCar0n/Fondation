// Left out of Vitals Lite (APPSTORE): the sandbox hides other processes (proc_listallpids returns 0).
#if !APPSTORE

import Darwin
import Foundation

public struct LiveProcessReader: ProcessReader {
    private let numer: UInt64
    private let denom: UInt64

    public init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        numer = UInt64(tb.numer)
        denom = UInt64(max(tb.denom, 1))
    }

    public func records() -> [ProcessRecord] {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        guard capacity > 64 else { return [] }
        var pids = [pid_t](repeating: 0, count: capacity)
        // The buffer size is in bytes, but the return value is a pid count.
        let count = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        let n = min(Int(count), capacity)

        var out: [ProcessRecord] = []
        out.reserveCapacity(n)
        for pid in pids.prefix(n) where pid > 0 {  // pid 0 is kernel_task
            var ri = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &ri) { p in
                p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard rc == 0 else { continue }  // no permission or already gone
            let ticks = ri.ri_user_time &+ ri.ri_system_time
            out.append(ProcessRecord(
                pid: pid, startTime: ri.ri_proc_start_abstime,
                cpuNanos: ticks &* numer / denom,
                footprint: ri.ri_phys_footprint, name: name(of: pid),
                diskRead: ri.ri_diskio_bytesread, diskWrite: ri.ri_diskio_byteswritten))
        }
        return out
    }

    private func name(of pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 256)
        if proc_name(pid, &buf, UInt32(buf.count)) > 0 {
            let s = String(cString: buf)
            if !s.isEmpty { return s }
        }
        var path = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
            return (String(cString: path) as NSString).lastPathComponent
        }
        return "pid \(pid)"
    }
}

#endif // !APPSTORE
