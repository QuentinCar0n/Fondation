//! Server-side browser for Fondation previews.
//!
//! Runs each preview tab of a server environment in headless Chromium and streams it to the
//! phone and desktop (`packages/client-runtime/src/preview/serverBrowserStream.ts`). Fondation does
//! the same with a small Chrome DevTools Protocol client:
//!
//! - [`find_browser`] picks an installed Chromium (explicit path, Playwright headless shell,
//!   Chrome, Chromium, Edge, Brave);
//! - [`Browser::launch`] starts it with `--remote-debugging-port=0` and one flattened CDP socket;
//! - [`page::Page`] is one tab: navigation, input, snapshots, dialogs, file chooser, downloads,
//!   screencast frames and recordings.

pub mod login;
mod notices;
pub mod page;
pub mod scripts;
#[cfg(unix)]
mod watcher;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::{Child, Command};
use tokio::sync::{broadcast, mpsc, oneshot};
use tokio_tungstenite::tungstenite::Message;

pub use page::Page;

/// Where the browser came from, for status and the host setup message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BrowserExecutable {
    pub path: PathBuf,
    /// "override" | "playwright-headless-shell" | "chrome" | "chromium" | "edge" | "brave"
    pub kind: &'static str,
}

impl BrowserExecutable {
    /// Full Chrome builds need `--headless=new`; the headless shell is headless only.
    pub fn needs_headless_flag(&self) -> bool {
        self.kind != "playwright-headless-shell"
    }
}

/// Command shown when no browser is installed.
pub const INSTALL_COMMAND: &str = "npx playwright install chromium-headless-shell";

/// Candidates, most preferred first. `home` is the user's home folder.
pub fn browser_candidates(
    os: &str,
    home: Option<&Path>,
    playwright_cache: Option<&Path>,
) -> Vec<BrowserExecutable> {
    let mut out = Vec::new();
    let cache = playwright_cache.map(Path::to_path_buf).or_else(|| {
        home.map(|h| match os {
            "macos" => h.join("Library/Caches/ms-playwright"),
            _ => h.join(".cache/ms-playwright"),
        })
    });
    if let Some(cache) = cache {
        let mut revs: Vec<(u64, PathBuf)> = std::fs::read_dir(&cache)
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                let rev = name
                    .strip_prefix("chromium_headless_shell-")?
                    .parse::<u64>()
                    .ok()?;
                Some((rev, e.path()))
            })
            .collect();
        revs.sort_by_key(|r| std::cmp::Reverse(r.0));
        for (_, dir) in revs {
            for plat in std::fs::read_dir(&dir).into_iter().flatten().flatten() {
                let exe = plat.path().join("chrome-headless-shell");
                out.push(BrowserExecutable {
                    path: exe,
                    kind: "playwright-headless-shell",
                });
            }
        }
    }
    match os {
        "macos" => {
            for (p, kind) in [
                (
                    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                    "chrome",
                ),
                (
                    "/Applications/Chromium.app/Contents/MacOS/Chromium",
                    "chromium",
                ),
                (
                    "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
                    "edge",
                ),
                (
                    "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
                    "brave",
                ),
            ] {
                out.push(BrowserExecutable {
                    path: PathBuf::from(p),
                    kind,
                });
                if let Some(h) = home {
                    out.push(BrowserExecutable {
                        path: h.join(p.trim_start_matches('/')),
                        kind,
                    });
                }
            }
        }
        "linux" => {
            for (p, kind) in [
                ("/usr/bin/google-chrome", "chrome"),
                ("/usr/bin/google-chrome-stable", "chrome"),
                ("/usr/bin/chromium", "chromium"),
                ("/usr/bin/chromium-browser", "chromium"),
                ("/snap/bin/chromium", "chromium"),
                ("/usr/bin/microsoft-edge", "edge"),
            ] {
                out.push(BrowserExecutable {
                    path: PathBuf::from(p),
                    kind,
                });
            }
        }
        _ => {}
    }
    out
}

/// The browser Fondation will run, or `None` (the stream then sends `unavailable` with
/// [`INSTALL_COMMAND`]). `FONDATION_PREVIEW_BROWSER` forces a path; a path that does not exist
/// simulates a host without a browser.
pub fn find_browser() -> Option<BrowserExecutable> {
    if let Some(p) = std::env::var_os("FONDATION_PREVIEW_BROWSER").filter(|v| !v.is_empty()) {
        let path = PathBuf::from(p);
        return path.is_file().then_some(BrowserExecutable {
            path,
            kind: "override",
        });
    }
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let cache = std::env::var_os("PLAYWRIGHT_BROWSERS_PATH")
        .filter(|v| !v.is_empty() && v != "0")
        .map(PathBuf::from);
    browser_candidates(std::env::consts::OS, home.as_deref(), cache.as_deref())
        .into_iter()
        .find(|c| c.path.is_file())
}

/// One CDP event. `session_id` is the flattened target session, `None` for browser events.
#[derive(Debug, Clone)]
pub struct CdpEvent {
    pub method: String,
    pub params: Value,
    pub session_id: Option<String>,
}

/// The calls that wait for a result. `None` once the connection ended: a later call has nobody to
/// answer it.
type Pending = Mutex<Option<HashMap<u64, oneshot::Sender<Result<Value, String>>>>>;

const CLOSED: &str = "browser connection closed";

/// One WebSocket to the browser endpoint, with flattened target sessions.
pub struct Cdp {
    tx: mpsc::UnboundedSender<Message>,
    next_id: AtomicU64,
    pending: Arc<Pending>,
    events: broadcast::Sender<CdpEvent>,
}

impl Cdp {
    pub async fn connect(ws_url: &str) -> Result<Arc<Self>, String> {
        let mut cfg = tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default();
        cfg.max_message_size = None;
        cfg.max_frame_size = None;
        let (ws, _) = tokio_tungstenite::connect_async_with_config(ws_url, Some(cfg), false)
            .await
            .map_err(|e| format!("cdp connect: {e}"))?;
        let (mut sink, mut stream) = ws.split();
        let (tx, mut rx) = mpsc::unbounded_channel::<Message>();
        let pending: Arc<Pending> = Arc::new(Mutex::new(Some(HashMap::new())));
        let (events, _) = broadcast::channel(4096);
        tokio::spawn(async move {
            while let Some(m) = rx.recv().await {
                if sink.send(m).await.is_err() {
                    break;
                }
            }
        });
        let p2 = Arc::clone(&pending);
        let ev2 = events.clone();
        tokio::spawn(async move {
            while let Some(Ok(msg)) = stream.next().await {
                let text = match msg {
                    Message::Text(t) => t.to_string(),
                    Message::Binary(b) => String::from_utf8_lossy(&b).into_owned(),
                    Message::Close(_) => break,
                    _ => continue,
                };
                let Ok(v) = serde_json::from_str::<Value>(&text) else {
                    continue;
                };
                if let Some(id) = v.get("id").and_then(Value::as_u64) {
                    let waiting = p2.lock().as_mut().and_then(|calls| calls.remove(&id));
                    if let Some(tx) = waiting {
                        let res = match v.get("error") {
                            Some(e) => Err(e
                                .get("message")
                                .and_then(Value::as_str)
                                .unwrap_or("cdp error")
                                .to_string()),
                            None => Ok(v.get("result").cloned().unwrap_or(Value::Null)),
                        };
                        let _ = tx.send(res);
                    }
                } else if let Some(method) = v.get("method").and_then(Value::as_str) {
                    let _ = ev2.send(CdpEvent {
                        method: method.to_string(),
                        params: v.get("params").cloned().unwrap_or(Value::Null),
                        session_id: v.get("sessionId").and_then(Value::as_str).map(String::from),
                    });
                }
            }
            // Socket gone: fail every waiting call.
            for (_, tx) in p2.lock().take().into_iter().flatten() {
                let _ = tx.send(Err(CLOSED.into()));
            }
        });
        Ok(Arc::new(Cdp {
            tx,
            next_id: AtomicU64::new(1),
            pending,
            events,
        }))
    }

    pub fn subscribe(&self) -> broadcast::Receiver<CdpEvent> {
        self.events.subscribe()
    }

    /// Sends a command and waits for its result (30 s cap).
    pub async fn call(
        &self,
        session: Option<&str>,
        method: &str,
        params: Value,
    ) -> Result<Value, String> {
        self.call_timeout(session, method, params, Duration::from_secs(30))
            .await
    }

    pub async fn call_timeout(
        &self,
        session: Option<&str>,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, String> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let mut msg = json!({ "id": id, "method": method, "params": params });
        if let Some(s) = session {
            msg["sessionId"] = json!(s);
        }
        let (tx, rx) = oneshot::channel();
        self.pending.lock().as_mut().ok_or(CLOSED)?.insert(id, tx);
        let forget = || self.pending.lock().as_mut().map(|calls| calls.remove(&id));
        if self.tx.send(Message::Text(msg.to_string().into())).is_err() {
            forget();
            return Err(CLOSED.into());
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(r)) => r,
            Ok(Err(_)) => Err(CLOSED.into()),
            Err(_) => {
                forget();
                Err(format!("{method} timed out"))
            }
        }
    }

    /// Fire and forget (screencast acks, input during drags).
    pub fn send(&self, session: Option<&str>, method: &str, params: Value) {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let mut msg = json!({ "id": id, "method": method, "params": params });
        if let Some(s) = session {
            msg["sessionId"] = json!(s);
        }
        let _ = self.tx.send(Message::Text(msg.to_string().into()));
    }
}

/// Start of the name of a user data folder.
const FOLDER_PREFIX: &str = "fondation-browser-";

/// A running headless browser. Dropping it kills the process.
pub struct Browser {
    pub cdp: Arc<Cdp>,
    pub executable: BrowserExecutable,
    pub download_dir: PathBuf,
    process: Mutex<Option<BrowserProcess>>,
    _profile: tempfile::TempDir,
    _downloads: tempfile::TempDir,
}

impl Browser {
    pub async fn launch(exe: &BrowserExecutable) -> Result<Arc<Self>, String> {
        let profile = tempfile::Builder::new()
            .prefix(FOLDER_PREFIX)
            .tempdir()
            .map_err(|e| e.to_string())?;
        let downloads = tempfile::Builder::new()
            .prefix("fondation-downloads-")
            .tempdir()
            .map_err(|e| e.to_string())?;
        let mut cmd = Command::new(&exe.path);
        if exe.needs_headless_flag() {
            cmd.arg("--headless=new");
        }
        cmd.args([
            "--remote-debugging-port=0",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-background-networking",
            "--disable-sync",
            "--disable-extensions",
            "--disable-features=Translate,MediaRouter",
            "--hide-scrollbars",
            "--mute-audio",
            "--password-store=basic",
            "--use-mock-keychain",
            "--window-size=1280,800",
            // Headless screencast frames ignore the emulated deviceScaleFactor and follow the
            // browser's own screen scale. At 2 a Retina viewer gets 2x frames; tabs nobody watches
            // stay emulated at 1, so agent screenshots keep their CSS size.
            "--force-device-scale-factor=2",
        ])
        .arg(format!("--user-data-dir={}", profile.path().display()));
        // Linux CI and containers: Ubuntu 24.04 blocks the unprivileged user namespaces the
        // Chromium sandbox needs, and /dev/shm is small in Docker. Playwright does the same.
        if cfg!(target_os = "linux") {
            cmd.args(["--no-sandbox", "--disable-dev-shm-usage", "--disable-gpu"]);
        }
        cmd.arg("about:blank")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        let child = cmd
            .spawn()
            .map_err(|e| format!("could not start {}: {e}", exe.path.display()))?;
        let mut process = BrowserProcess::new(child, profile.path());
        #[cfg(unix)]
        stop_browsers_on_exit_signals();
        let stderr = process.child.stderr.take().ok_or("no stderr")?;
        let mut lines = BufReader::new(stderr).lines();
        let ws_url = tokio::time::timeout(Duration::from_secs(20), async {
            while let Ok(Some(line)) = lines.next_line().await {
                if let Some(rest) = line.split("DevTools listening on ").nth(1) {
                    return Some(rest.trim().to_string());
                }
            }
            None
        })
        .await
        .map_err(|_| "browser did not start in 20 s".to_string())?
        .ok_or("browser exited before it was ready")?;
        // Keep draining stderr so the browser never blocks on a full pipe.
        tokio::spawn(async move { while let Ok(Some(_)) = lines.next_line().await {} });
        let cdp = Cdp::connect(&ws_url).await?;
        // Popups (targetCreated with openerId) and closed tabs (targetDestroyed).
        let _ = cdp
            .call(
                None,
                "Target.setDiscoverTargets",
                json!({ "discover": true }),
            )
            .await;
        let download_dir = downloads.path().to_path_buf();
        let _ = cdp
            .call(
                None,
                "Browser.setDownloadBehavior",
                json!({ "behavior": "allowAndName", "downloadPath": download_dir, "eventsEnabled": true }),
            )
            .await;
        Ok(Arc::new(Browser {
            cdp,
            executable: exe.clone(),
            download_dir,
            process: Mutex::new(Some(process)),
            _profile: profile,
            _downloads: downloads,
        }))
    }

    /// Opens a new tab at `url` with the given viewport (CSS px).
    pub async fn new_page(
        self: &Arc<Self>,
        url: &str,
        width: u32,
        height: u32,
    ) -> Result<Arc<Page>, String> {
        let created = self
            .cdp
            // No width/height here: recent Chrome refuses them for tabs ("Target position can only be
            // set for new windows"). Page::attach sets the viewport through device metrics emulation.
            .call(None, "Target.createTarget", json!({ "url": "about:blank" }))
            .await?;
        let target_id = created["targetId"]
            .as_str()
            .ok_or("no targetId")?
            .to_string();
        let attached = self
            .cdp
            .call(
                None,
                "Target.attachToTarget",
                json!({ "targetId": target_id, "flatten": true }),
            )
            .await?;
        let session_id = attached["sessionId"]
            .as_str()
            .ok_or("no sessionId")?
            .to_string();
        let page = Page::attach(Arc::clone(self), target_id, session_id, width, height).await?;
        if !url.is_empty() && url != "about:blank" {
            page.navigate(url, "load", Duration::from_secs(15)).await?;
        }
        Ok(page)
    }

    pub fn kill(&self) {
        self.process.lock().take();
    }
}

/// The process of a browser. Dropping it stops the browser.
struct BrowserProcess {
    child: Child,
    pid: Option<u32>,
    #[cfg(unix)]
    watcher: Option<std::process::Child>,
}

impl BrowserProcess {
    fn new(child: Child, profile: &Path) -> Self {
        let pid = child.id();
        if let Some(pid) = pid {
            live_browsers().lock().insert(pid);
        }
        Self {
            child,
            pid,
            #[cfg(unix)]
            watcher: pid.and_then(|pid| watcher::watch(pid, profile).ok()),
        }
    }
}

impl Drop for BrowserProcess {
    fn drop(&mut self) {
        if let Some(pid) = self.pid {
            live_browsers().lock().remove(&pid);
        }
        let _ = self.child.start_kill();
        // The end of its input: the watcher removes the folder once the helpers of the browser are
        // gone, which takes a moment. Nobody waits for it here.
        #[cfg(unix)]
        if let Some(mut watcher) = self.watcher.take() {
            drop(watcher.stdin.take());
            std::thread::spawn(move || watcher.wait());
        }
    }
}

/// Pids of the browsers this process started and has not stopped yet.
fn live_browsers() -> &'static Mutex<HashSet<u32>> {
    static LIVE: OnceLock<Mutex<HashSet<u32>>> = OnceLock::new();
    LIVE.get_or_init(|| Mutex::new(HashSet::new()))
}

/// Set by a host process that handles SIGTERM and SIGINT itself (`fondationd up` runs its clean
/// shutdown there). The browser handler then only stops the browsers on those signals and lets the
/// host finish: exiting from here cut the daemon's shutdown short (no resume marker, orphan
/// provider processes, stale `daemon.json`).
static HOST_HANDLES_EXIT_SIGNALS: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// Called once at startup by a host that handles SIGTERM and SIGINT (see
/// [`HOST_HANDLES_EXIT_SIGNALS`]). The host should call [`stop_all_browsers`] as it shuts down.
pub fn host_handles_exit_signals() {
    HOST_HANDLES_EXIT_SIGNALS.store(true, std::sync::atomic::Ordering::SeqCst);
}

/// Stops every browser this process started (SIGKILL). Safe to call more than once.
pub fn stop_all_browsers() {
    let pids: Vec<u32> = live_browsers().lock().drain().collect();
    for pid in pids {
        let _ = std::process::Command::new("/bin/kill")
            .arg("-9")
            .arg(pid.to_string())
            .status();
    }
}

/// Once a browser exists, SIGTERM, SIGINT and SIGHUP stop every browser first, then end the process
/// with the usual 128 + signal status, except SIGTERM and SIGINT in a host that handles them itself
/// ([`host_handles_exit_signals`]).
#[cfg(unix)]
fn stop_browsers_on_exit_signals() {
    static ONCE: OnceLock<()> = OnceLock::new();
    ONCE.get_or_init(|| {
        use tokio::signal::unix::{SignalKind, signal};
        tokio::spawn(async {
            let (Ok(mut term), Ok(mut int), Ok(mut hup)) = (
                signal(SignalKind::terminate()),
                signal(SignalKind::interrupt()),
                signal(SignalKind::hangup()),
            ) else {
                return;
            };
            loop {
                let code = tokio::select! {
                    _ = term.recv() => 143,
                    _ = int.recv() => 130,
                    _ = hup.recv() => 129,
                };
                stop_all_browsers();
                let host_finishes = code != 129
                    && HOST_HANDLES_EXIT_SIGNALS.load(std::sync::atomic::Ordering::SeqCst);
                if !host_finishes {
                    std::process::exit(code);
                }
            }
        });
    });
}

impl Drop for Browser {
    fn drop(&mut self) {
        self.kill();
    }
}

/// `ffmpeg` for recordings: PATH, Homebrew, then Playwright's copy.
pub fn find_ffmpeg() -> Option<PathBuf> {
    for p in [
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        "/usr/bin/ffmpeg",
    ] {
        if Path::new(p).is_file() {
            return Some(PathBuf::from(p));
        }
    }
    if let Some(paths) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&paths) {
            let p = dir.join("ffmpeg");
            if p.is_file() {
                return Some(p);
            }
        }
    }
    let home = std::env::var_os("HOME").map(PathBuf::from)?;
    let cache = if cfg!(target_os = "macos") {
        home.join("Library/Caches/ms-playwright")
    } else {
        home.join(".cache/ms-playwright")
    };
    std::fs::read_dir(cache)
        .ok()?
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().starts_with("ffmpeg-"))
        .flat_map(|e| std::fs::read_dir(e.path()).into_iter().flatten().flatten())
        .map(|e| e.path())
        .find(|p| {
            p.file_name()
                .is_some_and(|n| n.to_string_lossy().starts_with("ffmpeg-"))
                && p.is_file()
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A browser that crashed: nobody waits 30 seconds to learn it, and the next tab gets a new one.
    #[tokio::test]
    async fn a_call_after_the_browser_ended_fails_at_once() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("ws://{}", listener.local_addr().unwrap());
        tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let mut ws = tokio_tungstenite::accept_async(socket).await.unwrap();
            let _ = ws.next().await;
        });
        let cdp = Cdp::connect(&url).await.unwrap();
        for n in 0..3 {
            let call = cdp.call(None, "Browser.getVersion", json!({}));
            let out = tokio::time::timeout(Duration::from_secs(2), call).await;
            let closed = Err("browser connection closed".to_string());
            assert_eq!(out, Ok(closed), "call {n}");
        }
    }

    #[test]
    fn playwright_shell_is_preferred_and_newest_first() {
        let home = tempfile::tempdir().unwrap();
        let cache = home.path().join("Library/Caches/ms-playwright");
        for rev in [1194, 1255] {
            let d = cache.join(format!(
                "chromium_headless_shell-{rev}/chrome-headless-shell-mac-arm64"
            ));
            std::fs::create_dir_all(&d).unwrap();
            std::fs::write(d.join("chrome-headless-shell"), b"").unwrap();
        }
        let c = browser_candidates("macos", Some(home.path()), None);
        assert_eq!(c[0].kind, "playwright-headless-shell");
        assert!(c[0].path.to_string_lossy().contains("1255"));
        assert!(c.iter().any(|x| x.kind == "chrome"));
        assert!(!c[0].needs_headless_flag());
    }
}
