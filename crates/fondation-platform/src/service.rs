//! Starting the daemon at logon: a launchd agent on macOS, a scheduled task on Windows
//! (`Fondation\fondationd`, never an SCM service). Linux has neither: `Unsupported`.
//!
//! macOS: `~/Library/LaunchAgents/com.ultra.fondationd.plist` (`RunAtLoad`, `KeepAlive`, stdout
//! and stderr to `fondationd.log` and `fondationd.err.log` in the data directory), loaded with
//! `launchctl load -w`.
//!
//! Windows: a task XML (logon trigger of the user of the process token, interactive token,
//! least privilege, restart on failure 3 times 1 minute apart, no run time limit, normal
//! priority, hidden). The task runs `fondationd-launcher.exe` (next to `fondationd.exe`, and
//! from that folder: a task whose working directory is missing never starts, and the data
//! directory may be deleted) with the daemon's arguments: it makes the data directory, starts
//! the daemon in it without a window and starts it again after a crash. `install` refuses a
//! service account (SYSTEM, LocalService, NetworkService) and a task of another account, then
//! registers the XML (`schtasks /Create /XML <file> /F`; the file is private and always
//! removed), ends the previous instance only once that worked, waits (10 s at most, else an
//! error) until the task no longer runs and its old and new data directories are unlocked, and
//! starts the task (`/Run`, tried once more when the task neither runs nor holds the data
//! directory 5 s later). The state comes from one `Get-ScheduledTask` call.
//! System tools are started by absolute path (`GetSystemDirectoryW`) without a window.

use std::io;
use std::path::PathBuf;

/// What the logon job runs: `exe args...` (Windows: the launcher next to `exe`, with `args`).
/// `data_dir` holds the macOS logs; Windows makes it private when it is missing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceSpec {
    pub exe: PathBuf,
    pub args: Vec<String>,
    pub data_dir: PathBuf,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServiceStatus {
    NotInstalled,
    Installed { running: bool },
}

/// Registers (or replaces) the logon job and starts it.
pub fn install(spec: &ServiceSpec) -> io::Result<()> {
    #[cfg(target_os = "macos")]
    {
        launchd::install(spec)
    }
    #[cfg(windows)]
    {
        task::install(spec, &crate::windows::current_account()?)
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        let _ = spec;
        Err(unsupported())
    }
}

/// Stops and removes the logon job. Nothing installed is not an error: Windows then answers
/// `Ok(false)` (macOS always `Ok(true)`).
pub fn uninstall() -> io::Result<bool> {
    #[cfg(target_os = "macos")]
    {
        launchd::uninstall().map(|()| true)
    }
    #[cfg(windows)]
    {
        task::uninstall()
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        Err(unsupported())
    }
}

pub fn status() -> io::Result<ServiceStatus> {
    #[cfg(target_os = "macos")]
    {
        launchd::status()
    }
    #[cfg(windows)]
    {
        task::status()
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        Err(unsupported())
    }
}

/// Windows: the program the installed task runs (its launcher), `None` when no task is
/// installed or it names none. Elsewhere: `None`.
pub fn installed_launcher() -> io::Result<Option<PathBuf>> {
    #[cfg(windows)]
    {
        task::installed_launcher()
    }
    #[cfg(not(windows))]
    {
        Ok(None)
    }
}

/// Windows: the installed logon task, as `service install` and `service status` need it.
#[cfg(windows)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InstalledTask {
    pub running: bool,
    /// The arguments its launcher gives the daemon (`up --port 7433 ...`).
    pub args: Vec<String>,
    /// The exit code of its last run, or a Task Scheduler code (`0x41303`: it never ran).
    pub last_result: Option<u32>,
    /// The account it belongs to, when that is not the one of this process.
    pub other_account: Option<String>,
}

/// Windows: the installed logon task, `None` when there is none.
#[cfg(windows)]
pub fn installed_task() -> io::Result<Option<InstalledTask>> {
    task::installed_task()
}

#[cfg(not(any(target_os = "macos", windows)))]
fn unsupported() -> io::Error {
    io::Error::new(
        io::ErrorKind::Unsupported,
        "no logon service on this platform (launchd on macOS, Task Scheduler on Windows)",
    )
}

/// `~/Library/LaunchAgents/com.ultra.fondationd.plist`.
#[cfg(target_os = "macos")]
pub fn launchd_plist_path() -> PathBuf {
    launchd::plist_path()
}

/// The scheduled task's full name.
pub const TASK_NAME: &str = r"Fondation\fondationd";

/// The launchd agent, as `fondationd service install` wrote it before this module (byte for
/// byte; no XML escaping).
#[cfg(any(target_os = "macos", test))]
fn launchd_plist(spec: &ServiceSpec) -> String {
    let mut args_xml = format!("    <string>{}</string>\n", spec.exe.display());
    for a in &spec.args {
        args_xml.push_str(&format!("    <string>{a}</string>\n"));
    }
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.ultra.fondationd</string>
  <key>ProgramArguments</key>
  <array>
{args_xml}  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>{}/fondationd.log</string>
  <key>StandardErrorPath</key><string>{}/fondationd.err.log</string>
</dict>
</plist>
"#,
        spec.data_dir.display(),
        spec.data_dir.display()
    )
}

#[cfg(target_os = "macos")]
mod launchd {
    use super::{ServiceSpec, ServiceStatus, launchd_plist};
    use std::io;
    use std::path::PathBuf;
    use std::process::{Command, Stdio};

    pub(super) fn plist_path() -> PathBuf {
        dirs::home_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join("Library/LaunchAgents/com.ultra.fondationd.plist")
    }

    pub(super) fn install(spec: &ServiceSpec) -> io::Result<()> {
        let plist = plist_path();
        if let Some(parent) = plist.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        std::fs::write(&plist, launchd_plist(spec))?;
        let _ = Command::new("launchctl")
            .args(["unload", &plist.display().to_string()])
            .status();
        let _ = Command::new("launchctl")
            .args(["load", "-w", &plist.display().to_string()])
            .status();
        Ok(())
    }

    pub(super) fn uninstall() -> io::Result<()> {
        let plist = plist_path();
        let _ = Command::new("launchctl")
            .args(["unload", "-w", &plist.display().to_string()])
            .status();
        let _ = std::fs::remove_file(&plist);
        Ok(())
    }

    pub(super) fn status() -> io::Result<ServiceStatus> {
        if !plist_path().exists() {
            return Ok(ServiceStatus::NotInstalled);
        }
        // `launchctl list <label>` prints a dictionary with "PID" while the job runs.
        let running = Command::new("launchctl")
            .args(["list", "com.ultra.fondationd"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
            .is_ok_and(|o| {
                o.status.success() && String::from_utf8_lossy(&o.stdout).contains("\"PID\"")
            });
        Ok(ServiceStatus::Installed { running })
    }
}

/// `&`, `<` and `>` escaped for XML element text.
#[cfg(any(windows, test))]
fn xml_text(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

/// One argument quoted for `CommandLineToArgvW` (the MSVC runtime rules): wrapped in quotes when
/// empty or holding a space, a tab or a quote; backslashes before a quote are doubled.
#[cfg(any(windows, test))]
fn quote_arg(arg: &str) -> String {
    if !arg.is_empty() && !arg.contains([' ', '\t', '"']) {
        return arg.to_string();
    }
    let mut out = String::from("\"");
    let mut backslashes = 0;
    for c in arg.chars() {
        match c {
            '\\' => backslashes += 1,
            '"' => {
                out.extend(std::iter::repeat_n('\\', backslashes * 2 + 1));
                out.push('"');
                backslashes = 0;
            }
            _ => {
                out.extend(std::iter::repeat_n('\\', backslashes));
                out.push(c);
                backslashes = 0;
            }
        }
    }
    out.extend(std::iter::repeat_n('\\', backslashes * 2));
    out.push('"');
    out
}

/// What comes before the user's SID in the task's description.
#[cfg(any(windows, test))]
const ACCOUNT_MARK: &str = "Account: ";

/// The Task Scheduler definition run at `user_id`'s logon: `command` (the launcher) with the
/// daemon's arguments, from the launcher's own folder. `sid`: the SID of that user, kept in the
/// description, since Task Scheduler gives the account back by a name that may lack its domain.
#[cfg(any(windows, test))]
pub fn task_xml(spec: &ServiceSpec, user_id: &str, sid: &str, command: &std::path::Path) -> String {
    let user = xml_text(user_id);
    let exe = command.to_string_lossy();
    let command = xml_text(&format!("\"{}\"", exe.trim_matches('"')));
    let args = xml_text(
        &spec
            .args
            .iter()
            .map(|a| quote_arg(a))
            .collect::<Vec<_>>()
            .join(" "),
    );
    // `rsplit_once`, not `parent`: the path is a Windows one on every system that tests this.
    let folder = exe.trim_matches('"').rsplit_once('\\');
    let workdir = xml_text(folder.map_or("", |(dir, _)| dir));
    format!(
        r#"<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Fondation daemon (fondationd), started at logon. {ACCOUNT_MARK}{sid}</Description>
    <URI>\{TASK_NAME}</URI>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <UserId>{user}</UserId>
    </LogonTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>{user}</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>false</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>4</Priority>
    <RestartOnFailure>
      <Interval>PT1M</Interval>
      <Count>3</Count>
    </RestartOnFailure>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>{command}</Command>
      <Arguments>{args}</Arguments>
      <WorkingDirectory>{workdir}</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"#
    )
}

/// What the state query says: the task's status and, when installed, the arguments of its
/// action (the old definition's options, for `install`).
#[cfg(any(windows, test))]
#[derive(Debug, Clone, PartialEq, Eq)]
struct TaskQuery {
    status: ServiceStatus,
    arguments: Option<String>,
    /// The program of its action (the launcher).
    execute: Option<String>,
    /// The account it runs as, by name (often without its domain) and by SID when it has one.
    user: Option<String>,
    sid: Option<String>,
    /// The SID `install` wrote in the description.
    described: Option<String>,
    last_result: Option<u32>,
}

#[cfg(any(windows, test))]
impl TaskQuery {
    /// The SID of the account it belongs to: the one `install` wrote, else the one its name
    /// translates to.
    fn owner_sid(&self) -> Option<&str> {
        let by_name = self.user.as_deref().filter(|u| u.starts_with("S-1-"));
        self.described
            .as_deref()
            .or(self.sid.as_deref())
            .or(by_name)
    }

    /// The account the task belongs to when it is not `me`. Its SID decides. Without one (a name
    /// that does not translate, as an Entra ID or domain account's may not), the names are
    /// compared without their domain. A task that names no account (nothing this program writes)
    /// belongs to nobody.
    fn other_account(&self, me: &Account) -> Option<String> {
        let bare = |name: &str| name.rsplit('\\').next().unwrap_or(name).to_lowercase();
        let mine = match (self.owner_sid(), &self.user) {
            (Some(sid), _) => sid == me.sid,
            (None, Some(user)) => bare(user) == bare(&me.name),
            (None, None) => true,
        };
        if mine {
            return None;
        }
        let sid = self.owner_sid().map(str::to_string);
        self.user.clone().or(sid)
    }
}

/// `stdout` of the state query (`query_script`) read as a status: `not-found`, or
/// `state=<State>` (`Ready`, `Running`, `Disabled`, ...) then `args=<arguments>`,
/// `exe=<program>`, `user=<account>`, `sid=<SID>`, `result=<last result>` and `desc=<description>`. A failed run or any other text is an error, never "not installed" nor
/// "not running".
#[cfg(any(windows, test))]
fn parse_task_query(success: bool, stdout: &str, stderr: &str) -> io::Result<TaskQuery> {
    let out = stdout.trim();
    if success {
        if out == "not-found" {
            return Ok(TaskQuery {
                status: ServiceStatus::NotInstalled,
                arguments: None,
                execute: None,
                user: None,
                sid: None,
                described: None,
                last_result: None,
            });
        }
        let mut lines = out.lines().map(str::trim);
        if let Some(state) = lines.next().and_then(|l| l.strip_prefix("state=")) {
            let rest: Vec<&str> = lines.collect();
            let field = |key: &str| {
                rest.iter()
                    .find_map(|l| l.strip_prefix(key))
                    .filter(|a| !a.is_empty())
                    .map(str::to_string)
            };
            return Ok(TaskQuery {
                status: ServiceStatus::Installed {
                    running: state.trim() == "Running",
                },
                arguments: field("args="),
                execute: field("exe="),
                user: field("user="),
                sid: field("sid="),
                described: field("desc=")
                    .and_then(|d| Some(d.split_once(ACCOUNT_MARK)?.1.trim().to_string()))
                    .filter(|sid| sid.starts_with("S-1-")),
                last_result: field("result=").and_then(|r| r.parse().ok()),
            });
        }
    }
    let detail = [stderr.trim(), out]
        .into_iter()
        .find(|s| !s.is_empty())
        .unwrap_or("no output");
    Err(io::Error::other(format!(
        "cannot read the state of scheduled task {TASK_NAME}: {detail}"
    )))
}

/// A PowerShell script that prints UTF-8 (no byte order mark) on stdout and stderr, so an
/// accented path or message reads back as it is: `body` runs after the encoding is set.
#[cfg(any(windows, test))]
fn utf8_script(body: &str) -> String {
    format!("[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false; {body}")
}

/// The PowerShell state query of task `name` in the task folder, with `cmdlet` for
/// `Get-ScheduledTask` (a test names a missing command and a missing task), printed in UTF-8.
/// `not-found` only for the cmdlet's own not-found error (`CmdletizationQuery_NotFound`): any
/// other failure, a missing command included (also ObjectNotFound), exits 3 with its id and
/// message on stderr.
#[cfg(any(windows, test))]
fn query_script(cmdlet: &str, name: &str) -> String {
    let folder = TASK_NAME.rsplit_once('\\').map_or("", |(f, _)| f);
    utf8_script(&format!(
        "try {{ $t = {cmdlet} -TaskPath '\\{folder}\\' -TaskName '{name}' -ErrorAction Stop; 'state=' + $t.State; 'args=' + $t.Actions[0].Arguments; 'exe=' + $t.Actions[0].Execute; \
         $u = [string]$t.Principal.UserId; 'user=' + $u; \
         try {{ if ($u -like 'S-1-*') {{ 'sid=' + $u }} elseif ($u) {{ 'sid=' + (New-Object Security.Principal.NTAccount $u).Translate([Security.Principal.SecurityIdentifier]).Value }} }} catch {{ }}; \
         try {{ 'result=' + (Get-ScheduledTaskInfo -InputObject $t -ErrorAction Stop).LastTaskResult }} catch {{ }}; 'desc=' + $t.Description }} \
         catch {{ if ([string]$_.FullyQualifiedErrorId -like 'CmdletizationQuery_NotFound*') {{ 'not-found' }} \
         else {{ [Console]::Error.WriteLine([string]$_.FullyQualifiedErrorId + ': ' + $_.Exception.Message); exit 3 }} }}"
    ))
}

/// `f` tried up to `tries` times, `gap` apart, until it works; the last error otherwise.
#[cfg(any(windows, test))]
fn retried<T>(
    tries: u32,
    gap: std::time::Duration,
    mut f: impl FnMut() -> io::Result<T>,
) -> io::Result<T> {
    let mut n = 1;
    loop {
        match f() {
            Ok(v) => return Ok(v),
            Err(e) if n >= tries => return Err(e),
            Err(_) => {
                n += 1;
                std::thread::sleep(gap);
            }
        }
    }
}

/// A command line split as `CommandLineToArgvW` does for the arguments after the program name
/// (the inverse of `quote_arg`).
#[cfg(any(windows, test))]
fn split_args(line: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut in_arg = false;
    let mut quoted = false;
    let mut backslashes = 0usize;
    for c in line.chars() {
        match c {
            '\\' => {
                backslashes += 1;
                in_arg = true;
            }
            '"' => {
                cur.extend(std::iter::repeat_n('\\', backslashes / 2));
                if backslashes % 2 == 1 {
                    cur.push('"');
                } else {
                    quoted = !quoted;
                }
                backslashes = 0;
                in_arg = true;
            }
            ' ' | '\t' if !quoted => {
                cur.extend(std::iter::repeat_n('\\', backslashes));
                backslashes = 0;
                if in_arg {
                    out.push(std::mem::take(&mut cur));
                    in_arg = false;
                }
            }
            _ => {
                cur.extend(std::iter::repeat_n('\\', backslashes));
                backslashes = 0;
                cur.push(c);
                in_arg = true;
            }
        }
    }
    cur.extend(std::iter::repeat_n('\\', backslashes));
    if in_arg {
        out.push(cur);
    }
    out
}

/// The `--data-dir` of the task's arguments, if any.
#[cfg(any(windows, test))]
fn data_dir_of(arguments: &str) -> Option<PathBuf> {
    crate::daemon::option_value(&split_args(arguments), "--data-dir").map(PathBuf::from)
}

/// The PowerShell that removes the task's folder when nothing is left in it. Errors end it
/// quietly: an empty folder does no harm.
#[cfg(windows)]
fn remove_folder_script(folder: &str) -> String {
    format!(
        "try {{ $s = New-Object -ComObject Schedule.Service; $s.Connect(); $f = $s.GetFolder('\\{folder}'); \
         if ($f.GetTasks(1).Count -eq 0 -and $f.GetFolders(0).Count -eq 0) {{ $s.GetFolder('\\').DeleteFolder('{folder}', 0) }} }} catch {{ }}; exit 0"
    )
}

/// An administrator sees and can change the task of every account: the one of another user
/// (`owner`) is left alone.
#[cfg(windows)]
pub fn foreign_task(owner: &str, what: &str) -> io::Error {
    let way_out = if crate::windows::is_deleted_account(owner) {
        "That account is no longer on this PC: run `fondationd service uninstall` in an administrator terminal first".to_string()
    } else if owner.starts_with("S-1-") {
        // Gone, or of a domain that does not answer now: Windows says the same of both.
        format!(
            "That account cannot be found now. If it is gone for good, an administrator can remove its task: `schtasks /Delete /TN \"{TASK_NAME}\" /F`"
        )
    } else {
        format!("Run `fondationd service uninstall` in the session of {owner} first")
    };
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        format!(
            "scheduled task {TASK_NAME} belongs to another account ({owner}) and is not {what}: one account of this PC can have it. {way_out}"
        ),
    )
}

/// Whether what `schtasks` printed says "access denied": the system's own sentence, in the
/// language of this Windows. Only its ASCII letters are compared: `schtasks` prints in the OEM
/// code page, which is read lossily.
#[cfg(windows)]
fn is_access_denied(printed: &str) -> bool {
    const ERROR_ACCESS_DENIED: i32 = 5;
    let letters = |s: &str| -> String { s.chars().filter(char::is_ascii_alphabetic).collect() };
    let sentence = io::Error::from_raw_os_error(ERROR_ACCESS_DENIED).to_string();
    let sentence = letters(sentence.split(" (os error").next().unwrap_or_default());
    !sentence.is_empty() && letters(printed).contains(&sentence)
}

/// The launcher of the daemon `exe`, or an error that says it is missing.
#[cfg(windows)]
pub fn existing_launcher(exe: &std::path::Path) -> io::Result<PathBuf> {
    let launcher = launcher_for(exe);
    if launcher.is_file() {
        return Ok(launcher);
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        format!(
            "{} is missing: the logon task runs it, and it must sit next to {}",
            launcher.display(),
            exe.display()
        ),
    ))
}

/// The launcher the task runs: `fondationd-launcher.exe` next to the daemon binary.
#[cfg(windows)]
fn launcher_for(exe: &std::path::Path) -> PathBuf {
    exe.with_file_name(crate::daemon::LAUNCHER_EXE)
}

/// The account a Windows process runs as.
#[cfg(any(windows, test))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Account {
    /// `DOMAIN\name` (`NameSamCompatible` form), as Task Scheduler takes it.
    pub(crate) name: String,
    /// `S-1-5-...`.
    pub(crate) sid: String,
    /// SYSTEM, LocalService or NetworkService: no interactive logon of its own.
    pub(crate) service: bool,
}

/// Windows: [`check_account`] for the account of this process. The CLI calls it before it
/// touches the data directory.
#[cfg(windows)]
pub fn check_this_account() -> io::Result<()> {
    check_account(&crate::windows::current_account()?)
}

/// Refuses a service account (SYSTEM, LocalService, NetworkService): the logon task would run
/// for nobody. `install` calls it first.
#[cfg(any(windows, test))]
fn check_account(account: &Account) -> io::Result<()> {
    if account.service {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!(
                "this process runs as {}, a service account with no logon of its own: run `fondationd service install` in the session of the user who should get the daemon",
                account.name
            ),
        ));
    }
    Ok(())
}

#[cfg(windows)]
mod task {
    use super::{
        Account, InstalledTask, ServiceSpec, ServiceStatus, TASK_NAME, TaskQuery, check_account,
        data_dir_of, existing_launcher, foreign_task, is_access_denied, parse_task_query,
        query_script, remove_folder_script, retried, split_args, task_xml,
    };
    use crate::daemon::data_dir_locked;
    use std::io;
    use std::os::windows::process::CommandExt;
    use std::path::{Path, PathBuf};
    use std::process::{Command, Output, Stdio};
    use std::time::{Duration, Instant};

    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    /// How long `install` waits for the task's previous instance to stop and release the data
    /// directories.
    const STOP_WAIT: Duration = Duration::from_secs(10);
    /// How long `install` gives `/Run` to show a running task (or a held lock).
    const RUN_CHECK: Duration = Duration::from_secs(5);
    /// The state query after `/End`: how many tries, how far apart.
    const QUERY_TRIES: u32 = 3;
    const QUERY_GAP: Duration = Duration::from_millis(500);

    /// A system tool (`System32\<rel>`) started by absolute path, with no window.
    fn system_tool(rel: &str) -> io::Result<Command> {
        let mut cmd = Command::new(crate::windows::system_dir()?.join(rel));
        cmd.creation_flags(CREATE_NO_WINDOW).stdin(Stdio::null());
        Ok(cmd)
    }

    fn schtasks(args: &[&str]) -> io::Result<Output> {
        system_tool("schtasks.exe")?.args(args).output()
    }

    /// `schtasks` output (OEM code page, read lossily) as an error.
    fn failed(what: &str, out: &Output) -> io::Error {
        let msg = String::from_utf8_lossy(if out.stderr.is_empty() {
            &out.stdout
        } else {
            &out.stderr
        })
        .trim()
        .to_string();
        io::Error::other(format!("schtasks {what} failed ({}): {msg}", out.status))
    }

    /// One PowerShell run of `script` (no profile, no window); its output in UTF-8 when the
    /// script comes from `utf8_script`.
    pub(super) fn powershell(script: &str) -> io::Result<Output> {
        system_tool(r"WindowsPowerShell\v1.0\powershell.exe")?
            .args(["-NoProfile", "-NonInteractive", "-Command", script])
            .output()
    }

    /// One PowerShell call (`query_script`; `schtasks /Query` prints a localized status).
    pub(super) fn query_with_name(cmdlet: &str, name: &str) -> io::Result<TaskQuery> {
        let out = powershell(&query_script(cmdlet, name))?;
        parse_task_query(
            out.status.success(),
            &String::from_utf8_lossy(&out.stdout),
            &String::from_utf8_lossy(&out.stderr),
        )
    }

    fn query() -> io::Result<TaskQuery> {
        let name = TASK_NAME.rsplit_once('\\').map_or(TASK_NAME, |(_, n)| n);
        query_with_name("Get-ScheduledTask", name)
    }

    /// Registers a test's own task in the task folder.
    #[cfg(test)]
    pub(super) fn register_for_test(name: &str, xml: &str) {
        let file = TaskFile::write(xml).unwrap();
        let path = file.0.to_string_lossy().into_owned();
        let task = format!(r"Fondation\{name}");
        let out = schtasks(&["/Create", "/TN", &task, "/XML", &path, "/F"]).unwrap();
        assert!(out.status.success(), "{}", failed("/Create", &out));
    }

    #[cfg(test)]
    pub(super) fn delete_for_test(name: &str) {
        let task = format!(r"Fondation\{name}");
        let out = schtasks(&["/Delete", "/TN", &task, "/F"]).unwrap();
        assert!(out.status.success(), "{}", failed("/Delete", &out));
    }

    /// The task XML, private to the user, removed when this guard goes (whatever happens).
    struct TaskFile(PathBuf);

    impl TaskFile {
        fn write(xml: &str) -> io::Result<Self> {
            // UTF-16 with a byte order mark, as the XML declaration says.
            let mut bytes = vec![0xFF, 0xFE];
            for u in xml.encode_utf16() {
                bytes.extend_from_slice(&u.to_le_bytes());
            }
            let path = std::env::temp_dir().join(format!(
                "fondationd-task-{}-{}.xml",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map_or(0, |d| d.as_nanos())
            ));
            let file = Self(path);
            crate::secret_file::write_private(&file.0, &bytes)?;
            Ok(file)
        }
    }

    impl Drop for TaskFile {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    /// The state query after `/End`: tried 3 times, 500 ms apart. The final error says the
    /// previous daemon was stopped and how to start the task again.
    fn query_after_end() -> io::Result<TaskQuery> {
        retried(QUERY_TRIES, QUERY_GAP, query).map_err(|e| {
            io::Error::new(
                e.kind(),
                format!(
                    "{e} (tried {QUERY_TRIES} times); the task's previous daemon was stopped by schtasks /End and the new definition is registered: start it with `schtasks /Run /TN {TASK_NAME}`"
                ),
            )
        })
    }

    /// Waits until the task no longer runs and nobody holds the locks of `dirs`, at most
    /// `STOP_WAIT`. Exceeding it is an error that says what is left.
    fn wait_stopped(dirs: &[PathBuf]) -> io::Result<()> {
        let t0 = Instant::now();
        loop {
            let running = matches!(
                query_after_end()?.status,
                ServiceStatus::Installed { running: true }
            );
            let held: Vec<&PathBuf> = dirs.iter().filter(|d| data_dir_locked(d)).collect();
            if !running && held.is_empty() {
                return Ok(());
            }
            if t0.elapsed() >= STOP_WAIT {
                let mut left = Vec::new();
                if running {
                    left.push(format!("scheduled task {TASK_NAME} still runs"));
                }
                for d in held {
                    left.push(format!("{} is still locked", d.display()));
                }
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    format!(
                        "the task's previous daemon did not stop within {} s after schtasks /End ({}); the new definition is registered, start it with `schtasks /Run /TN {TASK_NAME}` once it is gone",
                        STOP_WAIT.as_secs(),
                        left.join(", ")
                    ),
                ));
            }
            std::thread::sleep(Duration::from_millis(200));
        }
    }

    /// `/Run`, then checks that the task runs or its daemon holds the data directory. The
    /// scheduler sometimes drops a `/Run` that comes right after `/End`: tried once more.
    fn run_and_check(data_dir: &Path) -> io::Result<()> {
        let mut last = String::new();
        for _ in 0..2 {
            let run = schtasks(&["/Run", "/TN", TASK_NAME])?;
            if !run.status.success() {
                return Err(failed("/Run", &run));
            }
            let t0 = Instant::now();
            loop {
                // A failed query is not an error here: the lock tells whether the daemon came.
                let running = match query() {
                    Ok(q) => {
                        last = format!("{:?}", q.status);
                        matches!(q.status, ServiceStatus::Installed { running: true })
                    }
                    Err(e) => {
                        last = e.to_string();
                        false
                    }
                };
                if running || data_dir_locked(data_dir) {
                    return Ok(());
                }
                if t0.elapsed() >= RUN_CHECK {
                    break;
                }
                std::thread::sleep(Duration::from_millis(250));
            }
        }
        Err(io::Error::other(format!(
            "scheduled task {TASK_NAME} did not start after schtasks /Run, tried twice (state: {last})"
        )))
    }

    /// `account`: the one of this process.
    pub(super) fn install(spec: &ServiceSpec, account: &Account) -> io::Result<()> {
        check_account(account)?;
        let launcher = existing_launcher(&spec.exe)?;
        let before = query()?;
        if let Some(owner) = before.other_account(account) {
            return Err(foreign_task(&owner, "replaced"));
        }
        // A folder that is already there keeps its permissions.
        if !spec.data_dir.exists() {
            crate::secret_file::ensure_private_dir(&spec.data_dir)?;
        }
        let file = TaskFile::write(&task_xml(spec, &account.name, &account.sid, &launcher))?;
        // Registered first: when this fails, the old definition and its daemon keep running.
        let created = schtasks(&[
            "/Create",
            "/TN",
            TASK_NAME,
            "/XML",
            &file.0.to_string_lossy(),
            "/F",
        ])?;
        drop(file);
        if !created.status.success() {
            let e = failed("/Create", &created);
            return Err(if is_access_denied(&e.to_string()) {
                io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    format!(
                        "{e}. Another account of this PC may have scheduled task {TASK_NAME}, which Windows does not show to this one: only one account can have it, and an administrator can remove it with `fondationd service uninstall`"
                    ),
                )
            } else {
                e
            });
        }
        // A running instance keeps the old definition: stop it so /Run starts the new one.
        if before.status != ServiceStatus::NotInstalled {
            let mut dirs = vec![spec.data_dir.clone()];
            // The old instance may hold another folder (an older --data-dir, or the default).
            if before.status == (ServiceStatus::Installed { running: true }) {
                let old = before
                    .arguments
                    .as_deref()
                    .and_then(data_dir_of)
                    .or_else(|| crate::paths::default_data_dir().ok());
                if let Some(old) = old.filter(|o| o != &spec.data_dir) {
                    dirs.push(old);
                }
            }
            let _ = schtasks(&["/End", "/TN", TASK_NAME]);
            wait_stopped(&dirs)?;
        }
        run_and_check(&spec.data_dir)
    }

    pub(super) fn installed_task() -> io::Result<Option<InstalledTask>> {
        let q = query()?;
        let ServiceStatus::Installed { running } = q.status else {
            return Ok(None);
        };
        Ok(Some(InstalledTask {
            running,
            args: q.arguments.as_deref().map(split_args).unwrap_or_default(),
            last_result: q.last_result,
            other_account: q.other_account(&crate::windows::current_account()?),
        }))
    }

    pub(super) fn uninstall() -> io::Result<bool> {
        let before = query()?;
        if before.status == ServiceStatus::NotInstalled {
            return Ok(false);
        }
        // An administrator sees the task of every account, and leaves the one of another user
        // alone. The one of a local account that is gone has nobody else to remove it.
        if let Some(owner) = before.other_account(&crate::windows::current_account()?)
            && !before
                .owner_sid()
                .is_some_and(crate::windows::is_deleted_account)
        {
            return Err(foreign_task(&owner, "removed"));
        }
        let _ = schtasks(&["/End", "/TN", TASK_NAME]);
        let out = schtasks(&["/Delete", "/TN", TASK_NAME, "/F"])?;
        if !out.status.success() {
            return Err(failed("/Delete", &out));
        }
        let folder = TASK_NAME.rsplit_once('\\').map_or("", |(f, _)| f);
        let _ = powershell(&remove_folder_script(folder));
        Ok(true)
    }

    pub(super) fn installed_launcher() -> io::Result<Option<PathBuf>> {
        Ok(query()?.execute.map(|e| PathBuf::from(e.trim_matches('"'))))
    }

    pub(super) fn status() -> io::Result<ServiceStatus> {
        Ok(query()?.status)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spec(exe: &str, data_dir: &str, args: &[&str]) -> ServiceSpec {
        ServiceSpec {
            exe: PathBuf::from(exe),
            args: args.iter().map(|s| s.to_string()).collect(),
            data_dir: PathBuf::from(data_dir),
        }
    }

    /// The text `fondationd service install` wrote before the code moved here.
    #[test]
    fn launchd_plist_unchanged() {
        let s = spec(
            "/Applications/Fondation.app/Contents/MacOS/fondationd",
            "/Users/q/.fondation/userdata",
            &["up", "--port", "7433", "--share"],
        );
        let expected = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.ultra.fondationd</string>
  <key>ProgramArguments</key>
  <array>
    <string>/Applications/Fondation.app/Contents/MacOS/fondationd</string>
    <string>up</string>
    <string>--port</string>
    <string>7433</string>
    <string>--share</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/Users/q/.fondation/userdata/fondationd.log</string>
  <key>StandardErrorPath</key><string>/Users/q/.fondation/userdata/fondationd.err.log</string>
</dict>
</plist>
"#;
        assert_eq!(launchd_plist(&s), expected);
    }

    #[test]
    fn task_xml_quotes_paths() {
        let s = spec(
            r"C:\Users\Jean Dupont\AppData\Local\Fondation\bin\fondationd.exe",
            r"C:\Users\Jean Dupont\AppData\Local\Fondation\data",
            &[
                "up",
                "--data-dir",
                r"C:\Users\Jean Dupont\R&D\",
                "--port",
                "7433",
            ],
        );
        let launcher = PathBuf::from(
            r"C:\Users\Jean Dupont\AppData\Local\Fondation\bin\fondationd-launcher.exe",
        );
        let xml = task_xml(&s, r"FONDEV\Jean Dupont", "S-1-5-21-1-2-3-1001", &launcher);
        assert!(
            xml.contains(
                r#"<Command>"C:\Users\Jean Dupont\AppData\Local\Fondation\bin\fondationd-launcher.exe"</Command>"#
            ),
            "{xml}"
        );
        // A trailing backslash is doubled so it does not escape the closing quote.
        assert!(
            xml.contains(
                r#"<Arguments>up --data-dir "C:\Users\Jean Dupont\R&amp;D\\" --port 7433</Arguments>"#
            ),
            "{xml}"
        );
        assert!(xml.contains(
            r"<WorkingDirectory>C:\Users\Jean Dupont\AppData\Local\Fondation\bin</WorkingDirectory>"
        ));
        assert_eq!(
            xml.matches(r"<UserId>FONDEV\Jean Dupont</UserId>").count(),
            2
        );
        assert_eq!(quote_arg(r#"a"b"#), r#""a\"b""#);
        assert_eq!(quote_arg(""), r#""""#);
        assert_eq!(quote_arg(r"C:\Zoé\x"), r"C:\Zoé\x");
    }

    #[cfg(windows)]
    #[test]
    fn the_launcher_sits_next_to_the_daemon() {
        assert_eq!(
            launcher_for(std::path::Path::new(
                r"C:\Users\Jean Dupont\AppData\Local\Fondation\bin\fondationd.exe"
            )),
            PathBuf::from(
                r"C:\Users\Jean Dupont\AppData\Local\Fondation\bin\fondationd-launcher.exe"
            )
        );
    }

    #[test]
    fn task_xml_has_logon_trigger_and_restart() {
        let s = spec(r"C:\f\fondationd.exe", r"C:\d", &["up"]);
        let xml = task_xml(
            &s,
            r"PC\zoé",
            "S-1-5-21-1-2-3-1001",
            std::path::Path::new(r"C:\f\fondationd-launcher.exe"),
        );
        let section = |tag: &str| {
            let start = xml
                .find(&format!("<{tag}>"))
                .unwrap_or_else(|| panic!("no {tag}"));
            let end = xml
                .find(&format!("</{tag}>"))
                .unwrap_or_else(|| panic!("no /{tag}"));
            xml[start..end].to_string()
        };
        let trigger = section("LogonTrigger");
        assert!(trigger.contains(r"<UserId>PC\zoé</UserId>"));
        assert!(trigger.contains("<Enabled>true</Enabled>"));
        let restart = section("RestartOnFailure");
        assert!(restart.contains("<Interval>PT1M</Interval>"));
        assert!(restart.contains("<Count>3</Count>"));
        let settings = section("Settings");
        assert!(settings.contains("<ExecutionTimeLimit>PT0S</ExecutionTimeLimit>"));
        assert!(settings.contains("<Hidden>true</Hidden>"));
        // Normal priority (4) for a daemon the user works with; 7 is "below normal".
        assert!(settings.contains("<Priority>4</Priority>"), "{settings}");
        assert!(
            settings.contains("<DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>")
        );
        assert!(settings.contains("<StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>"));
        assert!(section("Principals").contains("<LogonType>InteractiveToken</LogonType>"));
        assert!(section("Exec").contains(r#"<Command>"C:\f\fondationd-launcher.exe"</Command>"#));
        assert!(xml.contains(r"<URI>\Fondation\fondationd</URI>"));
        assert!(xml.starts_with(r#"<?xml version="1.0" encoding="UTF-16"?>"#));
    }

    #[test]
    fn task_query_tells_not_found_from_failures() {
        let status = |out: &str| parse_task_query(true, out, "").unwrap().status;
        assert_eq!(status("not-found\r\n"), ServiceStatus::NotInstalled);
        assert_eq!(
            status("state=Running\r\n"),
            ServiceStatus::Installed { running: true }
        );
        assert_eq!(
            status("state=Ready"),
            ServiceStatus::Installed { running: false }
        );
        let q = parse_task_query(
            true,
            "state=Running\r\nargs=up --data-dir \"C:\\Jean Dupont\\d\" --port 7433\r\n",
            "",
        )
        .unwrap();
        assert_eq!(
            q.arguments.as_deref(),
            Some(r#"up --data-dir "C:\Jean Dupont\d" --port 7433"#)
        );
        assert_eq!(
            parse_task_query(true, "state=Ready\nargs=", "")
                .unwrap()
                .arguments,
            None
        );
        // Access denied, a broken module, a missing command, garbage: errors, never "not
        // installed".
        let e = parse_task_query(false, "", "Access is denied.").unwrap_err();
        assert!(e.to_string().contains("Access is denied."), "{e}");
        let e = parse_task_query(false, "", "CommandNotFoundException: The term ...").unwrap_err();
        assert!(e.to_string().contains("CommandNotFoundException"), "{e}");
        assert!(parse_task_query(true, "", "").is_err());
        assert!(parse_task_query(true, "something else", "").is_err());
        assert!(parse_task_query(false, "not-found", "").is_err());
        // Only the cmdlet's own not-found error means "not installed".
        let script = query_script("Get-ScheduledTask", "fondationd");
        assert!(
            script.contains("-like 'CmdletizationQuery_NotFound*'"),
            "{script}"
        );
        assert!(!script.contains("ObjectNotFound"), "{script}");
        // UTF-8 before anything is printed; the program of the action comes back too.
        assert!(
            script.starts_with(
                "[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false; try {"
            ),
            "{script}"
        );
        assert!(
            script.contains("'exe=' + $t.Actions[0].Execute"),
            "{script}"
        );
        let q = parse_task_query(
            true,
            "state=Ready\r\nargs=up --data-dir \"C:\\Zoé\\d\"\r\nexe=\"C:\\Zoé\\fondationd-launcher.exe\"\r\n",
            "",
        )
        .unwrap();
        assert_eq!(
            q.execute.as_deref(),
            Some(r#""C:\Zoé\fondationd-launcher.exe""#)
        );
        assert_eq!(
            q.arguments.as_deref().and_then(data_dir_of),
            Some(PathBuf::from(r"C:\Zoé\d"))
        );
    }

    /// The task of another account is told by its SID; a name alone may lack its domain.
    #[test]
    fn a_task_of_another_account_is_named() {
        let q = |text: &str| parse_task_query(true, &format!("state=Ready\n{text}"), "").unwrap();
        let me = &account(r"AzureAD\Zoé", false);
        assert_eq!(
            q("user=Zoé\nsid=S-1-5-21-1-2-3-1001").other_account(me),
            None
        );
        assert_eq!(q("user=S-1-5-21-1-2-3-1001").other_account(me), None);
        // The SID `install` wrote decides, whatever a local account of the same name says.
        let described =
            "desc=Fondation daemon (fondationd), started at logon. Account: S-1-5-21-1-2-3";
        let same_name = "user=Zoé\nsid=S-1-5-21-7-7-7-1004";
        assert!(q(same_name).other_account(me).is_some());
        assert_eq!(
            q(&format!("{same_name}\n{described}-1001")).other_account(me),
            None
        );
        assert_eq!(
            q(&format!("user=Zoé\n{described}-1002")).other_account(me),
            Some("Zoé".into())
        );
        // The name does not translate: compared without its domain.
        for user in ["Zoé", "zoé", r"AzureAD\Zoé", r"CONTOSO\Zoé"] {
            assert_eq!(q(&format!("user={user}")).other_account(me), None, "{user}");
        }
        assert_eq!(
            q("user=Zoé\nsid=S-1-5-21-1-2-3-1002").other_account(me),
            Some("Zoé".into())
        );
        // Its account was deleted: only the SID is left, and it is not this one.
        assert!(q("user=S-1-5-21-9-9-9-1").other_account(me).is_some());
        assert!(q("user=gone").other_account(me).is_some());
        assert_eq!(q("args=up").other_account(me), None);
        assert_eq!(q("result=77\n").last_result, Some(77));
        assert_eq!(q("result=267011").last_result, Some(0x41303));
        assert_eq!(q("result=").last_result, None);
    }

    /// A real task (disabled, removed at the end) read back: arguments with an accent and a
    /// space, the account by its SID, the last result. Then its folder goes with it, unless the
    /// task of this PC is in there too.
    #[cfg(windows)]
    #[test]
    fn a_registered_task_is_read_back_and_its_folder_removed_windows() {
        let name = format!("test-{}", std::process::id());
        let s = spec(
            r"C:\no such\fondationd.exe",
            r"C:\d",
            &["up", "--data-dir", r"C:\Zoé d", "--port", "7500", "--share"],
        );
        let me = crate::windows::current_account().unwrap();
        let launcher = std::path::Path::new(r"C:\no such\fondationd-launcher.exe");
        let xml = task_xml(&s, &me.name, &me.sid, launcher)
            .replace("<Enabled>true</Enabled>", "<Enabled>false</Enabled>");
        let had_one = task::query_with_name("Get-ScheduledTask", "fondationd")
            .unwrap()
            .status
            != ServiceStatus::NotInstalled;
        task::register_for_test(&name, &xml);
        let q = task::query_with_name("Get-ScheduledTask", &name);
        task::delete_for_test(&name);
        let q = q.unwrap();
        assert_eq!(q.status, ServiceStatus::Installed { running: false });
        assert_eq!(
            q.arguments.as_deref().map(split_args),
            Some(s.args.clone()),
            "{q:?}"
        );
        assert_eq!(q.sid.as_deref(), Some(me.sid.as_str()), "{q:?}");
        assert_eq!(q.described.as_deref(), Some(me.sid.as_str()), "{q:?}");
        assert_eq!(q.other_account(&me), None);
        assert_eq!(q.last_result, Some(0x41303), "has not run yet");
        let out = task::powershell(&remove_folder_script("Fondation")).unwrap();
        assert!(out.status.success(), "{out:?}");
        let there = task::powershell(
            "$s = New-Object -ComObject Schedule.Service; $s.Connect(); $n = @($s.GetFolder('\\').GetFolders(0) | Where-Object { $_.Name -eq 'Fondation' }).Count; \"folders=$n\"",
        )
        .unwrap();
        let there = String::from_utf8_lossy(&there.stdout).trim().to_string();
        assert_eq!(there, format!("folders={}", u8::from(had_one)));
    }

    /// `schtasks` prints the system's sentence for "access denied", its accents lost.
    #[cfg(windows)]
    #[test]
    fn access_denied_is_read_in_the_language_of_the_system_windows() {
        let sentence = io::Error::from_raw_os_error(5).to_string();
        let sentence = sentence.split(" (os error").next().unwrap();
        let lossy: String = sentence
            .chars()
            .map(|c| if c.is_ascii() { c } else { '\u{FFFD}' })
            .collect();
        assert!(is_access_denied(&format!("ERROR: {lossy}\r\n")), "{lossy}");
        assert!(!is_access_denied(
            "ERROR: The task XML is missing a required element."
        ));
    }

    /// Only a SID of this PC that names nobody is a deleted account: one of a domain may be out of
    /// reach for now.
    #[cfg(windows)]
    #[test]
    fn a_sid_without_a_name_is_a_deleted_account_windows() {
        use crate::windows::{current_account, is_deleted_account, local_accounts_sid};
        let pc = local_accounts_sid().unwrap();
        assert!(pc.starts_with("S-1-5-21-"), "{pc}");
        assert!(is_deleted_account(&format!("{pc}-4294967000")));
        // The built-in administrator of this PC.
        assert!(!is_deleted_account(&format!("{pc}-500")));
        for elsewhere in ["S-1-5-21-1-2-3-1001", "S-1-12-1-1-2-3-4"] {
            assert!(!is_deleted_account(elsewhere), "{elsewhere}");
            let e = foreign_task(elsewhere, "removed").to_string();
            assert!(
                e.contains("cannot be found now") && e.contains("schtasks /Delete"),
                "{e}"
            );
        }
        assert!(!is_deleted_account(&current_account().unwrap().sid));
        for not_a_sid in ["S-1-5-32-544", "Zoé", "S-1-x"] {
            assert!(!is_deleted_account(not_a_sid), "{not_a_sid}");
        }
    }

    /// A folder that does not exist, or that holds a task, is left alone; the script never fails.
    #[cfg(windows)]
    #[test]
    fn removing_a_missing_task_folder_is_quiet_windows() {
        let out = task::powershell(&remove_folder_script("no-such-folder-fondation")).unwrap();
        assert!(out.status.success(), "{out:?}");
        assert!(out.stdout.is_empty() && out.stderr.is_empty(), "{out:?}");
    }

    #[test]
    fn retried_tries_three_times_then_gives_the_last_error() {
        let gap = std::time::Duration::from_millis(1);
        let mut n = 0;
        let e = retried(3, gap, || -> io::Result<()> {
            n += 1;
            Err(io::Error::other(format!("try {n}")))
        })
        .unwrap_err();
        assert_eq!((n, e.to_string()), (3, "try 3".to_string()));
        let mut n = 0;
        let v = retried(3, gap, || {
            n += 1;
            if n < 2 {
                Err(io::Error::other("busy"))
            } else {
                Ok(n)
            }
        })
        .unwrap();
        assert_eq!(v, 2);
    }

    /// The query's script prints accented text on stdout and stderr as UTF-8.
    #[cfg(windows)]
    #[test]
    fn the_query_script_prints_utf8() {
        let out = task::powershell(&utf8_script(
            "'args=up --data-dir C:\\Zoé\\Élise'; [Console]::Error.WriteLine('Accès refusé')",
        ))
        .unwrap();
        assert!(out.status.success(), "{out:?}");
        assert_eq!(
            String::from_utf8(out.stdout).unwrap().trim(),
            r"args=up --data-dir C:\Zoé\Élise"
        );
        assert_eq!(
            String::from_utf8(out.stderr).unwrap().trim(),
            "Accès refusé"
        );
    }

    /// The real query: a task name that does not exist is "not installed"; a command that does
    /// not exist (also ObjectNotFound in PowerShell) is an error.
    #[cfg(windows)]
    #[test]
    fn the_real_query_tells_a_missing_task_from_a_missing_command() {
        let missing_task =
            task::query_with_name("Get-ScheduledTask", "no-such-task-fondation").unwrap();
        assert_eq!(missing_task.status, ServiceStatus::NotInstalled);
        let e = task::query_with_name("Get-ScheduledTaskNoSuchCommand", "fondationd").unwrap_err();
        assert!(e.to_string().contains("CommandNotFoundException"), "{e}");
    }

    #[test]
    fn task_arguments_split_back_and_name_the_data_dir() {
        let args = [
            "up",
            "--data-dir",
            r"C:\Users\Jean Dupont\R&D\",
            r#"a"b"#,
            "",
            r"C:\Zoé\x",
        ];
        let line = args
            .iter()
            .map(|a| quote_arg(a))
            .collect::<Vec<_>>()
            .join(" ");
        assert_eq!(split_args(&line), args);
        assert_eq!(
            data_dir_of(&line),
            Some(PathBuf::from(r"C:\Users\Jean Dupont\R&D\"))
        );
        assert_eq!(
            data_dir_of("up --data-dir=D:\\x"),
            Some(PathBuf::from(r"D:\x"))
        );
        assert_eq!(data_dir_of("up --port 7433"), None);
    }

    fn account(name: &str, service: bool) -> Account {
        Account {
            name: name.into(),
            sid: "S-1-5-21-1-2-3-1001".into(),
            service,
        }
    }

    #[test]
    fn a_service_account_is_refused_by_name() {
        let e = check_account(&account(r"NT AUTHORITY\SYSTEM", true)).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::PermissionDenied);
        assert!(e.to_string().contains(r"NT AUTHORITY\SYSTEM"), "{e}");
        check_account(&account(r"PC\Zoé", false)).unwrap();
    }

    /// Installing as SYSTEM is refused before any folder is touched, whoever runs the test.
    #[cfg(windows)]
    #[test]
    fn install_refuses_a_service_account() {
        let tmp = tempfile::tempdir().unwrap();
        let data = tmp.path().join("data");
        let s = ServiceSpec {
            exe: tmp.path().join("fondationd.exe"),
            args: vec!["up".into()],
            data_dir: data.clone(),
        };
        let e = task::install(&s, &account(r"NT AUTHORITY\SYSTEM", true)).unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::PermissionDenied, "{e}");
        assert!(e.to_string().contains("service account"), "{e}");
        assert!(!data.exists());
    }
}
