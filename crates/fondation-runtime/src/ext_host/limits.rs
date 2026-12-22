//! Resource readings of a tier B extension process.

/// Physical memory of `pid` in bytes (`phys_footprint` from `proc_pid_rusage` on macOS, the
/// resident set on Linux, the working set or private bytes on Windows).
/// `None` when the process is gone.
pub fn memory_bytes(pid: u32) -> Option<u64> {
    native::memory_bytes(pid)
}

#[cfg(target_os = "macos")]
mod native {
    /// `struct rusage_info_v2` (sys/resource.h).
    #[repr(C)]
    #[derive(Default)]
    struct RUsageInfoV2 {
        uuid: [u8; 16],
        user_time: u64,
        system_time: u64,
        pkg_idle_wkups: u64,
        interrupt_wkups: u64,
        pageins: u64,
        wired_size: u64,
        resident_size: u64,
        phys_footprint: u64,
        proc_start_abstime: u64,
        proc_exit_abstime: u64,
        child_user_time: u64,
        child_system_time: u64,
        child_pkg_idle_wkups: u64,
        child_interrupt_wkups: u64,
        child_pageins: u64,
        child_elapsed_abstime: u64,
        diskio_bytesread: u64,
        diskio_byteswritten: u64,
    }

    unsafe extern "C" {
        fn proc_pid_rusage(pid: i32, flavor: i32, buffer: *mut RUsageInfoV2) -> i32;
    }

    pub fn memory_bytes(pid: u32) -> Option<u64> {
        let mut r = RUsageInfoV2::default();
        // SAFETY: the buffer is a correctly sized rusage_info_v2; flavor 2 = RUSAGE_INFO_V2.
        let rc = unsafe { proc_pid_rusage(pid as i32, 2, &mut r) };
        (rc == 0).then_some(r.phys_footprint.max(r.resident_size))
    }
}

#[cfg(windows)]
mod native {
    pub fn memory_bytes(pid: u32) -> Option<u64> {
        fondation_platform::process::memory_bytes(pid)
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
mod native {
    pub fn memory_bytes(pid: u32) -> Option<u64> {
        let statm = std::fs::read_to_string(format!("/proc/{pid}/statm")).ok()?;
        let pages: u64 = statm.split_whitespace().nth(1)?.parse().ok()?;
        Some(pages * 4096)
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn reads_own_memory() {
        let bytes = super::memory_bytes(std::process::id()).unwrap();
        assert!(bytes > 1 << 20, "{bytes}");
    }
}
