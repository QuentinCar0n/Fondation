//! Shared by the tests that start the real `fondationd`.
#![allow(dead_code)] // Each test file uses its own part of it.

use std::net::TcpListener;
use std::path::Path;
use std::process::{Child, Command, Output};
use std::time::{Duration, Instant};

/// How long a daemon may take to answer: a loaded machine needs some seconds.
const START_LIMIT: Duration = Duration::from_secs(60);

/// A port nothing listens on now. It is free again when this returns, so another program may
/// take it before the daemon does: [`Daemon::start`] then takes another one.
pub fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

/// Kills the process when the test ends, passed or not.
pub struct Kill(pub Child);

impl Drop for Kill {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// Who the test starts.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Started {
    Daemon,
    /// The launcher, which starts the daemon.
    Launcher,
}

/// A running daemon, stopped when dropped.
pub struct Daemon {
    pub process: Kill,
    pub port: u16,
    /// The process id of the daemon itself.
    pub pid: u64,
}

impl Daemon {
    /// Runs `command(port)` and waits for the `daemon.json` of `data`: the daemon writes it once
    /// its own listener has answered with its own identity, so whatever else answers on that port
    /// is never taken for it.
    pub async fn start(data: &Path, who: Started, command: impl Fn(u16) -> Command) -> Self {
        Self::start_on(free_port, data, who, command).await
    }

    /// [`Daemon::start`] on the ports that `next_port` gives.
    pub async fn start_on(
        mut next_port: impl FnMut() -> u16,
        data: &Path,
        who: Started,
        command: impl Fn(u16) -> Command,
    ) -> Self {
        // The launcher starts a daemon that could not listen again, on the same port.
        let port_taken = || {
            std::fs::read_to_string(data.join("logs").join("fondationd.err.log"))
                .map_or(0, |log| log.matches("cannot serve on").count())
        };
        let mut tries = 0;
        'port: loop {
            tries += 1;
            let port = next_port();
            let refused_before = port_taken();
            let mut process = Kill(command(port).spawn().expect("start the daemon"));
            let start = Instant::now();
            loop {
                if let Some(pid) = daemon_on(data, port)
                    && (who == Started::Launcher || pid == u64::from(process.0.id()))
                {
                    return Self { process, port, pid };
                }
                if let Some(status) = process.0.try_wait().unwrap() {
                    // 1: it could not listen on the port.
                    if status.code() == Some(1) && tries < 3 {
                        continue 'port;
                    }
                    panic!("the daemon exited before it answered: {status}");
                }
                if who == Started::Launcher && tries < 3 && port_taken() > refused_before {
                    continue 'port;
                }
                assert!(start.elapsed() < START_LIMIT, "the daemon never answered");
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        }
    }

    pub fn url(&self, path: &str) -> String {
        format!("http://127.0.0.1:{}{path}", self.port)
    }

    /// It still runs and answers.
    pub async fn answers(&mut self) -> bool {
        self.process.0.try_wait().unwrap().is_none()
            && http()
                .get(self.url("/api/health"))
                .send()
                .await
                .is_ok_and(|r| r.status().is_success())
    }
}

/// The pid in the `daemon.json` of `data`, when it names `port`.
fn daemon_on(data: &Path, port: u16) -> Option<u64> {
    let text = std::fs::read(data.join("daemon.json")).ok()?;
    let v: serde_json::Value = serde_json::from_slice(&text).ok()?;
    (v["port"] == port).then(|| v["pid"].as_u64())?
}

/// A client that goes straight to this machine, whatever proxy the account has.
pub fn http() -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .no_proxy()
        .build()
        .unwrap()
}

/// Removes the folder of a test that ran programs from it: Windows keeps the file of a program
/// until its process is gone, a moment after its locks. Fails when it stays.
pub fn remove_dir(dir: tempfile::TempDir, limit: Duration) {
    let dir = dir.keep();
    let start = Instant::now();
    while let Err(e) = std::fs::remove_dir_all(&dir) {
        if !dir.exists() {
            break;
        }
        assert!(start.elapsed() < limit, "{} stays: {e}", dir.display());
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// Waits for `child` to end by itself; past `limit` it is killed and the test fails.
pub fn wait_with_limit(child: Child, limit: Duration) -> Output {
    let pid = child.id();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(child.wait_with_output());
    });
    match rx.recv_timeout(limit) {
        Ok(out) => out.unwrap(),
        Err(_) => {
            // By its process id only.
            let (program, args): (&str, &[&str]) = if cfg!(windows) {
                ("taskkill", &["/F", "/T", "/PID"])
            } else {
                ("kill", &["-9"])
            };
            let _ = Command::new(program)
                .args(args)
                .arg(pid.to_string())
                .output();
            panic!("fondationd (pid {pid}) did not exit within {limit:?}");
        }
    }
}
