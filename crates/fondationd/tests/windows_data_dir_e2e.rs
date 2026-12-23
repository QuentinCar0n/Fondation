//! Windows: who may reach the data directory of the real program, and how its commands find the
//! daemon of the default one.
#![cfg(windows)]

use std::net::TcpListener;
use std::path::Path;
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

use fondation_platform::secret_file::is_private;

struct Kill(std::process::Child);

impl Drop for Kill {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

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

/// `connect status` with no option finds the daemon of the default folder, on whatever port it
/// is, and is let in with its token.
#[test]
fn connect_finds_the_daemon_of_the_default_folder() {
    let tmp = tempfile::tempdir().unwrap();
    let profile = tmp.path().join("Jean Dupont");
    std::fs::create_dir_all(profile.join("AppData").join("Local")).unwrap();
    let port = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let _daemon = Kill(
        fondationd(&profile)
            .args(["up", "--port", &port.to_string()])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let data = profile.join(r"AppData\Local\Fondation\data");
    let t0 = Instant::now();
    while !data.join("daemon.json").exists() {
        assert!(t0.elapsed() < Duration::from_secs(60), "no daemon.json");
        std::thread::sleep(Duration::from_millis(50));
    }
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
