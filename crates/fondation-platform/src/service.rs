//! Starting the daemon at logon: a launchd agent on macOS, a scheduled task on Windows
//! (`Fondation\fondationd`, never an SCM service). Linux has neither: `Unsupported`.
//!
//! macOS: `~/Library/LaunchAgents/com.ultra.fondationd.plist` (`RunAtLoad`, `KeepAlive`, stdout
//! and stderr to `fondationd.log` and `fondationd.err.log` in the data directory), loaded with
//! `launchctl load -w`.
//!
//! Windows: a task XML (logon trigger of the current user, interactive token, least privilege,
//! restart on failure 3 times 1 minute apart, no run time limit, hidden), registered with
//! `schtasks /Create /TN "Fondation\fondationd" /XML <file> /F` and then started with
//! `schtasks /Run`. The daemon writes its own log file there (no stdout redirection).

use std::io;
use std::path::PathBuf;

/// What the logon job runs: `exe args...`. `data_dir` holds the macOS logs and is the Windows
/// working directory.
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
        task::install(spec)
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        let _ = spec;
        Err(unsupported())
    }
}

/// Stops and removes the logon job. Nothing installed is not an error.
pub fn uninstall() -> io::Result<()> {
    #[cfg(target_os = "macos")]
    {
        launchd::uninstall()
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

/// The Task Scheduler definition run at `user_id`'s logon.
#[cfg(any(windows, test))]
fn task_xml(spec: &ServiceSpec, user_id: &str) -> String {
    let user = xml_text(user_id);
    let exe = spec.exe.to_string_lossy();
    let command = xml_text(&format!("\"{}\"", exe.trim_matches('"')));
    let args = xml_text(
        &spec
            .args
            .iter()
            .map(|a| quote_arg(a))
            .collect::<Vec<_>>()
            .join(" "),
    );
    let workdir = xml_text(&spec.data_dir.to_string_lossy());
    format!(
        r#"<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Fondation daemon (fondationd), started at logon.</Description>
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
    <Priority>7</Priority>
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

#[cfg(windows)]
mod task {
    use super::{ServiceSpec, ServiceStatus, TASK_NAME, task_xml};
    use std::io;
    use std::process::{Command, Output, Stdio};

    /// The user whose logon starts the task: `USERDOMAIN\USERNAME`. A machine account
    /// (`NAME$`, i.e. SYSTEM run with a user's profile environment) names no user: the
    /// profile folder's name (`USERPROFILE`) is used instead.
    fn current_user_id() -> io::Result<String> {
        let var = |k: &str| std::env::var(k).ok().filter(|v| !v.trim().is_empty());
        match var("USERNAME") {
            Some(name) if !name.ends_with('$') => Ok(match var("USERDOMAIN") {
                Some(domain) => format!(r"{domain}\{name}"),
                None => name,
            }),
            _ => var("USERPROFILE")
                .and_then(|p| {
                    std::path::Path::new(&p)
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                })
                .ok_or_else(|| io::Error::other("cannot tell the current user (USERNAME)")),
        }
    }

    fn schtasks(args: &[&str]) -> io::Result<Output> {
        Command::new("schtasks.exe")
            .args(args)
            .stdin(Stdio::null())
            .output()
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

    fn installed() -> io::Result<bool> {
        Ok(schtasks(&["/Query", "/TN", TASK_NAME])?.status.success())
    }

    pub(super) fn install(spec: &ServiceSpec) -> io::Result<()> {
        let user = current_user_id()?;
        // Also the working directory: it must exist when the task starts.
        crate::secret_file::ensure_private_dir(&spec.data_dir)?;
        // UTF-16 with a byte order mark, as the XML declaration says.
        let mut bytes = vec![0xFF, 0xFE];
        for u in task_xml(spec, &user).encode_utf16() {
            bytes.extend_from_slice(&u.to_le_bytes());
        }
        let file = std::env::temp_dir().join(format!(
            "fondationd-task-{}-{}.xml",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |d| d.as_nanos())
        ));
        std::fs::write(&file, bytes)?;
        // A running instance keeps the old definition: stop it so /Run starts the new one.
        if installed()? {
            let _ = schtasks(&["/End", "/TN", TASK_NAME]);
        }
        let created = schtasks(&[
            "/Create",
            "/TN",
            TASK_NAME,
            "/XML",
            &file.to_string_lossy(),
            "/F",
        ]);
        let _ = std::fs::remove_file(&file);
        let created = created?;
        if !created.status.success() {
            return Err(failed("/Create", &created));
        }
        let run = schtasks(&["/Run", "/TN", TASK_NAME])?;
        if !run.status.success() {
            return Err(failed("/Run", &run));
        }
        Ok(())
    }

    pub(super) fn uninstall() -> io::Result<()> {
        if !installed()? {
            return Ok(());
        }
        let _ = schtasks(&["/End", "/TN", TASK_NAME]);
        let out = schtasks(&["/Delete", "/TN", TASK_NAME, "/F"])?;
        if !out.status.success() {
            return Err(failed("/Delete", &out));
        }
        Ok(())
    }

    pub(super) fn status() -> io::Result<ServiceStatus> {
        if !installed()? {
            return Ok(ServiceStatus::NotInstalled);
        }
        // `schtasks /Query` prints a localized status; the ScheduledTask module's `State` is
        // the enum name (`Ready`, `Running`, `Disabled`).
        let (folder, name) = TASK_NAME.rsplit_once('\\').unwrap_or(("", TASK_NAME));
        let script = format!(
            "(Get-ScheduledTask -TaskPath '\\{folder}\\' -TaskName '{name}' -ErrorAction Stop).State"
        );
        let out = Command::new("powershell.exe")
            .args(["-NoProfile", "-NonInteractive", "-Command", &script])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()?;
        let running =
            out.status.success() && String::from_utf8_lossy(&out.stdout).trim() == "Running";
        Ok(ServiceStatus::Installed { running })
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
        let xml = task_xml(&s, r"FONDEV\Jean Dupont");
        assert!(
            xml.contains(
                r#"<Command>"C:\Users\Jean Dupont\AppData\Local\Fondation\bin\fondationd.exe"</Command>"#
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
            r"<WorkingDirectory>C:\Users\Jean Dupont\AppData\Local\Fondation\data</WorkingDirectory>"
        ));
        assert_eq!(
            xml.matches(r"<UserId>FONDEV\Jean Dupont</UserId>").count(),
            2
        );
        assert_eq!(quote_arg(r#"a"b"#), r#""a\"b""#);
        assert_eq!(quote_arg(""), r#""""#);
        assert_eq!(quote_arg(r"C:\Zoé\x"), r"C:\Zoé\x");
    }

    #[test]
    fn task_xml_has_logon_trigger_and_restart() {
        let xml = task_xml(&spec(r"C:\f\fondationd.exe", r"C:\d", &["up"]), r"PC\zoé");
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
        assert!(section("Principals").contains("<LogonType>InteractiveToken</LogonType>"));
        assert!(xml.contains(r"<URI>\Fondation\fondationd</URI>"));
        assert!(xml.starts_with(r#"<?xml version="1.0" encoding="UTF-16"?>"#));
    }
}
