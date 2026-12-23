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

pub mod page;
pub mod scripts;
#[cfg(feature = "test-support")]
pub mod test_support;

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use futures_util::{SinkExt, StreamExt};
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::io::BufReader;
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

/// Where this host keeps browsers and Playwright's downloads.
#[derive(Debug, Clone, Default)]
pub struct HostFolders {
    /// The user's home folder.
    pub home: Option<PathBuf>,
    /// `PLAYWRIGHT_BROWSERS_PATH`, instead of Playwright's usual folder.
    pub playwright_cache: Option<PathBuf>,
    /// Windows: the user's Local application folder.
    pub local_app_data: Vec<PathBuf>,
    /// Windows: `Program Files`, 64-bit then 32-bit.
    pub program_files: Vec<PathBuf>,
}

impl HostFolders {
    pub fn from_host() -> Self {
        let var = |name: &str| {
            std::env::var_os(name)
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
        };
        #[cfg(windows)]
        let home = fondation_platform::paths::home_dir();
        #[cfg(not(windows))]
        let home = std::env::var_os("HOME").map(PathBuf::from);
        #[cfg(windows)]
        let (local_app_data, program_files) = (
            fondation_platform::paths::local_app_folders(home.as_deref().unwrap_or(Path::new(""))),
            ["ProgramW6432", "ProgramFiles", "ProgramFiles(x86)"]
                .into_iter()
                .filter_map(var)
                .collect(),
        );
        #[cfg(not(windows))]
        let (local_app_data, program_files) = (Vec::new(), Vec::new());
        Self {
            home,
            playwright_cache: var("PLAYWRIGHT_BROWSERS_PATH").filter(|v| v.as_os_str() != "0"),
            local_app_data,
            program_files,
        }
    }

    /// The folders Playwright downloads to on `os`: the one of `PLAYWRIGHT_BROWSERS_PATH`, else
    /// its usual ones.
    pub fn playwright_caches(&self, os: &str) -> Vec<PathBuf> {
        match &self.playwright_cache {
            Some(c) => vec![c.clone()],
            None => self.usual_playwright_caches(os),
        }
    }

    fn usual_playwright_caches(&self, os: &str) -> Vec<PathBuf> {
        match os {
            "windows" => self
                .local_app_data
                .iter()
                .map(|d| d.join("ms-playwright"))
                .collect(),
            "macos" => self
                .home
                .iter()
                .map(|h| h.join("Library/Caches/ms-playwright"))
                .collect(),
            _ => self
                .home
                .iter()
                .map(|h| h.join(".cache/ms-playwright"))
                .collect(),
        }
    }
}

/// Candidates on `os`, most preferred first.
pub fn browser_candidates(os: &str, folders: &HostFolders) -> Vec<BrowserExecutable> {
    let mut out = Vec::new();
    let home = folders.home.as_deref();
    let shell = if os == "windows" {
        "chrome-headless-shell.exe"
    } else {
        "chrome-headless-shell"
    };
    for cache in folders.playwright_caches(os) {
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
                let exe = plat.path().join(shell);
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
        // Every Windows 10 and 11 has Edge.
        "windows" => {
            for (rel, kind) in [
                (r"Google\Chrome\Application\chrome.exe", "chrome"),
                (r"Chromium\Application\chrome.exe", "chromium"),
                (r"Microsoft\Edge\Application\msedge.exe", "edge"),
                (
                    r"BraveSoftware\Brave-Browser\Application\brave.exe",
                    "brave",
                ),
            ] {
                // For all users, then for this one.
                for dir in folders.program_files.iter().chain(&folders.local_app_data) {
                    out.push(BrowserExecutable {
                        path: dir.join(rel),
                        kind,
                    });
                }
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
    browser_candidates(std::env::consts::OS, &HostFolders::from_host())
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

type Pending = Mutex<HashMap<u64, oneshot::Sender<Result<Value, String>>>>;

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
        let pending: Arc<Pending> = Arc::new(Mutex::new(HashMap::new()));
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
                    if let Some(tx) = p2.lock().remove(&id) {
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
            for (_, tx) in p2.lock().drain() {
                let _ = tx.send(Err("browser connection closed".into()));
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
        self.pending.lock().insert(id, tx);
        if self.tx.send(Message::Text(msg.to_string().into())).is_err() {
            self.pending.lock().remove(&id);
            return Err("browser connection closed".into());
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(r)) => r,
            Ok(Err(_)) => Err("browser connection closed".into()),
            Err(_) => {
                self.pending.lock().remove(&id);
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

/// A running headless browser. Dropping it kills the process.
pub struct Browser {
    pub cdp: Arc<Cdp>,
    pub executable: BrowserExecutable,
    pub download_dir: PathBuf,
    pub profile_dir: PathBuf,
    process: Mutex<Process>,
}

/// The browser process and its two folders. Dropping it, also when a launch fails, stops the
/// process and removes the folders, on a thread of its own: the drop does not wait.
struct Process {
    /// Its entry in [`browsers`].
    id: u64,
    child: Child,
}

/// A browser this process started: listed from its start until its folders are gone.
struct Started {
    /// `None` once it is stopped: the pid may go to another program.
    pid: Option<u32>,
    /// The profile and the downloads.
    folders: Vec<PathBuf>,
    /// Windows: the browser with its renderer, GPU and network processes.
    #[cfg(windows)]
    tree: Arc<fondation_platform::process::ProcessTree>,
}

impl Started {
    /// Ends the browser, once. Windows: with its helpers, which would keep its files open.
    fn kill(&mut self) {
        let Some(_pid) = self.pid.take() else {
            return;
        };
        #[cfg(windows)]
        let _ = self.tree.kill();
        #[cfg(not(windows))]
        let _ = fondation_platform::process::signal_pid(_pid, false);
    }
}

/// How long the folders of a stopped browser are tried.
const REMOVAL_LIMIT: Duration = Duration::from_secs(15);
/// How long they must stay away to count as removed. macOS and Linux: the browser's helper
/// processes end a moment after it, and may still write.
const REMOVAL_SETTLE: Duration = Duration::from_secs(1);
/// The same two at the end of the program, which waits for them.
const EXIT_REMOVAL_LIMIT: Duration = Duration::from_secs(2);
const EXIT_REMOVAL_SETTLE: Duration = Duration::from_millis(200);

impl Process {
    fn spawn(cmd: &mut Command, folders: Vec<tempfile::TempDir>) -> std::io::Result<Self> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        #[cfg(windows)]
        let (child, tree) = fondation_platform::process::spawn_tree(cmd)?;
        #[cfg(not(windows))]
        let child = cmd.spawn()?;
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let started = Started {
            pid: child.id(),
            folders: folders.into_iter().map(tempfile::TempDir::keep).collect(),
            #[cfg(windows)]
            tree: Arc::new(tree),
        };
        browsers().lock().insert(id, started);
        Ok(Self { id, child })
    }

    fn stop(&mut self) {
        if let Some(started) = browsers().lock().get_mut(&self.id) {
            #[cfg(windows)]
            started.kill();
            started.pid = None;
        }
        let _ = self.child.start_kill();
    }
}

impl Drop for Process {
    fn drop(&mut self) {
        self.stop();
        let id = self.id;
        if !browsers().lock().contains_key(&id) {
            return;
        }
        let remove = move || remove_stopped(id, Instant::now() + REMOVAL_LIMIT);
        // Without a thread the folders stay listed, for `stop_all_browsers`.
        let _ = std::thread::Builder::new()
            .name("browser-folders".into())
            .spawn(remove);
    }
}

/// Removes the folders of the stopped browser `id`, then takes it off the list. Until then, and
/// when they are not gone by `until`, `stop_all_browsers` tries again as the program ends.
fn remove_stopped(id: u64, until: Instant) {
    let Some(folders) = browsers().lock().get(&id).map(|b| b.folders.clone()) else {
        return;
    };
    // Windows keeps a file that is still open: nothing goes before the last process.
    #[cfg(windows)]
    {
        let tree = browsers().lock().get(&id).map(|b| Arc::clone(&b.tree));
        while tree.as_ref().is_some_and(|t| t.is_alive()) && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    if remove_folders(&folders, until, REMOVAL_SETTLE) {
        browsers().lock().remove(&id);
    }
}

/// Removes `folders`, again and again until they have all been away for `settle` or `until`
/// comes: a process that is ending keeps its files open, or writes a last one. Whether they are
/// gone; each one that is not is logged.
pub fn remove_folders(folders: &[PathBuf], until: Instant, settle: Duration) -> bool {
    let there = |dir: &PathBuf| dir.symlink_metadata().is_ok();
    let mut away_since: Option<Instant> = None;
    loop {
        for dir in folders.iter().filter(|dir| there(dir)) {
            away_since = None;
            let _ = std::fs::remove_dir_all(dir);
        }
        let away = !folders.iter().any(there);
        if away && away_since.get_or_insert_with(Instant::now).elapsed() >= settle {
            return true;
        }
        if Instant::now() >= until {
            for dir in folders.iter().filter(|dir| there(dir)) {
                tracing::warn!(folder = %dir.display(), "browser_folder_not_removed");
            }
            return away;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

impl Browser {
    pub async fn launch(exe: &BrowserExecutable) -> Result<Arc<Self>, String> {
        let profile = tempfile::Builder::new()
            .prefix("fondation-browser-")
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
        let download_dir = downloads.path().to_path_buf();
        let profile_dir = profile.path().to_path_buf();
        let mut process = Process::spawn(&mut cmd, vec![profile, downloads])
            .map_err(|e| format!("could not start {}: {e}", exe.path.display()))?;
        stop_browsers_on_exit_signals();
        let stderr = process.child.stderr.take().ok_or("no stderr")?;
        let mut lines = fondation_platform::lines::LossyLines::new(BufReader::new(stderr));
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
            profile_dir,
            process: Mutex::new(process),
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
        self.process.lock().stop();
    }
}

/// The browsers this process started, until their folders are gone.
fn browsers() -> &'static Mutex<HashMap<u64, Started>> {
    static BROWSERS: OnceLock<Mutex<HashMap<u64, Started>>> = OnceLock::new();
    BROWSERS.get_or_init(|| Mutex::new(HashMap::new()))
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

/// Stops every browser this process started (SIGKILL) and removes their folders, those of a
/// browser dropped a moment ago included: the program is about to end, and the thread of that drop
/// with it. Returns at once when there is nothing left, else within 2 seconds. Safe to call more
/// than once, also from two threads.
pub fn stop_all_browsers() {
    let left: Vec<(u64, Vec<PathBuf>)> = {
        let mut browsers = browsers().lock();
        browsers.values_mut().for_each(Started::kill);
        browsers
            .iter()
            .map(|(id, b)| (*id, b.folders.clone()))
            .collect()
    };
    if left.is_empty() {
        return;
    }
    let folders: Vec<PathBuf> = left.iter().flat_map(|(_, f)| f.clone()).collect();
    let until = Instant::now() + EXIT_REMOVAL_LIMIT;
    if remove_folders(&folders, until, EXIT_REMOVAL_SETTLE) {
        let mut browsers = browsers().lock();
        for (id, _) in &left {
            browsers.remove(id);
        }
    }
}

/// Windows: Ctrl+C, Ctrl+Break and the console closing stop every browser first, then end the
/// process with `STATUS_CONTROL_C_EXIT`, as their default handling would. A host that handles
/// them itself ([`host_handles_exit_signals`], `fondationd up`) stops the browsers in its own
/// shutdown: nothing is listened to here then, so a Ctrl+C the daemon ignores on purpose (one
/// sent to the console it shares with agents) never stops the browsers.
#[cfg(windows)]
fn stop_browsers_on_exit_signals() {
    static ONCE: OnceLock<()> = OnceLock::new();
    ONCE.get_or_init(|| {
        if HOST_HANDLES_EXIT_SIGNALS.load(std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        use tokio::signal::windows::{ctrl_break, ctrl_close};
        tokio::spawn(async {
            let (Ok(mut brk), Ok(mut close)) = (ctrl_break(), ctrl_close()) else {
                return;
            };
            tokio::select! {
                r = tokio::signal::ctrl_c() => if r.is_err() { return },
                _ = brk.recv() => {}
                _ = close.recv() => {}
            }
            stop_all_browsers();
            const STATUS_CONTROL_C_EXIT: u32 = 0xC000_013A;
            std::process::exit(STATUS_CONTROL_C_EXIT as i32);
        });
    });
}

/// `kill_on_drop` does not run when the daemon is stopped by a signal, which left Chromium running
/// with no parent. Once a browser exists, SIGTERM, SIGINT and SIGHUP stop every browser first, then
/// end the process with the usual 128 + signal status, except SIGTERM and SIGINT in a host that
/// handles them itself ([`host_handles_exit_signals`]).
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
    #[cfg(not(windows))]
    for p in [
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
        "/usr/bin/ffmpeg",
    ] {
        if Path::new(p).is_file() {
            return Some(PathBuf::from(p));
        }
    }
    let path = std::env::var_os("PATH").unwrap_or_default();
    std::env::split_paths(&path)
        .map(|dir| dir.join(format!("ffmpeg{}", std::env::consts::EXE_SUFFIX)))
        .find(|p| p.is_file())
        .or_else(|| playwright_ffmpeg(std::env::consts::OS, &HostFolders::from_host()))
}

/// Playwright's `ffmpeg-<rev>/ffmpeg-<platform>`. macOS and Linux: in the usual cache first, also
/// when `PLAYWRIGHT_BROWSERS_PATH` names another folder.
fn playwright_ffmpeg(os: &str, folders: &HostFolders) -> Option<PathBuf> {
    let mut caches = folders.playwright_caches(os);
    if os != "windows" {
        caches.splice(0..0, folders.usual_playwright_caches(os));
    }
    caches
        .into_iter()
        .flat_map(|cache| std::fs::read_dir(cache).into_iter().flatten().flatten())
        .filter(|e| e.file_name().to_string_lossy().starts_with("ffmpeg-"))
        .flat_map(|e| std::fs::read_dir(e.path()).into_iter().flatten().flatten())
        .map(|e| e.path())
        .find(|p| {
            p.file_name()
                .is_some_and(|n| n.to_string_lossy().starts_with("ffmpeg-"))
                && p.is_file()
        })
}

/// Said when [`find_ffmpeg`] finds none, with what to run once on the host.
pub(crate) fn ffmpeg_missing() -> String {
    let command = if cfg!(windows) {
        "winget install ffmpeg"
    } else {
        "brew install ffmpeg"
    };
    format!(
        "Recording needs ffmpeg on the host. Run this once on the host, then try again: {command}"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The list of live browsers is one for the whole process.
    static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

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
        let folders = HostFolders {
            home: Some(home.path().into()),
            ..Default::default()
        };
        let c = browser_candidates("macos", &folders);
        assert_eq!(c[0].kind, "playwright-headless-shell");
        assert!(c[0].path.to_string_lossy().contains("1255"));
        assert!(c.iter().any(|x| x.kind == "chrome"));
        assert!(!c[0].needs_headless_flag());
    }

    /// Playwright's folder and program names on Windows, and the browsers installed for all users
    /// or for one.
    #[test]
    fn windows_browsers_and_ffmpeg_are_found_in_their_folders() {
        let root = tempfile::tempdir().unwrap();
        let folders = HostFolders {
            home: Some(root.path().join("home")),
            playwright_cache: None,
            local_app_data: vec![root.path().join("local")],
            program_files: vec![root.path().join("pf"), root.path().join("pf86")],
        };
        let found = || {
            browser_candidates("windows", &folders)
                .into_iter()
                .find(|c| c.path.is_file())
        };
        assert_eq!(found(), None);
        assert_eq!(playwright_ffmpeg("windows", &folders), None);
        let edge = browser_candidates("windows", &folders)
            .into_iter()
            .find(|c| c.kind == "edge" && c.path.starts_with(root.path().join("pf86")))
            .unwrap();
        std::fs::create_dir_all(edge.path.parent().unwrap()).unwrap();
        std::fs::write(&edge.path, b"").unwrap();
        assert_eq!(found(), Some(edge));
        let cache = root.path().join("local").join("ms-playwright");
        let shell = cache
            .join("chromium_headless_shell-1255")
            .join("chrome-headless-shell-win64")
            .join("chrome-headless-shell.exe");
        std::fs::create_dir_all(shell.parent().unwrap()).unwrap();
        std::fs::write(&shell, b"").unwrap();
        assert_eq!(found().unwrap().path, shell, "Playwright's is preferred");
        let ffmpeg = cache.join("ffmpeg-1011").join("ffmpeg-win64.exe");
        std::fs::create_dir_all(ffmpeg.parent().unwrap()).unwrap();
        std::fs::write(&ffmpeg, b"").unwrap();
        assert_eq!(playwright_ffmpeg("windows", &folders), Some(ffmpeg));
    }

    /// A launch that fails leaves neither the process on the list of live browsers (its pid may
    /// go to another program) nor its folders.
    #[test]
    fn a_failed_launch_leaves_nothing() {
        let _one = ONE_AT_A_TIME.lock();
        let path = if cfg!(windows) {
            PathBuf::from(r"C:\Windows\System32\whoami.exe")
        } else {
            PathBuf::from("/bin/ls")
        };
        let rt = tokio::runtime::Runtime::new().unwrap();
        let err = rt
            .block_on(Browser::launch(&BrowserExecutable {
                path,
                kind: "override",
            }))
            .err()
            .expect("not a browser");
        assert_eq!(err, "browser exited before it was ready");
        assert!(browsers().lock().values().all(|b| b.pid.is_none()));
        // Its folders go behind the drop, and nothing stays on the list.
        wait_for("an empty list", || browsers().lock().is_empty());
    }

    fn wait_for(what: &str, mut ok: impl FnMut() -> bool) {
        let start = Instant::now();
        while !ok() {
            assert!(start.elapsed() < Duration::from_secs(20), "no {what}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    const FAKE: &str = "FONDATION_TEST_FAKE_BROWSER";

    /// The fake browser and its helper process: this test binary again. The browser waits to be
    /// killed; the helper writes in the profile as long as it can, or until `stop` is there.
    #[test]
    #[ignore = "child process of the tests below"]
    fn fake_browser() {
        let Ok(role) = std::env::var(FAKE) else {
            return;
        };
        let var = |name: &str| PathBuf::from(std::env::var_os(name).unwrap());
        let (profile, outside) = (var("FAKE_PROFILE"), var("FAKE_OUTSIDE"));
        if role == "browser" {
            let mut helper = std::process::Command::new(std::env::current_exe().unwrap())
                .args(std::env::args_os().skip(1))
                .env(FAKE, "helper")
                .spawn()
                .unwrap();
            let _ = helper.wait();
            return;
        }
        let remakes = std::env::var_os("FAKE_REMAKES").is_some();
        let cache = profile.join("Default").join("Cache");
        std::fs::create_dir_all(&cache).unwrap();
        let start = Instant::now();
        for n in 0u64.. {
            if remakes {
                let _ = std::fs::create_dir_all(&cache);
            }
            let written = std::fs::write(cache.join(format!("{n}")), "x").is_ok();
            if n == 5 {
                std::fs::write(outside.join("writing"), "").unwrap();
            }
            if (!written && !remakes)
                || outside.join("stop").exists()
                || start.elapsed() > Duration::from_secs(30)
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        std::fs::write(outside.join("ended"), "").unwrap();
    }

    /// Starts the fake browser, its helper already writing. `remakes`: the helper makes the
    /// folder again when it is gone. Returns the profile and the downloads too.
    fn start_fake(outside: &Path, remakes: bool) -> (Process, Vec<PathBuf>) {
        let folders = vec![tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap()];
        let paths: Vec<PathBuf> = folders.iter().map(|d| d.path().to_path_buf()).collect();
        let mut cmd = Command::new(std::env::current_exe().unwrap());
        cmd.args(["--exact", "tests::fake_browser", "--ignored"])
            .env(FAKE, "browser")
            .env("FAKE_PROFILE", &paths[0])
            .env("FAKE_OUTSIDE", outside)
            .env_remove("FAKE_REMAKES")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        if remakes {
            cmd.env("FAKE_REMAKES", "1");
        }
        let process = Process::spawn(&mut cmd, folders).unwrap();
        wait_for("file of the helper", || outside.join("writing").exists());
        (process, paths)
    }

    /// The helper of a killed browser goes on writing, and even makes the profile again: the drop
    /// does not wait for it, and the folders are gone for good once it has ended. (Windows ends
    /// it with the browser.)
    #[tokio::test]
    async fn the_folders_of_a_dropped_browser_go_after_its_helpers() {
        let _one = ONE_AT_A_TIME.lock();
        let outside = tempfile::tempdir().unwrap();
        let (process, folders) = start_fake(outside.path(), true);
        let start = Instant::now();
        drop(process);
        let took = start.elapsed();
        assert!(took < Duration::from_millis(500), "the drop took {took:?}");
        std::thread::sleep(Duration::from_millis(400));
        std::fs::write(outside.path().join("stop"), "").unwrap();
        if cfg!(unix) {
            wait_for("end of the helper", || {
                outside.path().join("ended").exists()
            });
        }
        wait_for("empty list", || browsers().lock().is_empty());
        assert!(folders.iter().all(|f| !f.exists()), "{folders:?}");
    }

    /// The end of the program right after a drop: the removal under way is finished, not lost.
    #[tokio::test]
    async fn stop_all_browsers_finishes_the_removal_of_a_dropped_browser() {
        let _one = ONE_AT_A_TIME.lock();
        let outside = tempfile::tempdir().unwrap();
        let (dropped, folders) = start_fake(outside.path(), false);
        drop(dropped);
        stop_all_browsers();
        assert!(folders.iter().all(|f| !f.exists()), "{folders:?}");
        assert!(browsers().lock().is_empty());
    }

    /// The end of the program with a browser that runs.
    #[tokio::test]
    async fn stop_all_browsers_leaves_no_browser_and_no_folder() {
        let _one = ONE_AT_A_TIME.lock();
        let outside = tempfile::tempdir().unwrap();
        let (mut running, folders) = start_fake(outside.path(), false);
        let start = Instant::now();
        stop_all_browsers();
        let took = start.elapsed();
        assert!(folders.iter().all(|f| !f.exists()), "{folders:?}");
        assert!(took < Duration::from_secs(3), "{took:?}");
        assert!(browsers().lock().is_empty());
        // Nothing left: no wait.
        let start = Instant::now();
        stop_all_browsers();
        assert!(start.elapsed() < EXIT_REMOVAL_SETTLE);
        wait_for("end of the browser", || {
            running.child.try_wait().unwrap().is_some()
        });
    }

    /// Windows: the helpers end with the browser, before its folders are removed.
    #[cfg(windows)]
    #[tokio::test]
    async fn the_helpers_end_with_the_browser_at_the_end_of_the_program_windows() {
        let _one = ONE_AT_A_TIME.lock();
        let outside = tempfile::tempdir().unwrap();
        let (running, folders) = start_fake(outside.path(), true);
        let tree = Arc::clone(&browsers().lock()[&running.id].tree);
        stop_all_browsers();
        assert!(!tree.is_alive(), "a helper still runs");
        assert!(folders.iter().all(|f| !f.exists()), "{folders:?}");
        drop(running);
    }

    /// A folder that cannot be removed stays on the list: the end of the program tries again.
    #[cfg(windows)]
    #[tokio::test]
    async fn a_folder_that_stays_is_tried_again_at_the_end_windows() {
        use std::os::windows::fs::OpenOptionsExt;
        let _one = ONE_AT_A_TIME.lock();
        let outside = tempfile::tempdir().unwrap();
        let (mut stopped, folders) = start_fake(outside.path(), false);
        let held = std::fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .share_mode(0)
            .open(folders[1].join("held"))
            .unwrap();
        stopped.stop();
        remove_stopped(stopped.id, Instant::now() + Duration::from_millis(300));
        assert!(folders[1].exists());
        assert!(browsers().lock().contains_key(&stopped.id), "forgotten");
        drop(held);
        stop_all_browsers();
        assert!(folders.iter().all(|f| !f.exists()), "{folders:?}");
        assert!(browsers().lock().is_empty());
    }

    /// macOS and Linux: the copy of the usual cache is found when `PLAYWRIGHT_BROWSERS_PATH`
    /// names a folder without one, and first when both have one.
    #[test]
    fn ffmpeg_is_looked_for_in_the_usual_cache_first() {
        for (os, usual) in [
            ("macos", "Library/Caches/ms-playwright"),
            ("linux", ".cache/ms-playwright"),
        ] {
            let home = tempfile::tempdir().unwrap();
            let other = tempfile::tempdir().unwrap();
            let folders = HostFolders {
                home: Some(home.path().into()),
                playwright_cache: Some(other.path().into()),
                ..Default::default()
            };
            let install = |cache: &Path| {
                let ffmpeg = cache.join("ffmpeg-1011").join("ffmpeg-x");
                std::fs::create_dir_all(ffmpeg.parent().unwrap()).unwrap();
                std::fs::write(&ffmpeg, b"").unwrap();
                ffmpeg
            };
            let usual = install(&home.path().join(usual));
            assert_eq!(playwright_ffmpeg(os, &folders), Some(usual.clone()));
            let named = install(other.path());
            assert_eq!(playwright_ffmpeg(os, &folders), Some(usual.clone()));
            std::fs::remove_file(usual).unwrap();
            assert_eq!(playwright_ffmpeg(os, &folders), Some(named));
        }
    }

    /// The helper alone, which nothing kills on any system: gone once is not gone for good.
    #[test]
    fn folders_are_removed_until_nothing_writes_them_again() {
        let outside = tempfile::tempdir().unwrap();
        let profile = tempfile::tempdir().unwrap().keep();
        let mut helper = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "tests::fake_browser", "--ignored"])
            .env(FAKE, "helper")
            .env("FAKE_PROFILE", &profile)
            .env("FAKE_OUTSIDE", outside.path())
            .env("FAKE_REMAKES", "1")
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        wait_for("file of the helper", || {
            outside.path().join("writing").exists()
        });
        let stop = outside.path().join("stop");
        let stops = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(600));
            std::fs::write(stop, "").unwrap();
        });
        let until = Instant::now() + REMOVAL_LIMIT;
        let gone = remove_folders(std::slice::from_ref(&profile), until, REMOVAL_SETTLE);
        stops.join().unwrap();
        helper.wait().unwrap();
        assert!(gone && !profile.exists());
    }
}
