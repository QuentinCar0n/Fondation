//! Process and host facts read without spawning a subprocess, and the wall clock.

use std::time::{SystemTime, UNIX_EPOCH};

/// Passive Tailscale IP detection (100.64.0.0/10 CGNAT) via OS `getifaddrs`: ZERO subprocesses.
pub fn detect_tailscale_ip_passive() -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::c_void;
        use std::ptr;

        #[repr(C)]
        struct SockAddr {
            sa_len: u8,
            sa_family: u8,
            sa_data: [u8; 14],
        }
        #[repr(C)]
        struct IfAddrs {
            ifa_next: *mut IfAddrs,
            ifa_name: *const i8,
            ifa_flags: u32,
            ifa_addr: *const SockAddr,
            ifa_netmask: *const SockAddr,
            ifa_dstaddr: *const SockAddr,
            ifa_data: *mut c_void,
        }
        unsafe extern "C" {
            fn getifaddrs(ifap: *mut *mut IfAddrs) -> i32;
            fn freeifaddrs(ifa: *mut IfAddrs);
        }

        let mut head: *mut IfAddrs = ptr::null_mut();
        if unsafe { getifaddrs(&mut head) } != 0 || head.is_null() {
            return None;
        }
        let mut found = None;
        let mut cur = head;
        while !cur.is_null() {
            let ifa = unsafe { &*cur };
            if !ifa.ifa_addr.is_null() {
                let sa = unsafe { &*ifa.ifa_addr };
                // AF_INET == 2 on macOS; IPv4 address bytes are at sa_data[2..6]
                if sa.sa_family == 2 {
                    let a = sa.sa_data[2];
                    let b = sa.sa_data[3];
                    let c = sa.sa_data[4];
                    let d = sa.sa_data[5];
                    // Tailscale CGNAT range: 100.64.0.0/10
                    if a == 100 && (b & 0b1100_0000) == 64 {
                        found = Some(format!("{a}.{b}.{c}.{d}"));
                        break;
                    }
                }
            }
            cur = ifa.ifa_next;
        }
        unsafe { freeifaddrs(head) };
        found
    }
    #[cfg(not(target_os = "macos"))]
    {
        None
    }
}

/// Reads current process RSS in KiB without spawning any subprocess (0% polling overhead).
pub fn current_rss_kb() -> u64 {
    #[cfg(target_os = "macos")]
    {
        use std::mem::MaybeUninit;
        #[repr(C)]
        struct Rusage {
            ru_utime: [i64; 2],
            ru_stime: [i64; 2],
            ru_maxrss: i64,
            _pad: [i64; 13],
        }
        unsafe extern "C" {
            fn getrusage(who: i32, usage: *mut Rusage) -> i32;
        }
        let mut ru = MaybeUninit::<Rusage>::zeroed();
        let rc = unsafe { getrusage(0, ru.as_mut_ptr()) };
        if rc == 0 {
            let ru = unsafe { ru.assume_init() };
            return (ru.ru_maxrss.max(0) as u64) / 1024;
        }
    }
    if let Some(bytes) = fondation_platform::process::memory_bytes(std::process::id()) {
        return bytes / 1024;
    }
    0
}

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

/// The machine's name as the user set it: `HOSTNAME`, `HOST`, then `scutil --get ComputerName`
/// on a Mac, `COMPUTERNAME` then "Windows" on Windows.
pub fn machine_name() -> String {
    std::env::var("HOSTNAME")
        .or_else(|_| std::env::var("HOST"))
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| {
            #[cfg(windows)]
            {
                windows_computer_name(std::env::var("COMPUTERNAME").ok())
            }
            #[cfg(not(windows))]
            {
                std::process::Command::new("scutil")
                    .args(["--get", "ComputerName"])
                    .output()
                    .ok()
                    .and_then(|o| String::from_utf8(o.stdout).ok())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| "This Mac".into())
            }
        })
}

/// Windows: `COMPUTERNAME` (set for every session), else "Windows".
#[cfg(any(windows, test))]
fn windows_computer_name(computer_name: Option<String>) -> String {
    computer_name
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "Windows".into())
}

#[cfg(test)]
mod machine_name_tests {
    #[cfg(windows)]
    #[test]
    fn the_daemons_memory_is_measured_windows() {
        assert!(super::current_rss_kb() > 1024);
    }

    #[test]
    fn windows_machine_name_is_the_computer_name() {
        use super::windows_computer_name as name;
        assert_eq!(name(Some("DESK-7".into())), "DESK-7");
        assert_eq!(name(Some(" ".into())), "Windows");
        assert_eq!(name(None), "Windows");
        #[cfg(windows)]
        if std::env::var("HOSTNAME").is_err() && std::env::var("HOST").is_err() {
            assert_eq!(
                super::machine_name(),
                std::env::var("COMPUTERNAME").unwrap()
            );
        }
    }
}
