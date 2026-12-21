//! Process trees: start a child so that it and everything it spawns can be interrupted or killed
//! together. Unix uses a process group; Windows uses a Job Object (kill-on-close) plus a new
//! console process group for Ctrl+Break.
//!
//! Usage: call `new_process_tree()` on the command before spawning, then `ProcessTree::attach`
//! right after `spawn()`. On Windows the child starts suspended and only runs once attached, so
//! `attach` must always be called. `new_process_tree` sets the Windows creation flags, so call it
//! after any other `creation_flags` call (or include its flags yourself).

use std::io;

/// Prepare a command so its process becomes the root of a killable tree.
pub trait CommandExtTree {
    fn new_process_tree(&mut self) -> &mut Self;
}

#[cfg(windows)]
const TREE_FLAGS: u32 = windows_sys::Win32::System::Threading::CREATE_NEW_PROCESS_GROUP
    | windows_sys::Win32::System::Threading::CREATE_SUSPENDED;

impl CommandExtTree for std::process::Command {
    fn new_process_tree(&mut self) -> &mut Self {
        #[cfg(unix)]
        {
            std::os::unix::process::CommandExt::process_group(self, 0);
        }
        #[cfg(windows)]
        {
            std::os::windows::process::CommandExt::creation_flags(self, TREE_FLAGS);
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
            self.creation_flags(TREE_FLAGS);
        }
        self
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
    pub fn attach(child: &tokio::process::Child) -> io::Result<ProcessTree> {
        let pid = child
            .id()
            .ok_or_else(|| io::Error::other("child already reaped"))?;
        Ok(ProcessTree { pgid: pid as i32 })
    }

    /// SIGTERM to the whole group.
    pub fn interrupt(&self) -> io::Result<()> {
        self.signal(libc::SIGTERM)
    }

    /// SIGKILL to the whole group.
    pub fn kill(&self) -> io::Result<()> {
        self.signal(libc::SIGKILL)
    }

    /// True while any process of the group still exists (zombies count until reaped).
    pub fn is_alive(&self) -> bool {
        unsafe { libc::kill(-self.pgid, 0) == 0 }
    }

    fn signal(&self, sig: i32) -> io::Result<()> {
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

/// Signal a single process by PID: `graceful` asks it to stop (SIGTERM, or Ctrl+Break on
/// Windows), otherwise it is killed.
pub fn signal_pid(pid: u32, graceful: bool) -> io::Result<()> {
    #[cfg(unix)]
    {
        let sig = if graceful {
            libc::SIGTERM
        } else {
            libc::SIGKILL
        };
        if unsafe { libc::kill(pid as i32, sig) } == 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }
    #[cfg(windows)]
    {
        win::signal_pid(pid, graceful)
    }
}

#[cfg(windows)]
impl ProcessTree {
    pub fn attach(child: &tokio::process::Child) -> io::Result<ProcessTree> {
        win::attach(child)
    }

    /// Ctrl+Break to the child's process group. Needs a console shared with the child; when the
    /// daemon has none (service or session 0, or the call is rejected) the tree is terminated
    /// instead, so `interrupt` always ends the tree.
    pub fn interrupt(&self) -> io::Result<()> {
        if !win::has_console() || win::ctrl_break(self.pid).is_err() {
            return self.kill();
        }
        Ok(())
    }

    /// TerminateJobObject: ends every process in the tree.
    pub fn kill(&self) -> io::Result<()> {
        win::terminate_job(self.job)
    }

    /// True while the Job Object still holds a running process.
    pub fn is_alive(&self) -> bool {
        win::active_processes(self.job).is_some_and(|n| n > 0)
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
    use super::ProcessTree;
    use std::io;
    use std::mem::{size_of, zeroed};
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::System::Console::{
        CTRL_BREAK_EVENT, GenerateConsoleCtrlEvent, GetConsoleProcessList,
    };
    use windows_sys::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        JOBOBJECT_BASIC_ACCOUNTING_INFORMATION, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
        JobObjectBasicAccountingInformation, JobObjectExtendedLimitInformation,
        QueryInformationJobObject, SetInformationJobObject, TerminateJobObject,
    };
    use windows_sys::Win32::System::Threading::{OpenProcess, PROCESS_TERMINATE, TerminateProcess};

    #[link(name = "ntdll")]
    unsafe extern "system" {
        fn NtResumeProcess(process: HANDLE) -> i32;
    }

    fn last() -> io::Error {
        io::Error::last_os_error()
    }

    pub fn attach(child: &tokio::process::Child) -> io::Result<ProcessTree> {
        let pid = child
            .id()
            .ok_or_else(|| io::Error::other("child already reaped"))?;
        let process = child
            .raw_handle()
            .ok_or_else(|| io::Error::other("child handle closed"))?
            as HANDLE;
        unsafe {
            let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
            if job.is_null() {
                let e = last();
                TerminateProcess(process, 1);
                return Err(e);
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
                TerminateProcess(process, 1);
                return Err(e);
            }
            // The child was created suspended; it may only run once it is inside the job.
            if NtResumeProcess(process) < 0 {
                let e = io::Error::other("NtResumeProcess failed");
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
        unsafe { GetConsoleProcessList(pids.as_mut_ptr(), 1) != 0 }
    }

    pub fn ctrl_break(pid: u32) -> io::Result<()> {
        if unsafe { GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid) } == 0 {
            Err(last())
        } else {
            Ok(())
        }
    }

    pub fn terminate_job(job: usize) -> io::Result<()> {
        if unsafe { TerminateJobObject(job as HANDLE, 1) } == 0 {
            Err(last())
        } else {
            Ok(())
        }
    }

    pub fn active_processes(job: usize) -> Option<u32> {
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
        unsafe {
            CloseHandle(job as HANDLE);
        }
    }

    pub fn signal_pid(pid: u32, graceful: bool) -> io::Result<()> {
        if graceful {
            return ctrl_break(pid);
        }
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
        cmd.new_process_tree()
            .stdout(Stdio::piped())
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(false);
        let mut child = cmd.spawn().unwrap();
        let tree = ProcessTree::attach(&child).unwrap();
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
        cmd.new_process_tree()
            .stdin(Stdio::piped())
            .stdout(Stdio::null());
        let mut child = cmd.spawn().unwrap();
        let tree = ProcessTree::attach(&child).unwrap();
        tokio::time::sleep(Duration::from_millis(500)).await;
        tree.interrupt().unwrap();
        tokio::time::timeout(Duration::from_secs(20), child.wait())
            .await
            .expect("child did not exit after interrupt")
            .unwrap();
        assert!(wait_until(|| !tree.is_alive()).await);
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

    #[tokio::test]
    async fn is_alive_false_after_exit() {
        let mut cmd: tokio::process::Command = crate::shell::script_command("echo hi").into();
        cmd.new_process_tree().stdout(Stdio::null());
        let mut child = cmd.spawn().unwrap();
        let tree = ProcessTree::attach(&child).unwrap();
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
}
