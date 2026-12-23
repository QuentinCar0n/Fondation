//! `fondationd service`: the arguments of the logon job, and on Windows the checks around the
//! scheduled task.
//!
//! Windows `install`, in this order: refuses a service account before it touches the data
//! directory; makes the data directory absolute once (arguments, working directory, lock wait,
//! messages); refuses to run inside the task's own daemon (an app terminal or an agent, which
//! `schtasks /End` would stop half way); refuses to start a second daemon next to one it did not
//! start (a `fondationd up` run by hand), says which (pid and port); and only reports success
//! once the task's daemon answers, with the port it really answers on. An option that is not
//! given (`--data-dir`, `--port`, `--share`) keeps what the installed task has, and the values
//! written are printed. A data directory other accounts can write to is refused. `uninstall`
//! refuses to run inside the task's daemon too, and says when a daemon still runs on the data
//! directory. `status` names a missing data directory and what the last run ended with. The data
//! directory meant is the one given, else the installed task's, else the default one.
//! "Inside" is an ancestor (the launcher, or the live holder of the data directory), or, where
//! a parent has exited (Git Bash), the `FONDATION_DAEMON_PID` the supervised daemon leaves to
//! its terminals and agents, when it names the task's live daemon.

use std::path::Path;
#[cfg(any(windows, test))]
use std::path::PathBuf;

/// What `fondationd up` gets from the logon job: `up [--data-dir <absolute>] --port <port>
/// [--share]`. `data_dir` is the `--data-dir` the user gave, if any (Windows passes it; the
/// launchd plist never did and keeps its text).
pub fn service_args(port: u16, share: bool, data_dir: Option<&Path>) -> Vec<String> {
    let mut args = vec!["up".to_string()];
    if let Some(d) = data_dir {
        let abs = std::path::absolute(d).unwrap_or_else(|_| d.to_path_buf());
        args.push("--data-dir".into());
        args.push(abs.to_string_lossy().into_owned());
    }
    args.push("--port".into());
    args.push(port.to_string());
    if share {
        args.push("--share".into());
    }
    args
}

/// The options of `service install`; `None`: not given.
#[cfg(any(windows, test))]
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Options {
    pub data_dir: Option<PathBuf>,
    pub port: Option<u16>,
    pub share: Option<bool>,
}

#[cfg(any(windows, test))]
impl Options {
    /// What the installed task's arguments ([`service_args`]) say.
    fn installed(args: &[String]) -> Self {
        use fondation_platform::daemon::option_value;
        Self {
            data_dir: option_value(args, "--data-dir").map(PathBuf::from),
            port: option_value(args, "--port").and_then(|p| p.to_str()?.parse().ok()),
            share: Some(args.iter().any(|a| a == "--share")),
        }
    }

    /// What the installed task's arguments hold that `service install` would drop or change: an
    /// option it does not know (`--host`), a value it cannot read, and, unless `data_dir_given`,
    /// a relative data folder, which means another folder in a terminal than in the task.
    fn not_kept(args: &[String], data_dir_given: bool) -> Vec<String> {
        let mut out = Vec::new();
        let mut args = args.iter().skip(1).peekable();
        while let Some(arg) = args.next() {
            let (name, inline) = match arg.split_once('=') {
                Some((name, value)) if name.starts_with("--") => (name, Some(value.to_string())),
                _ => (arg.as_str(), None),
            };
            if name == "--share" && inline.is_none() {
                continue;
            }
            let value = inline.or_else(|| args.next_if(|v| !v.starts_with("--")).cloned());
            let kept = match (name, &value) {
                ("--port", Some(port)) => port.parse::<u16>().is_ok(),
                ("--data-dir", Some(dir)) => data_dir_given || Path::new(dir).is_absolute(),
                _ => false,
            };
            if !kept {
                out.push(match value {
                    Some(value) => format!("{name} {value}"),
                    None => name.to_string(),
                });
            }
        }
        out
    }

    /// These options, those not given taken from the installed task's.
    fn or(self, installed: Self) -> Self {
        Self {
            data_dir: self.data_dir.or(installed.data_dir),
            port: self.port.or(installed.port),
            share: self.share.or(installed.share),
        }
    }
}

/// `ERROR_DIRECTORY` of Task Scheduler: the folder the task starts in is not there. An older
/// build started it in the data folder.
#[cfg(any(windows, test))]
const FOLDER_MISSING: u32 = 0x8007_010B;

/// What the last run of the task ended with, for `service status`; `None` when there is nothing
/// to say (it runs, never ran, or ended well).
#[cfg(any(windows, test))]
fn last_result_text(running: bool, code: Option<u32>) -> Option<String> {
    use fondation_platform::daemon::{EXIT_DATA_DIR_LOCKED, EXIT_DATA_DIR_NOT_PRIVATE};
    const LOCKED: u32 = EXIT_DATA_DIR_LOCKED as u32;
    const NOT_PRIVATE: u32 = EXIT_DATA_DIR_NOT_PRIVATE as u32;
    // 0x41301: running now; 0x41303: has not run yet.
    let code = code.filter(|c| !running && !matches!(c, 0 | 0x41301 | 0x41303))?;
    Some(match code {
        LOCKED => "another fondationd held the data folder (75)".into(),
        NOT_PRIVATE => "other accounts can write to the data folder (77)".into(),
        0x41306 => "it was stopped (0x41306)".into(),
        0x8007_0002 => "the launcher was not found (0x80070002)".into(),
        FOLDER_MISSING => {
            "the folder it starts in does not exist (0x8007010b): run `fondationd service install` again".into()
        }
        c => format!("{c:#x}"),
    })
}

/// The ancestor of this process that `schtasks /End` would stop with the task: the launcher,
/// or the daemon that holds the data directory (`holder_pid`: from its sidecar, and only while
/// a daemon holds the directory's lock), when that ancestor is `fondationd.exe` or the launcher.
#[cfg(any(windows, test))]
fn ended_with_the_task(
    ancestors: &[fondation_platform::process::Ancestor],
    holder_pid: Option<u32>,
) -> Option<&fondation_platform::process::Ancestor> {
    use fondation_platform::daemon::{DAEMON_EXE, LAUNCHER_EXE};
    ancestors.iter().find(|a| {
        a.exe.eq_ignore_ascii_case(LAUNCHER_EXE)
            || (Some(a.pid) == holder_pid && a.exe.eq_ignore_ascii_case(DAEMON_EXE))
    })
}

/// The line of `service status` for a data folder that is not there. `cannot_start`: the last run
/// could not even start the launcher, which makes the folder.
#[cfg(any(windows, test))]
fn missing_folder_text(dir: &Path, cannot_start: bool) -> String {
    let shown = fondation_platform::paths::shown(dir);
    let missing = |d: &&Path| !d.exists();
    if let Some(root) = dir.ancestors().last().filter(missing) {
        return format!(
            "Data folder: {shown} is missing, and so is {}: the daemon starts once it is there",
            fondation_platform::paths::shown(root)
        );
    }
    if cannot_start {
        return format!(
            "Data folder: {shown} is missing; run `fondationd service install` again to make it"
        );
    }
    // The highest one that is missing, when it is not the folder itself.
    let parent = dir.ancestors().skip(1).take_while(missing).last();
    let parent = parent.map_or(String::new(), |p| {
        format!(" ({} too)", fondation_platform::paths::shown(p))
    });
    format!("Data folder: {shown} is missing{parent}; it is made again, empty, at the next start")
}

/// Whether `FONDATION_DAEMON_PID` (`marker`, with `image` its executable while it runs, `None`
/// once it has exited) names the task's daemon: the live holder of the data directory
/// (`holder_pid`), or a `fondationd.exe` in a folder of `launcher_dirs` (the holder's, the
/// installed task's launcher's). A stale value (a dead pid, another program) is not.
#[cfg(any(windows, test))]
fn marker_is_the_task(
    marker: Option<u32>,
    image: Option<&Path>,
    holder_pid: Option<u32>,
    launcher_dirs: &[&Path],
) -> bool {
    let (Some(pid), Some(image)) = (marker, image) else {
        return false;
    };
    if Some(pid) == holder_pid {
        return true;
    }
    use fondation_platform::paths::same_dir;
    let is_daemon = image
        .file_name()
        .is_some_and(|n| n.eq_ignore_ascii_case(fondation_platform::daemon::DAEMON_EXE));
    is_daemon
        && image
            .parent()
            .is_some_and(|dir| launcher_dirs.iter().any(|d| same_dir(dir, d)))
}

/// Whether the daemon that holds the data directory is the task's own one.
#[cfg(any(windows, test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Verdict {
    /// The task's daemon: `install` replaces it.
    Ours,
    /// Started by hand: `install` refuses.
    Foreign,
    /// The task runs and the holder has no sidecar yet (starting, or just after a crash):
    /// wait for it, then decide again (no sidecar at all: the task's).
    WaitForSidecar,
}

#[cfg(any(windows, test))]
fn verdict(has_sidecar: bool, supervised: bool, task_running: bool) -> Verdict {
    match (task_running, has_sidecar) {
        (false, _) => Verdict::Foreign,
        (true, false) => Verdict::WaitForSidecar,
        (true, true) if supervised => Verdict::Ours,
        (true, true) => Verdict::Foreign,
    }
}

#[cfg(windows)]
pub use windows::{Action, run};

#[cfg(windows)]
mod windows {
    use std::path::{Path, PathBuf};
    use std::time::{Duration, Instant};

    use fondation_platform::service::{self, InstalledTask, ServiceSpec, ServiceStatus, TASK_NAME};

    use super::{
        FOLDER_MISSING, Options, Verdict, ended_with_the_task, last_result_text,
        marker_is_the_task, missing_folder_text, service_args, verdict,
    };
    use crate::cli_daemon;
    use crate::data_dir_lock::{SIDECAR_FILE, prepare_data_dir};
    use fondation_platform::daemon::{DAEMON_PID_ENV, data_dir_locked as lock_held};
    use fondation_platform::paths::shown;

    /// How long `install` waits for the task's daemon to answer.
    const ANSWER_WAIT: Duration = Duration::from_secs(15);
    /// How long `install` waits for the sidecar of a daemon the running task holds.
    const SIDECAR_WAIT: Duration = Duration::from_secs(5);
    /// How long `uninstall` gives the task's daemon to go before checking what is left.
    const STOP_WAIT: Duration = Duration::from_secs(5);

    /// The port of a new task.
    const DEFAULT_PORT: u16 = 7433;

    pub enum Action {
        Install(Options),
        Uninstall,
        Status,
    }

    /// The daemon that holds a data directory, as its sidecar names it.
    struct Holder {
        /// `daemon.json` was there and readable.
        sidecar: bool,
        pid: Option<u64>,
        port: Option<u64>,
        /// Started by the launcher (the logon task).
        supervised: bool,
    }

    impl std::fmt::Display for Holder {
        fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            let show = |v: Option<u64>| v.map_or_else(|| "unknown".into(), |v| v.to_string());
            write!(f, "pid {}, port {}", show(self.pid), show(self.port))
        }
    }

    fn sidecar(data_dir: &Path) -> Option<serde_json::Value> {
        std::fs::read_to_string(data_dir.join(SIDECAR_FILE))
            .ok()
            .and_then(|t| serde_json::from_str(&t).ok())
    }

    /// The daemon that answers for `data_dir` or holds its lock, if any.
    async fn holder(data_dir: &Path) -> Option<Holder> {
        let live = cli_daemon::live_daemon(data_dir).await.is_some();
        if !live && !lock_held(data_dir) {
            return None;
        }
        let side = sidecar(data_dir);
        let v = side.clone().unwrap_or_default();
        Some(Holder {
            sidecar: side.is_some(),
            pid: v["pid"].as_u64(),
            port: v["port"].as_u64(),
            supervised: v["supervised"].as_bool().unwrap_or(false),
        })
    }

    /// Refuses (with the line to print) when this process runs inside the task's daemon.
    pub(super) fn inside_the_task(command: &str, data_dir: &Path) -> Result<(), String> {
        let ancestors = fondation_platform::process::ancestors().map_err(|e| {
            format!("fondationd service {command}: cannot list the parent processes: {e}")
        })?;
        // A stale daemon.json names nobody: its pid counts only while the lock is held.
        let holder_pid = lock_held(data_dir)
            .then(|| sidecar(data_dir))
            .flatten()
            .and_then(|v| v["pid"].as_u64())
            .and_then(|p| u32::try_from(p).ok());
        let refuse = |exe: &str, pid: u32| {
            Err(format!(
                "fondationd service {command}: this runs inside the daemon of scheduled task {TASK_NAME} ({exe} pid {pid}), which schtasks /End would stop half way: run this from a terminal outside Fondation"
            ))
        };
        if let Some(a) = ended_with_the_task(&ancestors, holder_pid) {
            return refuse(&a.exe, a.pid);
        }
        // The parent chain breaks where a parent has exited (Git Bash's forked stub): the
        // marker the task's daemon leaves to its terminals and agents still says it.
        let Some(marker) = std::env::var(DAEMON_PID_ENV)
            .ok()
            .and_then(|v| v.trim().parse::<u32>().ok())
        else {
            return Ok(());
        };
        let Some(image) = fondation_platform::process::live_image(marker) else {
            return Ok(());
        };
        let holder_dir = holder_pid
            .and_then(fondation_platform::process::live_image)
            .and_then(|p| p.parent().map(Path::to_path_buf));
        let mut dirs: Vec<PathBuf> = holder_dir.into_iter().collect();
        if Some(marker) != holder_pid
            && let Ok(Some(launcher)) = service::installed_launcher()
            && let Some(dir) = launcher.parent()
        {
            dirs.push(dir.to_path_buf());
        }
        let dirs: Vec<&Path> = dirs.iter().map(PathBuf::as_path).collect();
        if marker_is_the_task(Some(marker), Some(&image), holder_pid, &dirs) {
            // No ancestor says it: the variable does, and it may have been copied by hand.
            return Err(format!(
                "fondationd service {command}: {DAEMON_PID_ENV}={marker} is set in this terminal; open a new terminal from the Start menu, or clear that variable if this is not a Fondation terminal"
            ));
        }
        Ok(())
    }

    pub async fn run(action: Action, explicit_data_dir: Option<&Path>) -> i32 {
        match action {
            Action::Install(options) => install(options).await,
            Action::Uninstall => uninstall(explicit_data_dir).await,
            Action::Status => match service::installed_task() {
                Ok(task) => {
                    for line in status_lines(task.as_ref(), explicit_data_dir) {
                        println!("{line}");
                    }
                    if let Some(note) = crate::leftovers::launcher_missing_note() {
                        println!("{note}");
                    }
                    0
                }
                Err(e) => {
                    eprintln!("fondationd service status: {e}");
                    1
                }
            },
        }
    }

    /// The data directory a command means: the one given, else the installed task's, else the
    /// default one.
    fn data_dir_or_default(dir: Option<PathBuf>) -> std::io::Result<PathBuf> {
        match dir {
            Some(d) => std::path::absolute(d),
            None => fondation_platform::paths::default_data_dir(),
        }
    }

    pub(super) fn status_lines(
        task: Option<&InstalledTask>,
        explicit: Option<&Path>,
    ) -> Vec<String> {
        let running = task.is_some_and(|t| t.running);
        let mut lines = vec![format!(
            "Scheduled task installed: {}, running: {running} ({TASK_NAME})",
            task.is_some()
        )];
        let Some(task) = task else {
            return lines;
        };
        if let Some(owner) = &task.other_account {
            lines.push(format!("It belongs to another account: {owner}"));
            return lines;
        }
        let options = Options::installed(&task.args);
        let dir = explicit.map(Path::to_path_buf).or(options.data_dir);
        let relative = explicit.is_none() && dir.as_ref().is_some_and(|d| d.is_relative());
        if !relative && let Ok(dir) = data_dir_or_default(dir) {
            lines.push(if dir.is_dir() {
                format!("Data folder: {}", shown(&dir))
            } else {
                missing_folder_text(&dir, task.last_result == Some(FOLDER_MISSING))
            });
        }
        let not_kept = Options::not_kept(&task.args, explicit.is_some());
        if !not_kept.is_empty() {
            lines.push(format!(
                "It has options `service install` does not write: {}",
                not_kept.join(", ")
            ));
        }
        if let Some(why) = last_result_text(running, task.last_result) {
            lines.push(format!("Its last run ended: {why}"));
        }
        lines
    }

    impl Options {
        /// These options over those of the installed `task`; the reason to print when
        /// `service install` may not replace it, or would not keep what it has.
        pub(super) fn over(self, task: &InstalledTask) -> Result<Self, String> {
            if let Some(owner) = &task.other_account {
                return Err(service::foreign_task(owner, "replaced").to_string());
            }
            let not_kept = Self::not_kept(&task.args, self.data_dir.is_some());
            if !not_kept.is_empty() {
                return Err(format!(
                    "scheduled task {TASK_NAME} has options this command does not write and would drop: {}. Run `fondationd service uninstall` first, then `service install` with the options you want (--data-dir with a full path, --port, --share)",
                    not_kept.join(", ")
                ));
            }
            Ok(self.or(Self::installed(&task.args)))
        }
    }

    /// The logon job for `exe`: the data directory made absolute once, for the arguments (when
    /// the user named it) and the working directory alike.
    pub(super) fn install_spec(
        exe: PathBuf,
        data_dir: &Path,
        explicit: bool,
        port: u16,
        share: bool,
    ) -> std::io::Result<ServiceSpec> {
        let data_dir = std::path::absolute(data_dir)?;
        Ok(ServiceSpec {
            exe,
            args: service_args(port, share, explicit.then_some(data_dir.as_path())),
            data_dir,
        })
    }

    async fn install(given: Options) -> i32 {
        // First: nothing of the data directory is touched for a service account.
        if let Err(e) = service::check_this_account() {
            eprintln!("fondationd service install: {e}");
            return 1;
        }
        // Running it again without an option restarts the daemon as it was.
        let options = match service::installed_task() {
            // Before anything is made for a task that will not be registered.
            Ok(Some(task)) => match given.over(&task) {
                Ok(options) => options,
                Err(why) => {
                    eprintln!("fondationd service install: {why}");
                    return 1;
                }
            },
            Ok(None) => given,
            Err(e) => {
                eprintln!("fondationd service install: {e}");
                return 1;
            }
        };
        let port = options.port.unwrap_or(DEFAULT_PORT);
        let share = options.share.unwrap_or(false);
        let explicit = options.data_dir.is_some();
        // The task runs the launcher: a launcher an interrupted update left missing comes
        // back first, as at `fondationd up`; a missing one is refused.
        crate::leftovers::restore_launcher();
        if let Err(e) = std::env::current_exe().and_then(|exe| service::existing_launcher(&exe)) {
            eprintln!("fondationd service install: {e}");
            return 1;
        }
        let spec = match data_dir_or_default(options.data_dir)
            .and_then(|dir| install_spec(std::env::current_exe()?, &dir, explicit, port, share))
        {
            Ok(spec) => spec,
            Err(e) => {
                eprintln!("fondationd service install: {e}");
                return 1;
            }
        };
        let data_dir = spec.data_dir.clone();
        if let Err(line) = inside_the_task("install", &data_dir) {
            eprintln!("{line}");
            return 1;
        }
        if let Some(mut h) = holder(&data_dir).await {
            let task_running = match service::status() {
                Ok(st) => st == ServiceStatus::Installed { running: true },
                Err(e) => {
                    eprintln!("fondationd service install: {e}");
                    return 1;
                }
            };
            let mut v = verdict(h.sidecar, h.supervised, task_running);
            if v == Verdict::WaitForSidecar {
                let t0 = Instant::now();
                while t0.elapsed() < SIDECAR_WAIT {
                    tokio::time::sleep(Duration::from_millis(200)).await;
                    match holder(&data_dir).await {
                        Some(again) if again.sidecar => {
                            h = again;
                            break;
                        }
                        // Gone meanwhile (a crash): the task's launcher starts it again.
                        None => break,
                        Some(_) => {}
                    }
                }
                v = if h.sidecar {
                    verdict(true, h.supervised, task_running)
                } else {
                    // Still no sidecar while the task runs: the task's daemon (starting, or
                    // store unavailable from an older build).
                    Verdict::Ours
                };
            }
            if v == Verdict::Foreign {
                eprintln!(
                    "fondationd service install: another fondationd holds {} ({h}); stop it first, the task would not start next to it",
                    data_dir.display()
                );
                return 1;
            }
        }
        match prepare_data_dir(&data_dir) {
            Ok(None) => {}
            Ok(Some(warning)) => eprintln!("fondationd service install: warning: {warning}"),
            Err(why) => {
                eprintln!("fondationd service install: {why}");
                return 1;
            }
        }
        if let Err(e) = service::install(&spec) {
            eprintln!("fondationd service install: {e}");
            return 1;
        }
        println!("Data folder: {}", shown(&data_dir));
        println!("Port: {port}");
        println!(
            "Share: {}",
            if share {
                "yes (every network interface; --no-share for this PC only)"
            } else {
                "no (this PC only)"
            }
        );
        let t0 = Instant::now();
        while t0.elapsed() < ANSWER_WAIT {
            if cli_daemon::live_daemon(&data_dir).await.is_some() {
                let answers = cli_daemon::sidecar_port(&data_dir).unwrap_or(port);
                if answers == port {
                    println!(
                        "Installed and started scheduled task {TASK_NAME}; the daemon answers on port {answers}"
                    );
                } else {
                    println!(
                        "Installed and started scheduled task {TASK_NAME}; the daemon answers on port {answers}, not on the requested port {port}"
                    );
                }
                return 0;
            }
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
        let err_log = fondation_platform::paths::logs_dir(&data_dir)
            .join(fondation_platform::daemon::ERR_LOG);
        eprintln!(
            "fondationd service install: scheduled task {TASK_NAME} is installed, but its daemon did not answer within {} s; see {}",
            ANSWER_WAIT.as_secs(),
            err_log.display()
        );
        1
    }

    async fn uninstall(explicit: Option<&Path>) -> i32 {
        // Read before the task goes: it names the directory its daemon holds.
        let installed = || {
            let task = service::installed_task().ok().flatten()?;
            let dir = Options::installed(&task.args).data_dir;
            // A relative one is not a folder of this terminal's.
            dir.filter(|d| d.is_absolute())
        };
        let data_dir = match data_dir_or_default(explicit.map(Path::to_path_buf).or_else(installed))
        {
            Ok(dir) => dir,
            Err(e) => {
                eprintln!("fondationd service uninstall: {e}");
                return 1;
            }
        };
        if let Err(line) = inside_the_task("uninstall", &data_dir) {
            eprintln!("{line}");
            return 1;
        }
        match service::uninstall() {
            Ok(true) => println!("Uninstalled scheduled task {TASK_NAME}"),
            Ok(false) => println!("Scheduled task {TASK_NAME} is not installed"),
            Err(e) => {
                eprintln!("fondationd service uninstall: {e}");
                return 1;
            }
        }
        let t0 = Instant::now();
        while lock_held(&data_dir) && t0.elapsed() < STOP_WAIT {
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        if let Some(h) = holder(&data_dir).await {
            println!(
                "A fondationd still runs on {} ({h}); the task did not start it, stop it yourself",
                data_dir.display()
            );
        }
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_platform::process::Ancestor;

    #[test]
    fn service_args_name_the_data_dir_only_when_given() {
        assert_eq!(service_args(7433, false, None), ["up", "--port", "7433"]);
        assert_eq!(
            service_args(7499, true, None),
            ["up", "--port", "7499", "--share"]
        );
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("Jean Dupont").join("data");
        let args = service_args(7433, false, Some(&dir));
        assert_eq!(
            args,
            [
                "up".to_string(),
                "--data-dir".into(),
                dir.to_string_lossy().into_owned(),
                "--port".into(),
                "7433".into()
            ]
        );
        // A relative folder is made absolute: the task starts in another folder.
        let rel = service_args(7433, false, Some(Path::new("rel-data")));
        let abs = std::path::Path::new(&rel[2]);
        assert!(abs.is_absolute(), "{rel:?}");
        assert_eq!(abs, std::env::current_dir().unwrap().join("rel-data"));
    }

    /// `service install` again without an option writes what the task has; an option given wins.
    #[test]
    fn options_not_given_come_from_the_installed_task() {
        let tmp = std::env::temp_dir().join("Jean Dupont");
        let was = Options::installed(&service_args(7500, true, Some(&tmp)));
        assert_eq!(
            was,
            Options {
                data_dir: Some(tmp.clone()),
                port: Some(7500),
                share: Some(true)
            }
        );
        assert_eq!(Options::default().or(was.clone()), was);
        let changed = Options {
            data_dir: Some("other".into()),
            port: Some(1),
            share: Some(false),
        };
        assert_eq!(changed.clone().or(was), changed);
        let plain = Options::installed(&service_args(7433, false, None));
        assert_eq!((plain.data_dir, plain.share), (None, Some(false)));
    }

    /// A task made by hand: what `service install` would drop is named.
    #[test]
    fn options_install_would_drop_are_named() {
        let not_kept = |line: &str, given: bool| {
            let args: Vec<String> = line.split(' ').map(str::to_string).collect();
            Options::not_kept(&args, given)
        };
        let abs = std::env::temp_dir().join("d");
        let ours = service_args(7500, true, Some(&abs));
        assert_eq!(Options::not_kept(&ours, false), Vec::<String>::new());
        assert_eq!(
            not_kept("up --host 192.168.1.5 --port=7433 --verbose --share", false),
            ["--host 192.168.1.5", "--verbose"]
        );
        assert_eq!(not_kept("up --port many", false), ["--port many"]);
        assert_eq!(not_kept("up --data-dir data", false), ["--data-dir data"]);
        assert_eq!(not_kept("up --data-dir=data", true), Vec::<String>::new());
    }

    /// `install` stops before it makes a folder: the task of another account, options it would
    /// drop.
    #[cfg(windows)]
    #[test]
    fn install_refuses_the_task_it_cannot_replace_windows() {
        let task =
            |args: &[&str], other: Option<&str>| fondation_platform::service::InstalledTask {
                running: false,
                args: args.iter().map(|a| a.to_string()).collect(),
                last_result: None,
                other_account: other.map(str::to_string),
            };
        let e = Options::default()
            .over(&task(&["up"], Some("Zoé")))
            .unwrap_err();
        assert!(e.contains("belongs to another account (Zoé)"), "{e}");
        assert!(e.contains("in the session of Zoé"), "{e}");
        // Nobody can open the session of an account that has no name.
        let e = Options::default()
            .over(&task(&["up"], Some("S-1-5-21-1-2-3-1001")))
            .unwrap_err();
        assert!(e.contains("an administrator can remove its task"), "{e}");
        let e = Options::default()
            .over(&task(&["up", "--host", "10.0.0.2"], None))
            .unwrap_err();
        assert!(e.contains("--host 10.0.0.2"), "{e}");
        let kept = Options::default().over(&task(&["up", "--port", "7500"], None));
        assert_eq!(kept.unwrap().port, Some(7500));
    }

    #[test]
    fn a_missing_data_folder_is_told_with_what_is_missing_above_it() {
        let tmp = tempfile::tempdir().unwrap();
        let gone = tmp.path().join("gone");
        let text = missing_folder_text(&gone, false);
        assert!(
            text.contains("at the next start") && !text.contains("too"),
            "{text}"
        );
        let text = missing_folder_text(&gone.join("a").join("data"), false);
        assert!(
            text.contains(&format!("({} too)", gone.display())),
            "{text}"
        );
        let text = missing_folder_text(&gone, true);
        assert!(text.contains("service install` again"), "{text}");
        assert!(!text.contains("next start"), "{text}");
        #[cfg(windows)]
        {
            let free = (b'G'..=b'Z')
                .rev()
                .map(|l| format!("{}:\\", char::from(l)))
                .find(|l| !Path::new(l).exists())
                .unwrap();
            let text = missing_folder_text(&Path::new(&free).join("Fondation"), false);
            assert!(text.contains(&format!("so is {free}:")), "{text}");
        }
    }

    #[test]
    fn the_last_result_of_the_task_is_told_in_words() {
        for quiet in [None, Some(0), Some(0x41301), Some(0x41303)] {
            assert_eq!(last_result_text(false, quiet), None);
        }
        assert_eq!(last_result_text(true, Some(1)), None);
        for (code, words) in [
            (75, "another fondationd"),
            (77, "other accounts can write"),
            (0x8007_010B, "service install` again"),
            (0xC000_0005, "0xc0000005"),
        ] {
            let text = last_result_text(false, Some(code)).unwrap();
            assert!(text.contains(words), "{text}");
        }
    }

    #[cfg(windows)]
    #[test]
    fn status_names_a_missing_data_folder_and_the_last_result_windows() {
        let tmp = tempfile::tempdir().unwrap();
        let gone = tmp.path().join("gone");
        let mut task = fondation_platform::service::InstalledTask {
            running: false,
            args: service_args(7433, false, Some(&gone)),
            last_result: Some(77),
            other_account: None,
        };
        let text = windows::status_lines(Some(&task), None).join("\n");
        assert!(text.contains("installed: true, running: false"), "{text}");
        assert!(text.contains("gone is missing"), "{text}");
        assert!(text.contains("(77)"), "{text}");
        let text = windows::status_lines(Some(&task), Some(tmp.path())).join("\n");
        assert!(!text.contains("missing"), "{text}");
        task.other_account = Some("Zoé".into());
        let text = windows::status_lines(Some(&task), None).join("\n");
        assert!(text.contains("another account: Zoé"), "{text}");
        assert_eq!(windows::status_lines(None, None).len(), 1);
    }

    #[test]
    fn install_refuses_inside_the_launcher_or_the_holder() {
        let a = |pid, exe: &str| Ancestor {
            pid,
            exe: exe.into(),
        };
        let shell = [a(10, "pwsh.exe"), a(9, "explorer.exe")];
        assert_eq!(ended_with_the_task(&shell, Some(42)), None);
        // An app terminal: the daemon (the sidecar's pid) is an ancestor.
        let terminal = [a(10, "pwsh.exe"), a(42, "fondationd.exe"), a(7, "x.exe")];
        assert_eq!(ended_with_the_task(&terminal, Some(42)), Some(&terminal[1]));
        // No sidecar (daemon starting): the launcher above it still counts, in any case.
        let agent = [
            a(11, "node.exe"),
            a(43, "fondationd.exe"),
            a(5, "FONDATIOND-LAUNCHER.EXE"),
        ];
        assert_eq!(ended_with_the_task(&agent, None), Some(&agent[2]));
        // A fondationd that is not the holder (another data directory, by hand) does not.
        assert_eq!(ended_with_the_task(&terminal, Some(99)), None);
        // A holder pid now taken by another program (stale sidecar, reused pid) does not.
        let reused = [a(10, "pwsh.exe"), a(42, "explorer.exe")];
        assert_eq!(ended_with_the_task(&reused, Some(42)), None);
    }

    #[test]
    fn the_marker_counts_only_for_the_tasks_live_daemon() {
        let bin = Path::new(r"C:\Users\Zoé\AppData\Local\Fondation\bin");
        let daemon = bin.join("fondationd.exe");
        let other = &Path::new(r"D:\tools").join("fondationd.exe");
        // No marker, or a dead pid: nothing.
        assert!(!marker_is_the_task(None, Some(&daemon), Some(42), &[bin]));
        assert!(!marker_is_the_task(Some(42), None, Some(42), &[bin]));
        // The live holder of the data directory.
        assert!(marker_is_the_task(Some(42), Some(other), Some(42), &[]));
        // A fondationd.exe next to the holder's or the task's launcher, any ASCII case.
        assert!(marker_is_the_task(Some(7), Some(&daemon), None, &[bin]));
        assert!(marker_is_the_task(
            Some(7),
            Some(&bin.join("FONDATIOND.EXE")),
            Some(42),
            &[&bin.join("")]
        ));
        // A fondationd.exe elsewhere, or another program in that folder: a stale value.
        assert!(!marker_is_the_task(Some(7), Some(other), Some(42), &[bin]));
        let notepad = bin.join("notepad.exe");
        assert!(!marker_is_the_task(Some(7), Some(&notepad), None, &[bin]));
        assert!(!marker_is_the_task(Some(7), Some(&daemon), None, &[]));
    }

    /// Run by `the_marker_refuses_when_the_parent_chain_is_broken`, started through
    /// `cmd /c start /b` (which exits at once, as Git Bash's forked stub does).
    #[cfg(windows)]
    #[test]
    #[ignore = "child process of the_marker_refuses_when_the_parent_chain_is_broken"]
    fn marker_check_child() {
        let dir = std::path::PathBuf::from(std::env::var_os("FONDATION_TEST_DIR").unwrap());
        let out = std::path::PathBuf::from(std::env::var_os("FONDATION_TEST_OUT").unwrap());
        // Until the intermediate parent is gone.
        let t0 = std::time::Instant::now();
        while fondation_platform::process::ancestors()
            .unwrap()
            .first()
            .is_some_and(|a| a.exe.eq_ignore_ascii_case("cmd.exe"))
            && t0.elapsed() < std::time::Duration::from_secs(10)
        {
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        let ancestors = fondation_platform::process::ancestors().unwrap();
        let verdict = windows::inside_the_task("uninstall", &dir);
        std::fs::write(
            &out,
            format!("ancestors={ancestors:?}\nverdict={verdict:?}\n"),
        )
        .unwrap();
    }

    /// The daemon's marker refuses `uninstall` where the ancestor walk cannot: the parent has
    /// exited. A dead pid as marker is ignored. Only the check runs: the real task is never
    /// touched.
    #[cfg(windows)]
    #[test]
    fn the_marker_refuses_when_the_parent_chain_is_broken() {
        use fondation_platform::daemon::DAEMON_PID_ENV;
        use std::os::windows::process::CommandExt;
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("Zoé data");
        std::fs::create_dir_all(&dir).unwrap();
        // This process plays the task's daemon: it holds the lock and names itself.
        let lock = crate::data_dir_lock::DataDirLock::acquire(&dir).unwrap();
        lock.write_sidecar(None).unwrap();
        let run = |marker: Option<u32>, name: &str| {
            let out = tmp.path().join(name);
            let exe = std::env::current_exe().unwrap();
            let mut cmd = std::process::Command::new("cmd.exe");
            cmd.raw_arg(format!(
                "/c start \"\" /b \"{}\" --exact service_cmd::tests::marker_check_child --ignored --test-threads=1",
                exe.display()
            ))
            .env("FONDATION_TEST_DIR", &dir)
            .env("FONDATION_TEST_OUT", &out)
            .env_remove(DAEMON_PID_ENV)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
            if let Some(pid) = marker {
                cmd.env(DAEMON_PID_ENV, pid.to_string());
            }
            assert!(cmd.status().unwrap().success());
            let t0 = std::time::Instant::now();
            loop {
                if let Ok(text) = std::fs::read_to_string(&out)
                    && text.contains("verdict=")
                {
                    return text;
                }
                assert!(
                    t0.elapsed() < std::time::Duration::from_secs(30),
                    "the child never answered"
                );
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
        };
        let me = std::process::id();
        // Marker set: refused, though the parent chain is broken (no ancestor at all).
        let text = run(Some(me), "marked.txt");
        assert!(text.contains("ancestors=[]"), "{text}");
        assert!(text.contains("verdict=Err("), "{text}");
        assert!(
            text.contains(&format!(
                "{DAEMON_PID_ENV}={me} is set in this terminal; open a new terminal from the Start menu, or clear that variable if this is not a Fondation terminal"
            )),
            "{text}"
        );
        // Without the marker the broken chain alone lets it through (the bug), and a dead pid
        // as marker is ignored.
        let text = run(None, "unmarked.txt");
        assert!(text.contains("verdict=Ok(())"), "{text}");
        let mut dead = std::process::Command::new("cmd.exe")
            .args(["/c", "exit"])
            .spawn()
            .unwrap();
        let dead_pid = dead.id();
        dead.wait().unwrap();
        drop(dead);
        let text = run(Some(dead_pid), "stale.txt");
        assert!(text.contains("verdict=Ok(())"), "{text}");
        drop(lock);
    }

    #[test]
    fn the_holder_is_the_tasks_only_when_supervised_or_without_sidecar() {
        assert_eq!(verdict(true, true, true), Verdict::Ours);
        assert_eq!(verdict(true, false, true), Verdict::Foreign);
        assert_eq!(verdict(false, false, true), Verdict::WaitForSidecar);
        // The task does not run: whoever holds the directory was started by hand.
        assert_eq!(verdict(true, true, false), Verdict::Foreign);
        assert_eq!(verdict(false, false, false), Verdict::Foreign);
    }

    /// A relative `--data-dir` ends absolute in the arguments; the task starts in the folder of
    /// the programs, which exists as long as the task can run at all.
    #[cfg(windows)]
    #[test]
    fn a_relative_data_dir_is_absolute_in_the_task() {
        let cwd = std::env::current_dir().unwrap();
        let spec = windows::install_spec(
            cwd.join("fondationd.exe"),
            Path::new(r"rel data\d"),
            true,
            7433,
            false,
        )
        .unwrap();
        let abs = cwd.join(r"rel data\d");
        assert_eq!(spec.data_dir, abs);
        let xml = fondation_platform::service::task_xml(
            &spec,
            r"PC\zoé",
            "S-1-5-21-1-2-3-1001",
            Path::new(r"C:\f\fondationd-launcher.exe"),
        );
        let workdir = xml
            .split("<WorkingDirectory>")
            .nth(1)
            .and_then(|r| r.split("</WorkingDirectory>").next())
            .unwrap();
        assert_eq!(Path::new(workdir), Path::new(r"C:\f"), "{xml}");
        assert!(
            xml.contains(&format!("--data-dir \"{}\"", abs.display())),
            "{xml}"
        );
    }
}
