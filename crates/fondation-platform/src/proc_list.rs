//! Windows: the running processes, what each one uses, and the free space of a volume, without a
//! child process (`ps` and `df` do not exist there). Elsewhere every call answers `Unsupported`
//! or `None`: Unix callers read `ps`, `df` and `/proc` themselves.

use std::io;
use std::path::Path;

/// One running process.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessInfo {
    pub pid: u32,
    /// 0 when the parent has exited, or when it cannot be checked. Windows keeps the pid of a
    /// parent that is gone, and gives that pid to new processes: a parent that started after its
    /// child is not its parent.
    pub ppid: u32,
    /// Name of the program (`claude.exe`).
    pub exe: String,
    /// `None` when the process may not be opened (another account, a protected process).
    pub usage: Option<Usage>,
}

/// What a process used since it started.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Usage {
    /// Unix time, in milliseconds.
    pub started_ms: i64,
    /// Processor time, user and system.
    pub cpu_ms: u64,
    /// The larger of the working set and the private bytes.
    pub memory_bytes: u64,
    pub read_bytes: u64,
    pub write_bytes: u64,
}

/// Every running process.
pub fn list() -> io::Result<Vec<ProcessInfo>> {
    #[cfg(windows)]
    {
        win::list()
    }
    #[cfg(not(windows))]
    {
        Err(io::ErrorKind::Unsupported.into())
    }
}

/// What process `pid` uses; `None` when it has exited or may not be opened.
pub fn usage(pid: u32) -> Option<Usage> {
    #[cfg(windows)]
    {
        win::usage(pid)
    }
    #[cfg(not(windows))]
    {
        let _ = pid;
        None
    }
}

/// The command line process `pid` was started with.
pub fn command_line(pid: u32) -> Option<String> {
    #[cfg(windows)]
    {
        win::command_line(pid)
    }
    #[cfg(not(windows))]
    {
        let _ = pid;
        None
    }
}

/// Bytes this user can still write on the volume of folder `dir` (quotas included).
pub fn disk_free_bytes(dir: &Path) -> io::Result<u64> {
    #[cfg(windows)]
    {
        win::disk_free_bytes(dir)
    }
    #[cfg(not(windows))]
    {
        let _ = dir;
        Err(io::ErrorKind::Unsupported.into())
    }
}

#[cfg(windows)]
pub(crate) mod win {
    use super::{ProcessInfo, Usage};
    use std::collections::HashMap;
    use std::io;
    use std::mem::{size_of, zeroed};
    use std::path::Path;
    use windows_sys::Win32::Foundation::{
        CloseHandle, FILETIME, HANDLE, INVALID_HANDLE_VALUE, UNICODE_STRING,
    };
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, PROCESSENTRY32W, Process32FirstW, Process32NextW,
        TH32CS_SNAPPROCESS,
    };
    use windows_sys::Win32::System::Threading::{
        GetExitCodeProcess, GetProcessIoCounters, GetProcessTimes, IO_COUNTERS, OpenProcess,
        PROCESS_QUERY_LIMITED_INFORMATION,
    };

    #[link(name = "ntdll")]
    unsafe extern "system" {
        fn NtQueryInformationProcess(
            process: HANDLE,
            class: i32,
            info: *mut std::ffi::c_void,
            len: u32,
            needed: *mut u32,
        ) -> i32;
    }

    /// A process opened to read what it uses, closed on drop.
    struct Opened(HANDLE);

    impl Opened {
        /// `None` when the process has exited or may not be opened.
        fn new(pid: u32) -> Option<Self> {
            const STILL_ACTIVE: u32 = 259;
            // SAFETY: plain integers; the handle is checked, and closed by the drop.
            let h = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
            if h.is_null() {
                return None;
            }
            let opened = Self(h);
            let mut code = 0u32;
            // SAFETY: the handle is open and `code` is ours.
            let ok = unsafe { GetExitCodeProcess(h, &mut code) };
            (ok != 0 && code == STILL_ACTIVE).then_some(opened)
        }
    }

    impl Drop for Opened {
        fn drop(&mut self) {
            // SAFETY: the handle is open and owned by this value.
            unsafe { CloseHandle(self.0) };
        }
    }

    fn ticks(t: FILETIME) -> u64 {
        (u64::from(t.dwHighDateTime) << 32) | u64::from(t.dwLowDateTime)
    }

    /// Every process as (pid, parent pid, program name), the parent as Windows recorded it.
    pub(crate) fn snapshot() -> io::Result<Vec<(u32, u32, String)>> {
        let mut out = Vec::new();
        // SAFETY: the snapshot handle is checked and closed; the entry is ours, sized.
        unsafe {
            let snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
            if snap == INVALID_HANDLE_VALUE {
                return Err(io::Error::last_os_error());
            }
            let mut e: PROCESSENTRY32W = zeroed();
            e.dwSize = size_of::<PROCESSENTRY32W>() as u32;
            let mut ok = Process32FirstW(snap, &mut e);
            while ok != 0 {
                let name = &e.szExeFile;
                let len = name.iter().position(|&c| c == 0).unwrap_or(name.len());
                out.push((
                    e.th32ProcessID,
                    e.th32ParentProcessID,
                    String::from_utf16_lossy(&name[..len]),
                ));
                ok = Process32NextW(snap, &mut e);
            }
            CloseHandle(snap);
        }
        Ok(out)
    }

    pub fn list() -> io::Result<Vec<ProcessInfo>> {
        let rows = snapshot()?;
        let usages: HashMap<u32, Usage> = rows
            .iter()
            .filter_map(|(pid, ..)| Some((*pid, usage(*pid)?)))
            .collect();
        Ok(rows
            .into_iter()
            .map(|(pid, ppid, exe)| {
                let usage = usages.get(&pid).copied();
                let is_parent = usage
                    .zip(usages.get(&ppid))
                    .is_some_and(|(child, parent)| parent.started_ms <= child.started_ms);
                ProcessInfo {
                    pid,
                    ppid: if is_parent { ppid } else { 0 },
                    exe,
                    usage,
                }
            })
            .collect())
    }

    pub fn usage(pid: u32) -> Option<Usage> {
        /// Between 1601 (FILETIME) and 1970, in milliseconds.
        const EPOCH_MS: i64 = 11_644_473_600_000;
        let p = Opened::new(pid)?;
        // SAFETY: the handle is open; every struct is ours.
        let (started, cpu, io) = unsafe {
            let (mut c, mut e, mut k, mut u): (FILETIME, FILETIME, FILETIME, FILETIME) =
                (zeroed(), zeroed(), zeroed(), zeroed());
            let mut io: IO_COUNTERS = zeroed();
            if GetProcessTimes(p.0, &mut c, &mut e, &mut k, &mut u) == 0
                || GetProcessIoCounters(p.0, &mut io) == 0
            {
                return None;
            }
            (ticks(c), ticks(k) + ticks(u), io)
        };
        Some(Usage {
            started_ms: (started / 10_000) as i64 - EPOCH_MS,
            cpu_ms: cpu / 10_000,
            memory_bytes: crate::process::memory_bytes(pid)?,
            read_bytes: io.ReadTransferCount,
            write_bytes: io.WriteTransferCount,
        })
    }

    pub fn command_line(pid: u32) -> Option<String> {
        const PROCESS_COMMAND_LINE_INFORMATION: i32 = 60;
        let p = Opened::new(pid)?;
        // The answer is a UNICODE_STRING followed by its text: a command line has at most 32767
        // characters. `u64` keeps the struct aligned.
        let mut buf = vec![0u64; (size_of::<UNICODE_STRING>() + 2 * 32768) / 8 + 1];
        let mut needed = 0u32;
        // SAFETY: the handle is open and the buffer is ours, with its size in bytes.
        let status = unsafe {
            NtQueryInformationProcess(
                p.0,
                PROCESS_COMMAND_LINE_INFORMATION,
                buf.as_mut_ptr().cast(),
                (buf.len() * 8) as u32,
                &mut needed,
            )
        };
        if status < 0 {
            return None;
        }
        // SAFETY: on success the buffer starts with a UNICODE_STRING whose text is in the buffer.
        let text = unsafe {
            let s = &*buf.as_ptr().cast::<UNICODE_STRING>();
            if s.Buffer.is_null() {
                return None;
            }
            std::slice::from_raw_parts(s.Buffer, usize::from(s.Length) / 2)
        };
        Some(String::from_utf16_lossy(text))
    }

    pub fn disk_free_bytes(dir: &Path) -> io::Result<u64> {
        use std::os::windows::ffi::OsStrExt;
        use windows_sys::Win32::Storage::FileSystem::GetDiskFreeSpaceExW;
        let wide: Vec<u16> = dir.as_os_str().encode_wide().chain([0]).collect();
        let mut free = 0u64;
        // SAFETY: `wide` ends with a zero and `free` is ours; the other two results are optional.
        let ok = unsafe {
            GetDiskFreeSpaceExW(
                wide.as_ptr(),
                &mut free,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        };
        if ok == 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(free)
        }
    }
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;

    #[test]
    fn a_child_is_listed_under_its_parent_with_what_it_uses_windows() {
        let mut child = std::process::Command::new("ping.exe")
            .args(["-n", "60", "127.0.0.1"])
            .stdout(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let rows = list().unwrap();
        let line = command_line(child.id());
        let _ = child.kill();
        let _ = child.wait();
        let row = rows.iter().find(|r| r.pid == child.id()).expect("listed");
        assert_eq!(row.ppid, std::process::id());
        assert!(row.exe.eq_ignore_ascii_case("ping.exe"), "{}", row.exe);
        assert!(row.usage.expect("measured").memory_bytes > 0);
        assert!(line.unwrap().ends_with("-n 60 127.0.0.1"));
        let me = usage(std::process::id()).unwrap();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as i64;
        assert!((now - 3_600_000..=now).contains(&me.started_ms), "{me:?}");
        assert!(usage(child.id()).is_none(), "an ended process has no usage");
    }

    #[test]
    fn the_free_space_of_a_folder_is_read_and_a_missing_one_is_an_error_windows() {
        assert!(disk_free_bytes(&std::env::temp_dir()).unwrap() > 0);
        assert!(disk_free_bytes(&std::env::temp_dir().join("no-such-folder\\x")).is_err());
    }
}
