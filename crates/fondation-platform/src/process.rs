//! Process trees: start a child so that it and everything it spawns can be interrupted or killed
//! together. Unix uses a process group; Windows uses a Job Object (kill-on-close) plus a new
//! console process group for Ctrl+Break.
//!
//! The entry points are [`spawn_tree`] (tokio) and [`spawn_tree_std`] (std). They prepare the
//! command, spawn it and attach the tree in one step, so a child can never be left suspended
//! (Windows starts it suspended and only resumes it once it is inside the Job Object). If the
//! attach fails the child is terminated before the error is returned.
//!
//! On Windows the creation flags of the command are overwritten (neither std nor tokio lets us
//! read the existing ones): `CREATE_NEW_PROCESS_GROUP | CREATE_SUSPENDED`, plus
//! `CREATE_NO_WINDOW` when the daemon has no console. Other creation flags set by the caller are
//! lost.
//!
//! Graceful stop on Windows exists only through [`ProcessTree::interrupt`] on a tree created by
//! these functions; [`signal_pid`] with `graceful = true` is `Unsupported` there.

use std::io;

/// What [`ProcessTree::interrupt`] did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InterruptOutcome {
    /// A graceful signal was delivered (SIGTERM, or Ctrl+Break on Windows).
    Signalled,
    /// Windows only: no console to deliver Ctrl+Break to (or it was rejected), so the whole tree
    /// was terminated instead.
    Killed,
}

#[cfg(windows)]
fn tree_flags() -> u32 {
    use windows_sys::Win32::System::Threading::{
        CREATE_NEW_PROCESS_GROUP, CREATE_NO_WINDOW, CREATE_SUSPENDED,
    };
    let mut flags = CREATE_NEW_PROCESS_GROUP | CREATE_SUSPENDED;
    if !win::has_console() {
        flags |= CREATE_NO_WINDOW;
    }
    flags
}

/// Prepare a command so its process becomes the root of a killable tree.
trait CommandExtTree {
    fn new_process_tree(&mut self) -> &mut Self;
}

impl CommandExtTree for std::process::Command {
    fn new_process_tree(&mut self) -> &mut Self {
        #[cfg(unix)]
        {
            std::os::unix::process::CommandExt::process_group(self, 0);
        }
        #[cfg(windows)]
        {
            std::os::windows::process::CommandExt::creation_flags(self, tree_flags());
        }
        self
    }
}

impl CommandExtTree for tokio::process::Command {
    fn new_process_tree(&mut self) -> &mut Self {
        #[cfg(unix)]
        {
            self.process_group(0);
        }
        #[cfg(windows)]
        {
            self.creation_flags(tree_flags());
        }
        self
    }
}

/// Spawn `cmd` as the root of a process tree. Must be called from within a tokio runtime.
pub fn spawn_tree(
    cmd: &mut tokio::process::Command,
) -> io::Result<(tokio::process::Child, ProcessTree)> {
    cmd.new_process_tree();
    let mut child = cmd.spawn()?;
    let attached = match (child.id(), raw_handle_tokio(&child)) {
        (Some(pid), Some(h)) => ProcessTree::attach_raw(pid, h),
        _ => Err(io::Error::other("child already reaped")),
    };
    match attached {
        Ok(tree) => Ok((child, tree)),
        Err(e) => {
            let _ = child.start_kill();
            Err(e)
        }
    }
}

/// Spawn `cmd` as the root of a process tree (std flavour).
pub fn spawn_tree_std(
    cmd: &mut std::process::Command,
) -> io::Result<(std::process::Child, ProcessTree)> {
    cmd.new_process_tree();
    let mut child = cmd.spawn()?;
    match ProcessTree::attach_raw(child.id(), raw_handle_std(&child)) {
        Ok(tree) => Ok((child, tree)),
        Err(e) => {
            let _ = child.kill();
            let _ = child.wait();
            Err(e)
        }
    }
}

/// Windows: starts a program that must outlive this one (an editor), without a console window and
/// outside the job of the launcher, which ends with it. `spawn` gets the creation flags. An outer
/// job that lets nothing leave refuses the first try: a plain start then.
#[cfg(windows)]
pub fn spawn_apart<T>(mut spawn: impl FnMut(u32) -> io::Result<T>) -> io::Result<T> {
    use windows_sys::Win32::System::Threading::{CREATE_BREAKAWAY_FROM_JOB, CREATE_NO_WINDOW};
    match spawn(CREATE_NO_WINDOW | CREATE_BREAKAWAY_FROM_JOB) {
        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => spawn(CREATE_NO_WINDOW),
        done => done,
    }
}

/// Windows: lets Ctrl+C reach this process again and, by inheritance, every process it starts
/// afterwards. A process created with `CREATE_NEW_PROCESS_GROUP` (as [`spawn_tree_std`] starts
/// the daemon) ignores Ctrl+C, and so does each child it starts: Ctrl+C was dead in the app's
/// terminals. Call before any child starts. With `swallow`, a last console handler also takes
/// Ctrl+C and Ctrl+Break, so one sent to the whole console (`GenerateConsoleCtrlEvent` with
/// group 0) does not end this process; close, logoff and shutdown still go to the next handler.
/// Elsewhere: nothing.
pub fn accept_ctrl_c(swallow: bool) -> io::Result<()> {
    #[cfg(windows)]
    {
        win::accept_ctrl_c(swallow)
    }
    #[cfg(not(windows))]
    {
        let _ = swallow;
        Ok(())
    }
}

/// One ancestor of this process: its pid and executable name (`fondationd-launcher.exe`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ancestor {
    pub pid: u32,
    pub exe: String,
}

/// Windows: the parent of this process, its parent, and so on (one Toolhelp snapshot). A parent
/// created after its child holds a reused pid: the walk stops there, as at a parent that has
/// exited or cannot be opened. Elsewhere: empty.
pub fn ancestors() -> io::Result<Vec<Ancestor>> {
    #[cfg(windows)]
    {
        win::ancestors()
    }
    #[cfg(not(windows))]
    {
        Ok(Vec::new())
    }
}

/// The full image path of process `pid` while it runs (Windows), `None` when it has exited,
/// cannot be opened, or elsewhere.
pub fn live_image(pid: u32) -> Option<std::path::PathBuf> {
    #[cfg(windows)]
    {
        win::live_image(pid)
    }
    #[cfg(not(windows))]
    {
        let _ = pid;
        None
    }
}

/// Memory of process `pid` in bytes on Windows: the larger of its working set and its private
/// bytes. `None` when it has exited or cannot be opened, and elsewhere (Unix callers read
/// `/proc` or `proc_pid_rusage` themselves).
pub fn memory_bytes(pid: u32) -> Option<u64> {
    #[cfg(windows)]
    {
        win::memory_bytes(pid)
    }
    #[cfg(not(windows))]
    {
        let _ = pid;
        None
    }
}

#[cfg(windows)]
type RawHandle = *mut std::ffi::c_void;
#[cfg(not(windows))]
type RawHandle = usize;

fn raw_handle_tokio(child: &tokio::process::Child) -> Option<RawHandle> {
    #[cfg(windows)]
    {
        child.raw_handle()
    }
    #[cfg(not(windows))]
    {
        let _ = child;
        Some(0)
    }
}

fn raw_handle_std(child: &std::process::Child) -> RawHandle {
    #[cfg(windows)]
    {
        std::os::windows::io::AsRawHandle::as_raw_handle(child)
    }
    #[cfg(not(windows))]
    {
        let _ = child;
        0
    }
}

/// Handle on a spawned process tree. On Windows, dropping it closes the Job Object, which kills
/// every process still in the tree. On Unix, dropping does nothing (use `kill`).
pub struct ProcessTree {
    #[cfg(unix)]
    pgid: i32,
    #[cfg(windows)]
    job: usize,
    #[cfg(windows)]
    pid: u32,
}

#[cfg(unix)]
impl ProcessTree {
    fn attach_raw(pid: u32, _handle: RawHandle) -> io::Result<ProcessTree> {
        check_pid(pid)?;
        Ok(ProcessTree { pgid: pid as i32 })
    }

    /// Take over an already running process as the root of a tree. On Unix the tree is the
    /// process group `pid` leads; a process that is not a group leader is rejected with
    /// `InvalidInput`.
    pub fn adopt(pid: u32) -> io::Result<ProcessTree> {
        check_pid(pid)?;
        // SAFETY: takes and returns plain numbers.
        let pgid = unsafe { libc::getpgid(pid as i32) };
        if pgid < 0 {
            return Err(io::Error::last_os_error());
        }
        if pgid != pid as i32 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("pid {pid} is not a process group leader"),
            ));
        }
        Ok(ProcessTree { pgid })
    }

    /// SIGTERM to the whole group.
    pub fn interrupt(&self) -> io::Result<InterruptOutcome> {
        self.signal(libc::SIGTERM)?;
        Ok(InterruptOutcome::Signalled)
    }

    /// SIGKILL to the whole group.
    pub fn kill(&self) -> io::Result<()> {
        self.signal(libc::SIGKILL)
    }

    /// True while any process of the group still exists (zombies count until reaped).
    pub fn is_alive(&self) -> bool {
        // SAFETY: plain numbers; signal 0 only asks whether the group exists.
        unsafe { libc::kill(-self.pgid, 0) == 0 }
    }

    /// Lets the tree go without ending it. Nothing to do on Unix (dropping never kills).
    pub fn release(self) -> io::Result<()> {
        Ok(())
    }

    fn signal(&self, sig: i32) -> io::Result<()> {
        // SAFETY: plain numbers; `check_pid` kept 0 and 1 out, so the group is the child's.
        if unsafe { libc::kill(-self.pgid, sig) } == 0 {
            return Ok(());
        }
        let e = io::Error::last_os_error();
        // The group is already gone: nothing left to signal.
        if e.raw_os_error() == Some(libc::ESRCH) {
            Ok(())
        } else {
            Err(e)
        }
    }
}

fn check_pid(pid: u32) -> io::Result<()> {
    if pid <= 1 || pid > i32::MAX as u32 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("refusing to signal pid {pid}"),
        ));
    }
    Ok(())
}

/// Signal a single process by PID: `graceful` asks it to stop (SIGTERM), otherwise it is killed.
/// PIDs 0 and 1 and anything above `i32::MAX` are rejected with `InvalidInput`. On Windows a
/// graceful signal by PID is `Unsupported` (Ctrl+Break addresses process groups, not PIDs); use
/// [`ProcessTree::interrupt`] instead.
pub fn signal_pid(pid: u32, graceful: bool) -> io::Result<()> {
    check_pid(pid)?;
    #[cfg(unix)]
    {
        let sig = if graceful {
            libc::SIGTERM
        } else {
            libc::SIGKILL
        };
        // SAFETY: plain numbers, `pid` checked above.
        if unsafe { libc::kill(pid as i32, sig) } == 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }
    #[cfg(windows)]
    {
        if graceful {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "graceful stop by pid is not supported on Windows",
            ));
        }
        win::kill_pid(pid)
    }
}

#[cfg(windows)]
impl ProcessTree {
    fn attach_raw(pid: u32, handle: RawHandle) -> io::Result<ProcessTree> {
        win::attach(pid, handle)
    }

    /// Take over an already running process as the root of a tree: it is put in a new
    /// kill-on-close Job Object, and every process it starts from then on (detached ones
    /// included, unless they break away from the job) belongs to the tree. Processes it started
    /// before the call are not covered. On failure the process is left running.
    pub fn adopt(pid: u32) -> io::Result<ProcessTree> {
        check_pid(pid)?;
        win::adopt(pid)
    }

    /// Ctrl+Break to the child's process group. Needs a console shared with the child; when the
    /// daemon has none, or the call is rejected, the tree is terminated instead and
    /// `InterruptOutcome::Killed` says so.
    pub fn interrupt(&self) -> io::Result<InterruptOutcome> {
        if win::has_console() && win::ctrl_break(self.pid).is_ok() {
            return Ok(InterruptOutcome::Signalled);
        }
        self.kill()?;
        Ok(InterruptOutcome::Killed)
    }

    /// A process of the tree may start one outside of it ([`spawn_apart`]). Every other one stays
    /// in the tree.
    pub fn allow_apart(&self) -> io::Result<()> {
        win::set_limits(
            self.job,
            win::JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | win::JOB_OBJECT_LIMIT_BREAKAWAY_OK,
        )
    }

    /// TerminateJobObject: ends every process in the tree.
    pub fn kill(&self) -> io::Result<()> {
        win::terminate_job(self.job)
    }

    /// True while the Job Object still holds a running process.
    pub fn is_alive(&self) -> bool {
        win::active_processes(self.job).is_some_and(|n| n > 0)
    }

    /// Lets the tree go without ending it: the job stops being kill-on-close, then its handle
    /// closes; the processes left in it run on. On error the tree is killed by the drop.
    pub fn release(self) -> io::Result<()> {
        win::set_limits(self.job, 0)
    }
}

#[cfg(windows)]
impl Drop for ProcessTree {
    fn drop(&mut self) {
        // Closing the last handle triggers JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE.
        win::close(self.job);
    }
}

#[cfg(windows)]
mod win {
    use super::{ProcessTree, RawHandle};
    use std::io;
    use std::mem::{size_of, zeroed};
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::System::Console::{
        CTRL_BREAK_EVENT, GenerateConsoleCtrlEvent, GetConsoleProcessList,
    };
    use windows_sys::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JOBOBJECT_BASIC_ACCOUNTING_INFORMATION,
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectBasicAccountingInformation,
        JobObjectExtendedLimitInformation, QueryInformationJobObject, SetInformationJobObject,
        TerminateJobObject,
    };
    pub use windows_sys::Win32::System::JobObjects::{
        JOB_OBJECT_LIMIT_BREAKAWAY_OK, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    };
    use windows_sys::Win32::System::Threading::{
        OpenProcess, PROCESS_SET_QUOTA, PROCESS_TERMINATE, TerminateProcess,
    };

    #[link(name = "ntdll")]
    unsafe extern "system" {
        fn NtResumeProcess(process: HANDLE) -> i32;
    }

    fn last() -> io::Error {
        io::Error::last_os_error()
    }

    /// Create a kill-on-close job and put `process` in it. On failure nothing is left open and
    /// the process is untouched.
    ///
    /// # Safety
    /// `process` must be a valid handle with `PROCESS_SET_QUOTA | PROCESS_TERMINATE` access.
    unsafe fn kill_on_close_job(process: HANDLE) -> io::Result<HANDLE> {
        // SAFETY: `process` is valid (the caller's promise); the job is checked before use and
        // closed on failure; `info` is ours, given with its size.
        unsafe {
            let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
            if job.is_null() {
                return Err(last());
            }
            let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = zeroed();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            let ok = SetInformationJobObject(
                job,
                JobObjectExtendedLimitInformation,
                &info as *const _ as *const _,
                size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            );
            if ok == 0 || AssignProcessToJobObject(job, process) == 0 {
                let e = last();
                CloseHandle(job);
                return Err(e);
            }
            Ok(job)
        }
    }

    /// Put an already running process in a new kill-on-close job (no resume).
    pub fn adopt(pid: u32) -> io::Result<ProcessTree> {
        // SAFETY: the handle is checked, has the two rights the job needs, and is closed.
        unsafe {
            let process = OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, 0, pid);
            if process.is_null() {
                return Err(last());
            }
            let job = kill_on_close_job(process);
            CloseHandle(process);
            Ok(ProcessTree {
                job: job? as usize,
                pid,
            })
        }
    }

    /// Put the suspended child in a new kill-on-close job, then resume it. On failure the child
    /// is terminated.
    pub fn attach(pid: u32, process: RawHandle) -> io::Result<ProcessTree> {
        let process = process as HANDLE;
        // SAFETY: the handle of a child the caller holds, with every right; the job is ours, and
        // on failure closed once.
        unsafe {
            let job = match kill_on_close_job(process) {
                Ok(job) => job,
                Err(e) => {
                    TerminateProcess(process, 1);
                    return Err(e);
                }
            };
            let status = NtResumeProcess(process);
            if status < 0 {
                let e =
                    io::Error::other(format!("NtResumeProcess failed (NTSTATUS {status:#010x})"));
                TerminateJobObject(job, 1);
                CloseHandle(job);
                return Err(e);
            }
            Ok(ProcessTree {
                job: job as usize,
                pid,
            })
        }
    }

    pub fn has_console() -> bool {
        let mut pids = [0u32; 1];
        // SAFETY: the buffer holds the one entry announced.
        unsafe { GetConsoleProcessList(pids.as_mut_ptr(), 1) != 0 }
    }

    pub fn ctrl_break(pid: u32) -> io::Result<()> {
        // SAFETY: takes plain numbers.
        if unsafe { GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid) } == 0 {
            Err(last())
        } else {
            Ok(())
        }
    }

    /// Gives `job` these limits (`JOB_OBJECT_LIMIT_*`) and no other.
    pub fn set_limits(job: usize, limits: u32) -> io::Result<()> {
        // SAFETY: the job of a live `ProcessTree`; `info` is ours, given with its size.
        unsafe {
            let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = zeroed();
            info.BasicLimitInformation.LimitFlags = limits;
            let ok = SetInformationJobObject(
                job as HANDLE,
                JobObjectExtendedLimitInformation,
                &info as *const _ as *const _,
                size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            );
            if ok == 0 { Err(last()) } else { Ok(()) }
        }
    }

    pub fn terminate_job(job: usize) -> io::Result<()> {
        // SAFETY: the job of a live `ProcessTree`, open until it is dropped.
        if unsafe { TerminateJobObject(job as HANDLE, 1) } == 0 {
            Err(last())
        } else {
            Ok(())
        }
    }

    pub fn active_processes(job: usize) -> Option<u32> {
        // SAFETY: the job of a live `ProcessTree`; `info` is ours, given with its size.
        unsafe {
            let mut info: JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = zeroed();
            let ok = QueryInformationJobObject(
                job as HANDLE,
                JobObjectBasicAccountingInformation,
                &mut info as *mut _ as *mut _,
                size_of::<JOBOBJECT_BASIC_ACCOUNTING_INFORMATION>() as u32,
                std::ptr::null_mut(),
            );
            (ok != 0).then_some(info.ActiveProcesses)
        }
    }

    pub fn close(job: usize) {
        // SAFETY: called once, by the drop of the `ProcessTree` that owns the handle.
        unsafe {
            CloseHandle(job as HANDLE);
        }
    }

    /// Returns TRUE (handled) for Ctrl+C and Ctrl+Break only.
    unsafe extern "system" fn swallow_ctrl_c(ctrl: u32) -> i32 {
        use windows_sys::Win32::System::Console::CTRL_C_EVENT;
        i32::from(ctrl == CTRL_C_EVENT || ctrl == CTRL_BREAK_EVENT)
    }

    pub fn accept_ctrl_c(swallow: bool) -> io::Result<()> {
        use windows_sys::Win32::System::Console::SetConsoleCtrlHandler;
        // SAFETY: a null routine with FALSE only clears the "ignore Ctrl+C" flag; the routine
        // registered next is a plain function that lives as long as the process.
        unsafe {
            if SetConsoleCtrlHandler(None, 0) == 0 {
                return Err(last());
            }
            if swallow && SetConsoleCtrlHandler(Some(swallow_ctrl_c), 1) == 0 {
                return Err(last());
            }
        }
        Ok(())
    }

    /// Creation time of `pid` (FILETIME as u64), `None` when it cannot be opened.
    fn creation_time(pid: u32) -> Option<u64> {
        use windows_sys::Win32::Foundation::FILETIME;
        use windows_sys::Win32::System::Threading::{
            GetProcessTimes, PROCESS_QUERY_LIMITED_INFORMATION,
        };
        // SAFETY: the handle is checked and closed; the FILETIMEs are ours.
        unsafe {
            let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if h.is_null() {
                return None;
            }
            let (mut c, mut e, mut k, mut u): (FILETIME, FILETIME, FILETIME, FILETIME) =
                (zeroed(), zeroed(), zeroed(), zeroed());
            let ok = GetProcessTimes(h, &mut c, &mut e, &mut k, &mut u);
            CloseHandle(h);
            (ok != 0).then(|| (u64::from(c.dwHighDateTime) << 32) | u64::from(c.dwLowDateTime))
        }
    }

    pub fn ancestors() -> io::Result<Vec<super::Ancestor>> {
        // pid -> (parent pid, exe name)
        let table: std::collections::HashMap<u32, (u32, String)> =
            crate::proc_list::win::snapshot()?
                .into_iter()
                .map(|(pid, ppid, exe)| (pid, (ppid, exe)))
                .collect();
        let me = std::process::id();
        let mut out = Vec::new();
        let mut pid = me;
        let Some(mut child_start) = creation_time(pid) else {
            return Ok(out);
        };
        for _ in 0..64 {
            let Some(&(ppid, _)) = table.get(&pid) else {
                break;
            };
            if ppid == 0 || ppid == pid {
                break;
            }
            let (Some((_, exe)), Some(start)) = (table.get(&ppid), creation_time(ppid)) else {
                break;
            };
            // Created after its "child": the parent exited and its pid went to a new process.
            if start > child_start {
                break;
            }
            out.push(super::Ancestor {
                pid: ppid,
                exe: exe.clone(),
            });
            pid = ppid;
            child_start = start;
        }
        Ok(out)
    }

    pub fn live_image(pid: u32) -> Option<std::path::PathBuf> {
        use std::os::windows::ffi::OsStringExt;
        use windows_sys::Win32::System::Threading::{
            GetExitCodeProcess, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
            QueryFullProcessImageNameW,
        };
        const STILL_ACTIVE: u32 = 259;
        // SAFETY: the handle is checked and closed; the buffer and its size are ours.
        unsafe {
            let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if h.is_null() {
                return None;
            }
            let mut code = 0u32;
            let alive = GetExitCodeProcess(h, &mut code) != 0 && code == STILL_ACTIVE;
            let mut buf = vec![0u16; 32768];
            let mut len = buf.len() as u32;
            let ok = QueryFullProcessImageNameW(h, PROCESS_NAME_WIN32, buf.as_mut_ptr(), &mut len);
            CloseHandle(h);
            (alive && ok != 0).then(|| std::ffi::OsString::from_wide(&buf[..len as usize]).into())
        }
    }

    pub fn memory_bytes(pid: u32) -> Option<u64> {
        use windows_sys::Win32::System::ProcessStatus::{
            K32GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS, PROCESS_MEMORY_COUNTERS_EX,
        };
        use windows_sys::Win32::System::Threading::{
            GetExitCodeProcess, PROCESS_QUERY_LIMITED_INFORMATION,
        };
        const STILL_ACTIVE: u32 = 259;
        // SAFETY: the handle is checked and closed; the counters struct is ours, sized in `cb`.
        unsafe {
            let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if h.is_null() {
                return None;
            }
            let mut code = 0u32;
            let alive = GetExitCodeProcess(h, &mut code) != 0 && code == STILL_ACTIVE;
            let mut c: PROCESS_MEMORY_COUNTERS_EX = std::mem::zeroed();
            c.cb = size_of::<PROCESS_MEMORY_COUNTERS_EX>() as u32;
            let ok = K32GetProcessMemoryInfo(
                h,
                (&mut c as *mut PROCESS_MEMORY_COUNTERS_EX).cast::<PROCESS_MEMORY_COUNTERS>(),
                c.cb,
            );
            CloseHandle(h);
            (alive && ok != 0).then(|| c.WorkingSetSize.max(c.PrivateUsage) as u64)
        }
    }

    pub fn kill_pid(pid: u32) -> io::Result<()> {
        // SAFETY: the handle is checked, has the right to end the process, and is closed.
        unsafe {
            let h = OpenProcess(PROCESS_TERMINATE, 0, pid);
            if h.is_null() {
                return Err(last());
            }
            let ok = TerminateProcess(h, 1);
            let e = last();
            CloseHandle(h);
            if ok == 0 { Err(e) } else { Ok(()) }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Stdio;
    use std::time::Duration;
    use tokio::io::{AsyncBufReadExt, BufReader};

    #[cfg(windows)]
    const GRANDCHILD_SCRIPT: &str = "$p = Start-Process -PassThru -WindowStyle Hidden ping.exe -ArgumentList '-n','120','127.0.0.1'; Write-Output $p.Id; Start-Sleep 120";
    #[cfg(not(windows))]
    const GRANDCHILD_SCRIPT: &str = "sleep 120 & echo $!; wait";

    fn pid_alive(pid: u32) -> bool {
        #[cfg(windows)]
        // SAFETY: the handle is checked and closed; the exit code is ours.
        unsafe {
            use windows_sys::Win32::Foundation::CloseHandle;
            use windows_sys::Win32::System::Threading::{
                GetExitCodeProcess, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION,
            };
            let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if h.is_null() {
                return false;
            }
            let mut code = 0u32;
            let ok = GetExitCodeProcess(h, &mut code);
            CloseHandle(h);
            ok != 0 && code == 259
        }
        #[cfg(not(windows))]
        {
            let out = std::process::Command::new("ps")
                .args(["-o", "stat=", "-p", &pid.to_string()])
                .output()
                .unwrap();
            let s = String::from_utf8_lossy(&out.stdout);
            let s = s.trim();
            !s.is_empty() && !s.starts_with('Z')
        }
    }

    async fn wait_until(mut f: impl FnMut() -> bool) -> bool {
        for _ in 0..100 {
            if f() {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        f()
    }

    async fn spawn_script(script: &str) -> (tokio::process::Child, ProcessTree, u32) {
        let mut cmd: tokio::process::Command = crate::shell::script_command(script).into();
        cmd.stdout(Stdio::piped())
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(false);
        let (mut child, tree) = spawn_tree(&mut cmd).unwrap();
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let line = tokio::time::timeout(Duration::from_secs(20), lines.next_line())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let grandchild: u32 = line.trim().parse().unwrap();
        // keep the pipe open so the child is not killed by a broken pipe
        std::mem::forget(lines);
        (child, tree, grandchild)
    }

    #[tokio::test]
    async fn kill_tree_kills_grandchildren() {
        let (mut child, tree, grandchild) = spawn_script(GRANDCHILD_SCRIPT).await;
        let pid = child.id().unwrap();
        assert!(pid_alive(pid) && pid_alive(grandchild));
        assert!(tree.is_alive());
        tree.kill().unwrap();
        tokio::time::timeout(Duration::from_secs(10), child.wait())
            .await
            .unwrap()
            .unwrap();
        assert!(
            wait_until(|| !pid_alive(grandchild)).await,
            "grandchild survived"
        );
        assert!(wait_until(|| !tree.is_alive()).await);
    }

    // PowerShell ignores Ctrl+Break when non-interactive, so on Windows the interrupted child is
    // `sort.exe` blocked on stdin, which dies on the default Ctrl+Break handler.
    #[tokio::test]
    async fn interrupt_lets_child_exit() {
        let mut cmd: tokio::process::Command = if cfg!(windows) {
            tokio::process::Command::new("sort.exe")
        } else {
            crate::shell::script_command("sleep 120").into()
        };
        cmd.stdin(Stdio::piped()).stdout(Stdio::null());
        let (mut child, tree) = spawn_tree(&mut cmd).unwrap();
        tokio::time::sleep(Duration::from_millis(500)).await;
        let outcome = tree.interrupt().unwrap();
        // Under a console the Ctrl+Break is delivered; without one the tree is killed.
        let expected = if cfg!(windows) && !has_console_for_test() {
            InterruptOutcome::Killed
        } else {
            InterruptOutcome::Signalled
        };
        assert_eq!(outcome, expected);
        tokio::time::timeout(Duration::from_secs(20), child.wait())
            .await
            .expect("child did not exit after interrupt")
            .unwrap();
        assert!(wait_until(|| !tree.is_alive()).await);
    }

    #[cfg(windows)]
    const ADOPT_SCRIPT: &str = "$null = [Console]::In.ReadLine(); $p = Start-Process -PassThru -WindowStyle Hidden ping.exe -ArgumentList '-n','120','127.0.0.1'; Write-Output $p.Id; Start-Sleep 120";
    #[cfg(not(windows))]
    const ADOPT_SCRIPT: &str = "read x; sleep 120 & echo $!; wait";

    /// A process spawned without `spawn_tree` and adopted afterwards: what it starts after the
    /// adoption dies with the tree.
    #[tokio::test]
    async fn adopt_kills_children_started_after_adoption() {
        use tokio::io::AsyncWriteExt;
        let mut cmd: tokio::process::Command = crate::shell::script_command(ADOPT_SCRIPT).into();
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        #[cfg(unix)]
        cmd.process_group(0);
        let mut child = cmd.spawn().unwrap();
        let tree = ProcessTree::adopt(child.id().unwrap()).unwrap();
        assert!(tree.is_alive());
        let mut stdin = child.stdin.take().unwrap();
        stdin.write_all(b"go\n").await.unwrap();
        stdin.flush().await.unwrap();
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let line = tokio::time::timeout(Duration::from_secs(20), lines.next_line())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let grandchild: u32 = line.trim().parse().unwrap();
        assert!(pid_alive(grandchild));
        tree.kill().unwrap();
        tokio::time::timeout(Duration::from_secs(10), child.wait())
            .await
            .unwrap()
            .unwrap();
        assert!(
            wait_until(|| !pid_alive(grandchild)).await,
            "grandchild survived"
        );
        drop(stdin);
    }

    #[test]
    fn adopt_rejects_bad_pids() {
        for pid in [0u32, 1, i32::MAX as u32 + 1] {
            let e = ProcessTree::adopt(pid).err().unwrap();
            assert_eq!(e.kind(), io::ErrorKind::InvalidInput, "pid {pid}");
        }
    }

    #[cfg(windows)]
    #[tokio::test]
    async fn drop_of_tree_kills_children_windows() {
        let (mut child, tree, grandchild) = spawn_script(GRANDCHILD_SCRIPT).await;
        drop(tree);
        tokio::time::timeout(Duration::from_secs(10), child.wait())
            .await
            .unwrap()
            .unwrap();
        assert!(wait_until(|| !pid_alive(grandchild)).await);
    }

    /// A released tree is not killed when its handle closes: the grandchild runs on.
    #[cfg(windows)]
    #[tokio::test]
    async fn released_tree_leaves_children_running_windows() {
        let (mut child, tree, grandchild) = spawn_script(GRANDCHILD_SCRIPT).await;
        let pid = child.id().unwrap();
        tree.release().unwrap();
        tokio::time::sleep(Duration::from_millis(500)).await;
        assert!(pid_alive(pid) && pid_alive(grandchild));
        child.kill().await.unwrap();
        signal_pid(grandchild, false).unwrap();
        assert!(wait_until(|| !pid_alive(grandchild)).await);
    }

    #[tokio::test]
    async fn is_alive_false_after_exit() {
        let mut cmd: tokio::process::Command = crate::shell::script_command("echo hi").into();
        cmd.stdout(Stdio::null());
        let (mut child, tree) = spawn_tree(&mut cmd).unwrap();
        child.wait().await.unwrap();
        assert!(wait_until(|| !tree.is_alive()).await);
    }

    #[test]
    fn signal_pid_graceful_false_kills() {
        let mut cmd = crate::shell::script_command(if cfg!(windows) {
            "Start-Sleep 60"
        } else {
            "sleep 60"
        });
        cmd.stdout(Stdio::null());
        let mut child = cmd.spawn().unwrap();
        signal_pid(child.id(), false).unwrap();
        child.wait().unwrap();
    }

    fn has_console_for_test() -> bool {
        #[cfg(windows)]
        {
            win::has_console()
        }
        #[cfg(not(windows))]
        {
            true
        }
    }

    #[test]
    fn std_child_spawn_tree_runs() {
        let script = if cfg!(windows) {
            "Write-Output hello"
        } else {
            "echo hello"
        };
        let mut cmd = crate::shell::script_command(script);
        cmd.stdout(Stdio::piped())
            .stdin(Stdio::null())
            .stderr(Stdio::null());
        let (child, _tree) = spawn_tree_std(&mut cmd).unwrap();
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success());
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "hello");
    }

    #[test]
    fn signal_pid_rejects_0_1_and_overflow() {
        for pid in [0u32, 1, i32::MAX as u32 + 1, u32::MAX] {
            for graceful in [true, false] {
                let e = signal_pid(pid, graceful).unwrap_err();
                assert_eq!(e.kind(), io::ErrorKind::InvalidInput, "pid {pid}");
            }
        }
    }

    #[cfg(windows)]
    #[test]
    fn signal_pid_graceful_unsupported_on_windows() {
        let e = signal_pid(std::process::id(), true).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::Unsupported);
    }

    /// Run by `ancestors_name_the_parent_first` in a child process: prints `pid:exe` per line.
    #[cfg(windows)]
    #[test]
    #[ignore = "child process of ancestors_name_the_parent_first"]
    fn ancestors_child() {
        for a in ancestors().unwrap() {
            println!("ancestor={}:{}", a.pid, a.exe);
        }
    }

    #[cfg(windows)]
    #[test]
    fn ancestors_name_the_parent_first() {
        let exe = std::env::current_exe().unwrap();
        let out = std::process::Command::new(&exe)
            .args([
                "--exact",
                "process::tests::ancestors_child",
                "--ignored",
                "--nocapture",
            ])
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&out.stdout);
        let list: Vec<&str> = text
            .lines()
            .filter_map(|l| l.strip_prefix("ancestor="))
            .collect();
        let me = format!(
            "{}:{}",
            std::process::id(),
            exe.file_name().unwrap().to_string_lossy()
        );
        assert_eq!(list.first().copied(), Some(me.as_str()), "{text}");
        // This process's own parent comes next (cargo or the shell that ran the tests).
        let mine = ancestors().unwrap();
        assert!(!mine.is_empty());
        assert_eq!(
            list.get(1),
            Some(&&*format!("{}:{}", mine[0].pid, mine[0].exe))
        );
    }
}
