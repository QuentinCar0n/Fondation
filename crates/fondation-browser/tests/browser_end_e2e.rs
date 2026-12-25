//! A browser ends with the process that started it, however that process ends: a normal return, a
//! stop that lets nothing run (SIGKILL, a crash), or an `exec` in place, which keeps the pid. Its
//! user data folder goes with it. The tests with a stand-in for the browser run on every host; the
//! others need a real Chromium.
#![cfg(unix)]

#[path = "support/found_browser.rs"]
mod found_browser;

use std::io::{BufRead, BufReader, Read};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use fondation_browser::{Browser, BrowserExecutable};
use found_browser::found_browser;

const BROWSER: &str = "BROWSER_END_TEST_BROWSER";
/// Set: the host runs another program in its place, in the end.
const RESTARTS: &str = "BROWSER_END_TEST_RESTARTS";
const READY: &str = "the browser is ready";

/// The process that starts a browser, when a test below runs it. It returns once its input ends.
#[tokio::test]
async fn host_process() {
    let Some(path) = std::env::var_os(BROWSER) else {
        return;
    };
    let exe = BrowserExecutable {
        path: PathBuf::from(path),
        kind: "playwright-headless-shell",
    };
    tokio::spawn(async move {
        let browser = Browser::launch(&exe).await.unwrap();
        // The daemon keeps its browser in a static, which nothing drops.
        std::mem::forget(browser);
        eprintln!("{READY}");
    });
    let input = tokio::task::spawn_blocking(|| std::io::stdin().read(&mut [0]));
    let _ = input.await;
    if std::env::var_os(RESTARTS).is_some() {
        // As `reexec_self` of the daemon: another program under the same pid.
        panic!("{}", Command::new("sleep").arg("60").exec());
    }
}

fn host(browser: &Path, restarts: bool) -> Child {
    let mut host = Command::new(std::env::current_exe().unwrap());
    if restarts {
        host.env(RESTARTS, "1");
    }
    host.args(["--exact", "host_process", "--nocapture"])
        .env(BROWSER, browser)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap()
}

fn host_with_a_ready_browser(browser: &Path, restarts: bool) -> (Child, Started) {
    let mut host = host(browser, restarts);
    let lines = BufReader::new(host.stderr.take().unwrap()).lines();
    assert!(lines.map_while(Result::ok).any(|line| line == READY));
    let browser = browser_of(&host);
    (host, browser)
}

/// `(pid, parent, state, command)` of every process.
fn processes() -> Vec<(u32, u32, String, String)> {
    let out = Command::new("ps")
        .args(["-axww", "-o", "pid=,ppid=,stat=,command="])
        .output()
        .unwrap();
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|line| {
            let mut words = line.split_whitespace();
            let pid = words.next()?.parse().ok()?;
            let parent = words.next()?.parse().ok()?;
            let state = words.next()?.to_string();
            Some((pid, parent, state, words.collect::<Vec<_>>().join(" ")))
        })
        .collect()
}

struct Started {
    pid: u32,
    folder: PathBuf,
}

/// The child of `host` that has a user data folder.
fn browser_of(host: &Child) -> Started {
    browser_of_process(host.id())
}

fn browser_of_process(host: u32) -> Started {
    let end = Instant::now() + Duration::from_secs(20);
    loop {
        for (pid, parent, _, command) in processes() {
            let mut words = command.split_whitespace();
            let folder = words.find_map(|w| w.strip_prefix("--user-data-dir="));
            if let Some(folder) = folder.filter(|_| parent == host) {
                let folder = PathBuf::from(folder);
                return Started { pid, folder };
            }
        }
        assert!(Instant::now() < end, "the host started no browser");
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn runs(pid: u32) -> bool {
    let runs = |(p, _, state, _): (u32, u32, String, String)| p == pid && !state.starts_with('Z');
    processes().into_iter().any(runs)
}

/// Programs this process started, that ended and that nobody waited for.
fn zombies() -> Vec<String> {
    let me = std::process::id();
    let ended = processes().into_iter();
    let ended = ended.filter(|(_, parent, state, _)| *parent == me && state.starts_with('Z'));
    ended.map(|(.., command)| command).collect()
}

fn within_five_seconds(done: impl Fn() -> bool) -> bool {
    let end = Instant::now() + Duration::from_secs(5);
    while !done() {
        if Instant::now() > end {
            return false;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    true
}

/// Whether the browser ends, and whether its folder goes. Stops it and takes the folder away if
/// not, so that a failed test leaves nothing.
fn left(browser: &Started) -> (bool, bool) {
    let ended = within_five_seconds(|| !runs(browser.pid));
    if !ended {
        let pid = browser.pid.to_string();
        let _ = Command::new("kill").args(["-9", &pid]).status();
    }
    let gone = within_five_seconds(|| !browser.folder.exists());
    let _ = std::fs::remove_dir_all(&browser.folder);
    (ended, gone)
}

/// A host with a program that only takes the arguments of a browser, and its watcher.
fn host_with_a_stand_in(dir: &Path, restarts: bool) -> (Child, Started) {
    let path = dir.join("stand-in");
    std::fs::write(&path, "#!/bin/sh\nwhile :; do sleep 1; done\n").unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    let host = host(&path, restarts);
    let browser = browser_of(&host);
    let folder = browser.folder.display().to_string();
    let watches = |(_, parent, _, command): (u32, u32, String, String)| {
        parent == host.id() && command.ends_with(&folder) && command.contains("read -r")
    };
    assert!(within_five_seconds(|| processes().into_iter().any(watches)));
    (host, browser)
}

#[test]
fn a_stand_in_ends_with_a_killed_host() {
    let dir = tempfile::tempdir().unwrap();
    let (mut host, browser) = host_with_a_stand_in(dir.path(), false);
    host.kill().unwrap();
    host.wait().unwrap();
    assert_eq!(left(&browser), (true, true), "(ended, folder gone)");
}

/// The process goes on under its pid, as another program.
fn restarts_in_place(mut host: Child, browser: &Started) {
    drop(host.stdin.take());
    assert_eq!(left(browser), (true, true), "(ended, folder gone)");
    assert!(host.try_wait().unwrap().is_none());
    host.kill().unwrap();
    host.wait().unwrap();
}

#[test]
fn a_stand_in_ends_with_a_host_that_restarts_in_place() {
    let dir = tempfile::tempdir().unwrap();
    let (host, browser) = host_with_a_stand_in(dir.path(), true);
    restarts_in_place(host, &browser);
}

#[test]
fn the_browser_ends_with_a_host_that_restarts_in_place() {
    let Some(exe) = found_browser() else { return };
    let (host, browser) = host_with_a_ready_browser(&exe.path, true);
    restarts_in_place(host, &browser);
}

#[test]
fn the_browser_ends_with_a_killed_host() {
    let Some(exe) = found_browser() else { return };
    let (mut host, browser) = host_with_a_ready_browser(&exe.path, false);
    host.kill().unwrap();
    host.wait().unwrap();
    assert_eq!(left(&browser), (true, true), "(ended, folder gone)");
}

#[test]
fn the_browser_ends_with_a_host_that_returns() {
    let Some(exe) = found_browser() else { return };
    let (mut host, browser) = host_with_a_ready_browser(&exe.path, false);
    drop(host.stdin.take());
    assert!(host.wait().unwrap().success());
    assert_eq!(left(&browser), (true, true), "(ended, folder gone)");
}

/// The host closes the browser and goes on: no process, no zombie and no folder stay.
#[tokio::test]
async fn a_closed_browser_leaves_nothing() {
    let Some(exe) = found_browser() else { return };
    for _ in 0..3 {
        let browser = Browser::launch(&exe).await.unwrap();
        let started = browser_of_process(std::process::id());
        let names = |command: &str| command.contains(&started.folder.display().to_string());
        let mine = || {
            processes()
                .into_iter()
                .filter(|(.., command)| names(command))
        };
        assert!(mine().any(|(.., command)| command.contains("read -r")));
        let page = browser.new_page("about:blank", 400, 300).await;
        page.unwrap();
        drop(browser);
        assert!(within_five_seconds(|| mine().next().is_none()));
        assert!(within_five_seconds(|| !zombies()
            .iter()
            .any(|c| c.contains("sh]"))));
        assert!(!started.folder.exists());
    }
}
