//! `fondationd service`: the arguments of the logon job, and on Windows the checks around the
//! scheduled task.
//!
//! Windows `install` refuses to start a second daemon next to one it did not start (a
//! `fondationd up` run by hand), says which (pid and port), and only reports success once the
//! task's daemon answers. `uninstall` says when a daemon still runs on the data directory.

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

#[cfg(windows)]
pub use windows::{Action, run};

#[cfg(windows)]
mod windows {
    use std::path::Path;
    use std::time::{Duration, Instant};

    use fondation_platform::service::{self, ServiceSpec, ServiceStatus, TASK_NAME};

    use super::service_args;
    use crate::cli_daemon;
    use crate::data_dir_lock::{DataDirLock, LOCK_FILE, LockError, SIDECAR_FILE};

    /// How long `install` waits for the task's daemon to answer.
    const ANSWER_WAIT: Duration = Duration::from_secs(15);
    /// How long `uninstall` gives the task's daemon to go before checking what is left.
    const STOP_WAIT: Duration = Duration::from_secs(5);

    pub enum Action {
        Install { port: u16, share: bool },
        Uninstall,
        Status,
    }

    /// The daemon that holds a data directory, as its sidecar names it.
    struct Holder {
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

    /// The daemon that answers for `data_dir` or holds its lock, if any.
    async fn holder(data_dir: &Path) -> Option<Holder> {
        let live = cli_daemon::live_daemon(data_dir).await.is_some();
        if !live && !lock_held(data_dir) {
            return None;
        }
        let sidecar: serde_json::Value = std::fs::read_to_string(data_dir.join(SIDECAR_FILE))
            .ok()
            .and_then(|t| serde_json::from_str(&t).ok())
            .unwrap_or_default();
        Some(Holder {
            pid: sidecar["pid"].as_u64(),
            port: sidecar["port"].as_u64(),
            supervised: sidecar["supervised"].as_bool().unwrap_or(false),
        })
    }

    pub async fn run(action: Action, data_dir: &Path, explicit_data_dir: Option<&Path>) -> i32 {
        match action {
            Action::Install { port, share } => {
                install(data_dir, explicit_data_dir, port, share).await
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

    async fn install(data_dir: &Path, explicit: Option<&Path>, port: u16, share: bool) -> i32 {
        if let Some(h) = holder(data_dir).await {
            let task_running = matches!(
                service::status(),
                Ok(ServiceStatus::Installed { running: true })
            );
            if !(h.supervised && task_running) {
                eprintln!(
                    "fondationd service install: another fondationd holds {} ({h}); stop it first, the task would not start next to it",
                    data_dir.display()
                );
                return 1;
            }
        }
        let exe = match std::env::current_exe() {
            Ok(exe) => exe,
            Err(e) => {
                eprintln!("fondationd service install: {e}");
                return 1;
            }
        };
        let spec = ServiceSpec {
            exe,
            args: service_args(port, share, explicit),
            data_dir: data_dir.to_path_buf(),
        };
        if let Err(e) = service::install(&spec) {
            eprintln!("fondationd service install: {e}");
            return 1;
        }
        let t0 = Instant::now();
        while t0.elapsed() < ANSWER_WAIT {
            if cli_daemon::live_daemon(data_dir).await.is_some() {
                println!(
                    "Installed and started scheduled task {TASK_NAME}; the daemon answers on port {port}"
                );
                return 0;
            }
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
        let err_log =
            fondation_platform::paths::logs_dir(data_dir).join(fondation_platform::daemon::ERR_LOG);
        eprintln!(
            "fondationd service install: scheduled task {TASK_NAME} is installed, but its daemon did not answer within {} s; see {}",
            ANSWER_WAIT.as_secs(),
            err_log.display()
        );
        1
    }

    async fn uninstall(data_dir: &Path) -> i32 {
        if let Err(e) = service::uninstall() {
            eprintln!("fondationd service uninstall: {e}");
            return 1;
        }
        println!("Uninstalled scheduled task {TASK_NAME}");
        let t0 = Instant::now();
        while lock_held(data_dir) && t0.elapsed() < STOP_WAIT {
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        if let Some(h) = holder(data_dir).await {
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
}
