//! Windows: who may reach the data directory of the real program, and how its commands find the
//! daemon of the default one.
#![cfg(windows)]

mod support;

use std::path::Path;
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

use fondation_platform::secret_file::is_private;
use support::{Daemon, Kill, Started};

fn fondationd(profile: &Path) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_fondationd"));
    cmd.env("USERPROFILE", profile)
        .env("APPDATA", profile.join("AppData").join("Roaming"))
        .env("LOCALAPPDATA", profile.join("AppData").join("Local"))
        .env_remove("HOME")
        .env_remove("FONDATION_PORT")
        .env("FONDATION_DIRECT_DISABLED", "1")
        .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
        .stdin(Stdio::null());
    cmd
}

fn text(out: &Output) -> String {
    format!(
        "{:?}\n{}{}",
        out.status,
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    )
}

/// The first command may come before `service install`: the folder it makes is private, and so
/// are the key and the database in it.
#[test]
fn a_data_dir_made_by_any_command_is_private() {
    let tmp = tempfile::tempdir().unwrap();
    for (n, args) in [&["project", "list"][..], &["triage"][..]]
        .iter()
        .enumerate()
    {
        let data = tmp.path().join(format!("Zoé {n}"));
        let out = fondationd(tmp.path())
            .arg("--data-dir")
            .arg(&data)
            .args(*args)
            .output()
            .unwrap();
        assert!(out.status.success(), "{}", text(&out));
        assert!(is_private(&data).unwrap(), "{args:?}");
        let identity = data.join("identity.json");
        assert!(!identity.exists() || is_private(&identity).unwrap());
    }
}

/// `up` on a folder others can write to ends at once with 77, says who and what to do, and
/// leaves the folder alone.
#[test]
fn up_refuses_a_data_dir_others_can_write_to() {
    let tmp = tempfile::tempdir().unwrap();
    let data = tmp.path().join("shared");
    std::fs::create_dir(&data).unwrap();
    // What a folder made below `C:\` gives Authenticated Users.
    let grant = Command::new("icacls")
        .arg(&data)
        .args(["/grant", "*S-1-5-11:(OI)(CI)(IO)M"])
        .output()
        .unwrap();
    assert!(grant.status.success(), "{}", text(&grant));
    let planted = data.join("api-token");
    std::fs::write(&planted, "0123456789abcdef0123456789abcdef").unwrap();
    let mut daemon = Kill(
        fondationd(tmp.path())
            .arg("--data-dir")
            .arg(&data)
            .args(["up", "--port", "0"])
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    // A daemon that starts anyway would run until the end of the job: it has 30 s.
    let t0 = Instant::now();
    let status = loop {
        if let Some(status) = daemon.0.try_wait().unwrap() {
            break status;
        }
        assert!(t0.elapsed() < Duration::from_secs(30), "it started");
        std::thread::sleep(Duration::from_millis(50));
    };
    let mut said = String::new();
    let mut stderr = daemon.0.stderr.take().unwrap();
    std::io::Read::read_to_string(&mut stderr, &mut said).unwrap();
    assert_eq!(status.code(), Some(77), "{said}");
    assert!(
        said.contains("can write to the data folder") && said.contains("icacls"),
        "{said}"
    );
    assert_eq!(std::fs::read_dir(&data).unwrap().count(), 1);
}

/// A drive letter that names nothing, then the folder `on`, until this is dropped.
struct Drive {
    letter: String,
    on: std::path::PathBuf,
}

impl Drive {
    fn free(on: &Path) -> Self {
        let letter = (b'G'..=b'Z')
            .rev()
            .map(|l| format!("{}:", char::from(l)))
            .find(|l| !Path::new(&format!("{l}\\")).exists())
            .expect("a free drive letter");
        Self {
            letter,
            on: on.to_path_buf(),
        }
    }

    fn connect(&self) {
        let out = Command::new("subst")
            .arg(&self.letter)
            .arg(&self.on)
            .output()
            .unwrap();
        assert!(out.status.success(), "{}", text(&out));
    }
}

impl Drop for Drive {
    fn drop(&mut self) {
        let _ = Command::new("subst").args([&self.letter, "/D"]).output();
    }
}

/// A data folder on a drive that is not connected: `up` ends with 1, which the launcher tries
/// again, and says why in the default log. The daemon starts once the drive is there.
#[tokio::test]
async fn a_data_dir_on_a_missing_drive_is_waited_for() {
    let tmp = tempfile::tempdir().unwrap();
    let real = tmp.path().join("real");
    std::fs::create_dir(&real).unwrap();
    let drive = std::sync::Arc::new(Drive::free(&real));
    let data = std::path::PathBuf::from(format!("{}\\Fondation", drive.letter));
    let out = fondationd(tmp.path())
        .arg("--data-dir")
        .arg(&data)
        .args(["up", "--port", "0"])
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1), "{}", text(&out));
    assert!(
        text(&out).contains("cannot create data directory"),
        "{}",
        text(&out)
    );

    let log = tmp
        .path()
        .join(r"AppData\Local\Fondation\logs\fondationd.err.log");
    let daemon = Daemon::start(&data, Started::Launcher, |port| {
        let cmd = launcher_up(tmp.path(), &data, port);
        if !real.join("Fondation").exists() {
            let (log, drive) = (log.clone(), std::sync::Arc::clone(&drive));
            std::thread::spawn(move || {
                let t0 = Instant::now();
                let said = || std::fs::read_to_string(&log).unwrap_or_default();
                while !said().contains("exited (0x1); starting it again") {
                    assert!(t0.elapsed() < Duration::from_secs(30), "{}", said());
                    std::thread::sleep(Duration::from_millis(50));
                }
                drive.connect();
            });
        }
        cmd
    })
    .await;
    assert!(is_private(&data).unwrap());
    let said = std::fs::read_to_string(&log).unwrap();
    assert!(
        said.contains(&format!("cannot create data directory {}", data.display())),
        "{said}"
    );
    drop(daemon);
    wait_released(&data);
}

/// The port the test took is not free any more when the daemon wants it: the helper of the tests
/// takes another one, also when the launcher starts the daemon again and again.
#[tokio::test]
async fn a_taken_port_is_changed_under_the_launcher_too() {
    let tmp = tempfile::tempdir().unwrap();
    let data = tmp.path().join("data");
    let taken = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let first = taken.local_addr().unwrap().port();
    let mut ports = vec![support::free_port(), first];
    let next = move || ports.pop().unwrap();
    let up = |port| launcher_up(tmp.path(), &data, port);
    let daemon = Daemon::start_on(next, &data, Started::Launcher, up).await;
    assert_ne!(daemon.port, first);
    drop(daemon);
    wait_released(&data);
}

/// The real launcher with the daemon of this build, as the logon task runs it.
fn launcher_up(profile: &Path, data: &Path, port: u16) -> Command {
    let launcher = Path::new(env!("CARGO_BIN_EXE_fondationd"))
        .with_file_name(fondation_platform::daemon::LAUNCHER_EXE);
    assert!(
        launcher.is_file(),
        "{} is missing: run `cargo build -p fondationd-launcher` first",
        launcher.display()
    );
    let mut cmd = Command::new(launcher);
    for (k, v) in fondationd(profile).get_envs() {
        match v {
            Some(v) => cmd.env(k, v),
            None => cmd.env_remove(k),
        };
    }
    cmd.args(["up", "--data-dir"])
        .arg(data)
        .args(["--port", &port.to_string()])
        .env_remove("FONDATION_SUPERVISED")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    cmd
}

/// Waits until the daemon of a launcher that was stopped is gone too.
fn wait_released(data: &Path) {
    let t0 = Instant::now();
    while fondation_platform::daemon::data_dir_locked(data) {
        assert!(t0.elapsed() < Duration::from_secs(30), "still running");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// `connect status` with no option finds the daemon of the default folder, on whatever port it
/// is, and is let in with its token.
#[tokio::test]
async fn connect_finds_the_daemon_of_the_default_folder() {
    let tmp = tempfile::tempdir().unwrap();
    let profile = tmp.path().join("Jean Dupont");
    std::fs::create_dir_all(profile.join("AppData").join("Local")).unwrap();
    let data = profile.join(r"AppData\Local\Fondation\data");
    let _daemon = Daemon::start(&data, Started::Daemon, |port| {
        let mut cmd = fondationd(&profile);
        cmd.args(["up", "--port", &port.to_string()])
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        cmd
    })
    .await;
    assert!(is_private(&data).unwrap());
    // A proxy of the environment is not used for this PC.
    let out = fondationd(&profile)
        .args(["connect", "status", "--json"])
        .env("HTTP_PROXY", "http://127.0.0.1:9")
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", text(&out));
    assert!(text(&out).contains("\"status\""), "{}", text(&out));
}
