//! `fondationd service`: the arguments of the logon job, and on Windows the checks around the
//! scheduled task.
//!
//! Windows `install`, in this order: refuses a service account before it touches the data
//! directory; makes the data directory absolute once (arguments, working directory, lock wait,
//! messages); refuses to run inside the task's own daemon (an app terminal or an agent, which
//! `schtasks /End` would stop half way); refuses to start a second daemon next to one it did not
//! start (a `fondationd up` run by hand), says which (pid and port); and only reports success
//! once the task's daemon answers, with the port it really answers on. `uninstall` refuses to
//! run inside the task's daemon too, and says when a daemon still runs on the data directory.

use std::path::Path;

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

/// The ancestor of this process that `schtasks /End` would stop with the task: the launcher,
/// or the daemon that holds the data directory (`holder_pid`, from its sidecar).
#[cfg(any(windows, test))]
fn ended_with_the_task(
    ancestors: &[fondation_platform::process::Ancestor],
    holder_pid: Option<u32>,
) -> Option<&fondation_platform::process::Ancestor> {
    ancestors.iter().find(|a| {
        Some(a.pid) == holder_pid
            || a.exe
                .eq_ignore_ascii_case(fondation_platform::daemon::LAUNCHER_EXE)
    })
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

    use fondation_platform::service::{self, ServiceSpec, ServiceStatus, TASK_NAME};

    use super::{Verdict, ended_with_the_task, service_args, verdict};
    use crate::cli_daemon;
    use crate::data_dir_lock::{DataDirLock, LOCK_FILE, LockError, SIDECAR_FILE};

    /// How long `install` waits for the task's daemon to answer.
    const ANSWER_WAIT: Duration = Duration::from_secs(15);
    /// How long `install` waits for the sidecar of a daemon the running task holds.
    const SIDECAR_WAIT: Duration = Duration::from_secs(5);
    /// How long `uninstall` gives the task's daemon to go before checking what is left.
    const STOP_WAIT: Duration = Duration::from_secs(5);

    pub enum Action {
        Install { port: u16, share: bool },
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

    fn lock_held(data_dir: &Path) -> bool {
        data_dir.join(LOCK_FILE).exists()
            && matches!(DataDirLock::acquire(data_dir), Err(LockError::Held))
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
    fn inside_the_task(command: &str, data_dir: &Path) -> Result<(), String> {
        let ancestors = fondation_platform::process::ancestors().map_err(|e| {
            format!("fondationd service {command}: cannot list the parent processes: {e}")
        })?;
        let holder_pid = sidecar(data_dir)
            .and_then(|v| v["pid"].as_u64())
            .and_then(|p| u32::try_from(p).ok());
        match ended_with_the_task(&ancestors, holder_pid) {
            Some(a) => Err(format!(
                "fondationd service {command}: this runs inside the daemon of scheduled task {TASK_NAME} ({} pid {}), which schtasks /End would stop half way: run this from a terminal outside Fondation",
                a.exe, a.pid
            )),
            None => Ok(()),
        }
    }

    pub async fn run(action: Action, data_dir: &Path, explicit_data_dir: Option<&Path>) -> i32 {
        match action {
            Action::Install { port, share } => {
                install(data_dir, explicit_data_dir.is_some(), port, share).await
            }
            Action::Uninstall => uninstall(data_dir).await,
            Action::Status => match service::status() {
                Ok(st) => {
                    let installed = st != ServiceStatus::NotInstalled;
                    let running = matches!(st, ServiceStatus::Installed { running: true });
                    println!(
                        "Scheduled task installed: {installed}, running: {running} ({TASK_NAME})"
                    );
                    0
                }
                Err(e) => {
                    eprintln!("fondationd service status: {e}");
                    1
                }
            },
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

    async fn install(data_dir: &Path, explicit: bool, port: u16, share: bool) -> i32 {
        // First: nothing of the data directory is touched for a service account.
        if let Err(e) = service::check_account() {
            eprintln!("fondationd service install: {e}");
            return 1;
        }
        let spec = match std::env::current_exe()
            .and_then(|exe| install_spec(exe, data_dir, explicit, port, share))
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
        if let Err(e) = service::install(&spec) {
            eprintln!("fondationd service install: {e}");
            return 1;
        }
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

    async fn uninstall(data_dir: &Path) -> i32 {
        let data_dir = std::path::absolute(data_dir).unwrap_or_else(|_| data_dir.to_path_buf());
        if let Err(line) = inside_the_task("uninstall", &data_dir) {
            eprintln!("{line}");
            return 1;
        }
        if let Err(e) = service::uninstall() {
            eprintln!("fondationd service uninstall: {e}");
            return 1;
        }
        println!("Uninstalled scheduled task {TASK_NAME}");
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

    /// A relative `--data-dir` ends absolute in the arguments and the working directory.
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
            Path::new(r"C:\f\fondationd-launcher.exe"),
        );
        let workdir = xml
            .split("<WorkingDirectory>")
            .nth(1)
            .and_then(|r| r.split("</WorkingDirectory>").next())
            .unwrap();
        assert!(Path::new(workdir).is_absolute(), "{xml}");
        assert_eq!(Path::new(workdir), abs);
        assert!(
            xml.contains(&format!("--data-dir \"{}\"", abs.display())),
            "{xml}"
        );
    }
}
