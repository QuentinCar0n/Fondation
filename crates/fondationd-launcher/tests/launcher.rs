//! The launcher with a fake daemon (`examples/fake_fondationd.rs`, copied as `fondationd.exe`
//! next to a copy of the launcher): restarts, exit codes, arguments, environment, error log
//! and the kill-on-close job.
#![cfg(windows)]

use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus};
use std::time::{Duration, Instant};

struct Rig {
    _tmp: tempfile::TempDir,
    launcher: PathBuf,
    data: PathBuf,
    state: PathBuf,
}

impl Rig {
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let bin = tmp.path().join("Jean Dupont").join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let launcher = bin.join("fondationd-launcher.exe");
        std::fs::copy(env!("CARGO_BIN_EXE_fondationd-launcher"), &launcher).unwrap();
        // target/debug/deps/launcher-*.exe -> target/debug/examples/fake_fondationd.exe
        let fake = std::env::current_exe()
            .unwrap()
            .parent()
            .and_then(Path::parent)
            .unwrap()
            .join("examples")
            .join("fake_fondationd.exe");
        assert!(
            fake.is_file(),
            "{} is missing: run `cargo test -p fondationd-launcher` (it builds the example)",
            fake.display()
        );
        std::fs::copy(&fake, bin.join("fondationd.exe")).unwrap();
        let data = tmp.path().join("data dir");
        let state = tmp.path().join("state.txt");
        Self {
            _tmp: tmp,
            launcher,
            data,
            state,
        }
    }

    fn command(&self, plan: &str) -> Command {
        let mut cmd = Command::new(&self.launcher);
        cmd.args(["up", "--data-dir"])
            .arg(&self.data)
            .args(["--port", "1"])
            .env("FAKE_PLAN", plan)
            .env("FAKE_STATE", &self.state)
            .env_remove("FONDATION_SUPERVISED");
        cmd
    }

    fn run(&self, plan: &str) -> (ExitStatus, Duration) {
        let t0 = Instant::now();
        let status = self.command(plan).status().unwrap();
        (status, t0.elapsed())
    }

    fn runs(&self) -> Vec<String> {
        std::fs::read_to_string(&self.state)
            .unwrap_or_default()
            .lines()
            .map(str::to_string)
            .collect()
    }

    fn err_log(&self) -> String {
        std::fs::read_to_string(self.data.join("logs").join("fondationd.err.log"))
            .unwrap_or_default()
    }
}

#[test]
fn a_crash_is_restarted_after_a_second_then_success_ends() {
    let rig = Rig::new();
    let (status, took) = rig.run("abort,0");
    assert_eq!(status.code(), Some(0));
    let runs = rig.runs();
    assert_eq!(runs.len(), 2, "{runs:?}");
    assert!(took >= Duration::from_secs(1), "{took:?}");
    // All arguments forwarded, and the daemon knows it is supervised.
    let data = rig.data.display().to_string();
    for r in &runs {
        assert!(r.contains("supervised=1"), "{r}");
        assert!(
            r.ends_with(&format!("args=up --data-dir {data} --port 1")),
            "{r}"
        );
    }
    // Its stderr went to the error log, with the launcher's line about the restart.
    let log = rig.err_log();
    assert!(
        log.contains("fake stderr 1") && log.contains("fake stderr 2"),
        "{log}"
    );
    assert!(log.contains("starting it again in 1 s"), "{log}");
}

#[test]
fn a_locked_data_dir_ends_with_75_and_one_line() {
    let rig = Rig::new();
    let (status, took) = rig.run("75,75,75,0");
    assert_eq!(status.code(), Some(75));
    // Twice more, 1 s apart.
    assert_eq!(rig.runs().len(), 3);
    assert!(took >= Duration::from_secs(2), "{took:?}");
    let log = rig.err_log();
    assert_eq!(
        log.matches("fondationd-launcher: fondationd exited 75")
            .count(),
        1,
        "{log}"
    );
}

/// A lock held for a moment (a daemon ending, a command) does not end the task.
#[test]
fn a_data_dir_locked_for_a_moment_is_tried_again() {
    let rig = Rig::new();
    let (status, _) = rig.run("75,0");
    assert_eq!(status.code(), Some(0));
    assert_eq!(rig.runs().len(), 2);
    assert!(!rig.err_log().contains("exited 75: another"));
}

/// Only the user can change a data directory others write to: no restart.
#[test]
fn a_data_dir_others_write_to_ends_with_77() {
    let rig = Rig::new();
    let (status, _) = rig.run("77,0");
    assert_eq!(status.code(), Some(77));
    assert_eq!(rig.runs().len(), 1);
    assert!(rig.err_log().contains("exited 77"), "{}", rig.err_log());
}

/// The task starts in the programs folder; the daemon starts in its data directory, made again
/// if it was deleted.
#[test]
fn the_daemon_starts_in_its_data_directory() {
    let rig = Rig::new();
    let bin = rig.launcher.parent().unwrap();
    let status = rig.command("0").current_dir(bin).status().unwrap();
    assert_eq!(status.code(), Some(0));
    let runs = rig.runs();
    let want = format!("cwd={} ", rig.data.display());
    assert!(runs[0].contains(&want), "{want} in {runs:?}");
}

/// While an update holds the folder the launcher does not touch it, and starts what the update
/// puts there.
#[test]
fn a_repair_waits_for_the_update_that_holds_the_folder() {
    use fondation_platform::exe_swap::UpdateLock;
    let rig = Rig::new();
    let bin = rig.launcher.parent().unwrap().to_path_buf();
    let (exe, old) = (bin.join("fondationd.exe"), bin.join("fondationd.old.exe"));
    let update = UpdateLock::try_acquire(&bin).unwrap().unwrap();
    std::fs::rename(&exe, &old).unwrap();
    let mut launcher = rig.command("0").spawn().unwrap();
    let t0 = Instant::now();
    while !rig.err_log().contains("waiting for it") {
        assert!(t0.elapsed() < Duration::from_secs(20), "{}", rig.err_log());
        std::thread::sleep(Duration::from_millis(50));
    }
    std::thread::sleep(Duration::from_millis(600));
    assert!(old.is_file() && !exe.exists(), "left to the update");
    assert!(launcher.try_wait().unwrap().is_none());
    // The update goes on: the new program in place, then the lock.
    std::fs::copy(&old, &exe).unwrap();
    drop(update);
    assert_eq!(launcher.wait().unwrap().code(), Some(0));
    assert!(old.is_file(), "its copy is the update's to remove");
    assert!(!rig.err_log().contains("restored it"), "{}", rig.err_log());
}

#[test]
fn a_restart_request_starts_again_at_once() {
    let rig = Rig::new();
    let (status, _) = rig.run("76,76,0");
    assert_eq!(status.code(), Some(0));
    assert_eq!(rig.runs().len(), 3);
    // No backoff: the launcher writes this line before each wait. (No time limit: a loaded
    // machine can take seconds to start three processes.)
    assert!(!rig.err_log().contains("starting it again"));
}

#[test]
fn a_clean_exit_ends_the_launcher() {
    let rig = Rig::new();
    let (status, _) = rig.run("0");
    assert_eq!(status.code(), Some(0));
    assert_eq!(rig.runs().len(), 1);
}

/// A missing `--data-dir` is created private by the launcher (before its logs folder); an
/// existing one keeps its permissions.
#[test]
fn a_missing_data_dir_ends_private_and_an_existing_one_is_left_alone() {
    use fondation_platform::secret_file::is_private;
    let rig = Rig::new();
    assert!(!rig.data.exists());
    let (status, _) = rig.run("0");
    assert_eq!(status.code(), Some(0));
    assert!(is_private(&rig.data).unwrap(), "{}", rig.data.display());
    assert!(is_private(&rig.data.join("logs")).unwrap());

    let rig = Rig::new();
    std::fs::create_dir_all(&rig.data).unwrap();
    let before = is_private(&rig.data).unwrap();
    assert!(!before, "a plain folder of the temp dir is not owner-only");
    let (status, _) = rig.run("0");
    assert_eq!(status.code(), Some(0));
    assert_eq!(is_private(&rig.data).unwrap(), before);
}

/// A stop between the two renames of an update leaves no `fondationd.exe`: the launcher puts
/// back the newest of its old copies and `.previous` before it starts it, with one line in the
/// error log.
#[test]
fn a_missing_daemon_is_restored_before_it_starts() {
    let rig = Rig::new();
    let bin = rig.launcher.parent().unwrap().to_path_buf();
    let exe = bin.join("fondationd.exe");
    std::fs::rename(&exe, bin.join("fondationd.old.exe")).unwrap();
    let (status, _) = rig.run("0");
    assert_eq!(status.code(), Some(0));
    assert_eq!(rig.runs().len(), 1);
    assert!(exe.is_file());
    assert!(!bin.join("fondationd.old.exe").exists());
    let log = rig.err_log();
    assert_eq!(
        log.matches("fondationd.exe was missing after an interrupted update")
            .count(),
        1,
        "{log}"
    );

    // From `.previous`, which stays for the rollback.
    let rig = Rig::new();
    let bin = rig.launcher.parent().unwrap().to_path_buf();
    let exe = bin.join("fondationd.exe");
    std::fs::rename(&exe, bin.join("fondationd.exe.previous")).unwrap();
    let (status, _) = rig.run("0");
    assert_eq!(status.code(), Some(0));
    assert!(exe.is_file());
    assert!(bin.join("fondationd.exe.previous").is_file());
    let log = rig.err_log();
    assert!(log.contains("the version before the last update"), "{log}");
}

/// Killing the launcher (as `schtasks /End` does) takes the daemon with it.
#[test]
fn the_daemon_goes_with_the_launcher() {
    let rig = Rig::new();
    let mut launcher = rig.command("sleep").spawn().unwrap();
    let t0 = Instant::now();
    let pid = loop {
        if let Some(line) = rig.runs().first() {
            break line
                .split_whitespace()
                .find_map(|w| w.strip_prefix("pid="))
                .unwrap()
                .parse::<u32>()
                .unwrap();
        }
        assert!(
            t0.elapsed() < Duration::from_secs(10),
            "the fake daemon never started"
        );
        std::thread::sleep(Duration::from_millis(50));
    };
    assert!(alive(pid));
    // The daemon's rotation can rename the error log while the launcher holds it open.
    let err_log = rig.data.join("logs").join("fondationd.err.log");
    std::fs::rename(&err_log, err_log.with_extension("log.1")).expect("rename a held err log");
    launcher.kill().unwrap();
    launcher.wait().unwrap();
    let t0 = Instant::now();
    while alive(pid) {
        assert!(
            t0.elapsed() < Duration::from_secs(5),
            "pid {pid} outlived the launcher"
        );
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// An editor opened from the app stays when the daemon ends; an agent and what it started go.
#[test]
fn an_editor_outlives_the_launcher_and_an_agent_does_not() {
    let rig = Rig::new();
    let mut launcher = rig.command("children").spawn().unwrap();
    let t0 = Instant::now();
    let pids = loop {
        let runs = rig.runs();
        let pid = |role: &str| {
            let line = runs
                .iter()
                .find(|l| l.contains(&format!("child={role} ")))?;
            line.rsplit("pid=").next()?.parse::<u32>().ok()
        };
        if let (Some(agent), Some(tool), Some(editor)) = (pid("agent"), pid("tool"), pid("editor"))
        {
            break (agent, tool, editor);
        }
        assert!(t0.elapsed() < Duration::from_secs(20), "{runs:?}");
        std::thread::sleep(Duration::from_millis(50));
    };
    let (agent, tool, editor) = pids;
    assert!(alive(agent) && alive(tool) && alive(editor));
    launcher.kill().unwrap();
    launcher.wait().unwrap();
    let t0 = Instant::now();
    while alive(agent) || alive(tool) {
        assert!(t0.elapsed() < Duration::from_secs(5), "{pids:?}");
        std::thread::sleep(Duration::from_millis(50));
    }
    let stayed = alive(editor);
    let _ = fondation_platform::process::signal_pid(editor, false);
    assert!(stayed, "the editor went with the launcher");
}

fn alive(pid: u32) -> bool {
    let out = Command::new("tasklist")
        .args(["/FI", &format!("PID eq {pid}"), "/NH", "/FO", "CSV"])
        .output()
        .unwrap();
    String::from_utf8_lossy(&out.stdout).contains(&format!("\"{pid}\""))
}
