#![allow(dead_code)]
//! Real daemon on a loopback port for the client core tests.
//!
//! Each incarnation of the daemon lives on a tokio runtime of its own. `stop()` shuts that
//! runtime down, which drops every task of the daemon at once: the accept loop, the keep-alive
//! HTTP connections, the WebSocket handlers (axum spawns those on tasks of their own, so an
//! abort of the accept task alone would leave them served) and the runtime's own background
//! tasks. The old `FondationRuntime` is gone before `restart()` reopens the same data dir.

use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use tempfile::TempDir;
use tokio::net::TcpListener;

pub struct TestDaemon {
    pub addr: SocketAddr,
    pub api_token: String,
    pub dir: TempDir,
    runtime: Option<Arc<FondationRuntime>>,
    /// Kept across restarts: see `stop()`.
    store: Arc<FondationStore>,
    server_rt: Option<tokio::runtime::Runtime>,
    /// A clone of the listening socket, kept for the whole life of the value (see `stop()`).
    port: std::net::TcpListener,
    /// The loop that drops every connection while the daemon is stopped, and its stop flag.
    hole: Option<(Arc<AtomicBool>, std::thread::JoinHandle<()>)>,
}

fn new_server_runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .thread_name("test-daemon")
        .build()
        .unwrap()
}

/// Opens the store on `dir` and serves it on `socket` (a clone of the daemon's listening
/// socket), all on `server_rt`.
async fn launch(
    server_rt: &tokio::runtime::Runtime,
    dir: std::path::PathBuf,
    socket: std::net::TcpListener,
    store: Option<Arc<FondationStore>>,
) -> (SocketAddr, Arc<FondationRuntime>, String) {
    socket.set_nonblocking(true).unwrap();
    server_rt
        .spawn(async move {
            let listener = TcpListener::from_std(socket).expect("test daemon listener");
            let addr = listener.local_addr().unwrap();
            let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
            let store = match store {
                Some(s) => s,
                None => Arc::new(FondationStore::open(&dir).unwrap()),
            };
            let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
            let reg = Arc::new(ProviderRegistry::default());
            reg.register(Arc::new(ReplayAdapter::new("replay")));
            let rt = FondationRuntime::new(id, store, assets, reg, addr.port());
            let token = fondation_remote::local_guard::ensure_token(rt.store.data_dir()).unwrap();
            let app =
                build_router(Arc::clone(&rt)).into_make_service_with_connect_info::<SocketAddr>();
            tokio::spawn(async move {
                let _ = axum::serve(listener, app).await;
            });
            (addr, rt, token)
        })
        .await
        .unwrap()
}

impl TestDaemon {
    pub async fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let server_rt = new_server_runtime();
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let socket = port.try_clone().unwrap();
        let (addr, runtime, api_token) =
            launch(&server_rt, dir.path().to_path_buf(), socket, None).await;
        Self {
            addr,
            api_token,
            dir,
            store: Arc::clone(&runtime.store),
            runtime: Some(runtime),
            server_rt: Some(server_rt),
            port,
            hole: None,
        }
    }

    pub fn runtime(&self) -> &Arc<FondationRuntime> {
        self.runtime.as_ref().expect("daemon is stopped")
    }

    pub fn url(&self) -> String {
        format!("http://{}", self.addr)
    }

    /// Cuts the daemon: every open socket (WebSockets included) is closed and the old
    /// `FondationRuntime` is dropped (waited for).
    ///
    /// The port is never freed, not even for a moment: another test of the same binary binds
    /// `127.0.0.1:0` for its own daemon and could get it, and a client of this daemon would
    /// then be answered by that one (a 401 instead of a network error, seen in CI). So the
    /// listening socket stays open through the clone in `port`, and a loop drops every
    /// connection it gets until `restart()` serves it again.
    ///
    /// The `FondationStore` is deliberately not reopened by `restart()`: after the runtime
    /// is gone, ~11 other holders keep the store alive (process-wide statics and detached
    /// threads of the daemon crates), so its tantivy index lock cannot be taken again inside
    /// one process. A real daemon restart is a new process; here the new runtime reuses the
    /// same store, which keeps all persisted data.
    pub async fn stop(&mut self) {
        let weak = self.runtime.take().map(|rt| Arc::downgrade(&rt));
        if let Some(rt) = self.server_rt.take() {
            rt.shutdown_background(); // drops every task; does not block inside async code
        }
        if self.hole.is_none() {
            self.hole = Some(drop_connections(self.port.try_clone().unwrap()));
        }
        if let Some(weak) = weak {
            for _ in 0..100 {
                if weak.strong_count() == 0 {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            panic!("old FondationRuntime still alive 5 s after stop()");
        }
    }

    /// Starts a fresh runtime on the same port and data dir (after `stop`).
    pub async fn restart(&mut self) {
        self.stop().await;
        self.close_hole();
        let server_rt = new_server_runtime();
        let (_, runtime, token) = launch(
            &server_rt,
            self.dir.path().to_path_buf(),
            self.port.try_clone().unwrap(),
            Some(Arc::clone(&self.store)),
        )
        .await;
        self.runtime = Some(runtime);
        self.api_token = token;
        self.server_rt = Some(server_rt);
    }

    /// Writes what `fondationd up` keeps in its data folder for the programs of this machine:
    /// `identity.json` and the `daemon.json` that names the port.
    pub fn publish(&self) {
        let dir = self.dir.path();
        std::fs::copy(dir.join("id.json"), dir.join("identity.json")).unwrap();
        let sidecar = serde_json::json!({"pid": std::process::id(), "port": self.addr.port()});
        std::fs::write(dir.join("daemon.json"), sidecar.to_string()).unwrap();
    }

    /// `restart` on another port, with another API token.
    pub async fn restart_elsewhere(&mut self) {
        self.stop().await;
        self.close_hole();
        self.port = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        self.addr = self.port.local_addr().unwrap();
        let token = uuid::Uuid::new_v4().simple().to_string();
        std::fs::write(self.dir.path().join("api-token"), token).unwrap();
        self.restart().await;
    }

    fn close_hole(&mut self) {
        if let Some((stop, thread)) = self.hole.take() {
            stop.store(true, Ordering::SeqCst);
            let _ = thread.join();
        }
    }
}

/// Accepts and drops every connection on `socket` until the flag is set.
fn drop_connections(
    socket: std::net::TcpListener,
) -> (Arc<AtomicBool>, std::thread::JoinHandle<()>) {
    socket.set_nonblocking(true).unwrap();
    let stop = Arc::new(AtomicBool::new(false));
    let flag = Arc::clone(&stop);
    let thread = std::thread::spawn(move || {
        while !flag.load(Ordering::SeqCst) {
            match socket.accept() {
                Ok((conn, _)) => drop(conn),
                Err(_) => std::thread::sleep(Duration::from_millis(10)),
            }
        }
    });
    (stop, thread)
}

/// The brief's tuple. The daemon stays up until the process ends (its runtime is leaked).
pub async fn spawn() -> (SocketAddr, Arc<FondationRuntime>, TempDir, String) {
    let mut d = TestDaemon::start().await;
    std::mem::forget(d.server_rt.take());
    // `dir` is not an Option: swap in a throwaway so the real one outlives the daemon value.
    let dir = std::mem::replace(&mut d.dir, tempfile::tempdir().unwrap());
    (d.addr, d.runtime.take().unwrap(), dir, d.api_token.clone())
}

impl Drop for TestDaemon {
    fn drop(&mut self) {
        // Dropping a Runtime inside async code panics; shut it down without blocking.
        if let Some(rt) = self.server_rt.take() {
            rt.shutdown_background();
        }
        self.close_hole();
    }
}

pub mod fake_connect;
pub mod rig;

/// Run states that make the daemon refuse a new command with "thread is busy" (400).
const BUSY_STATES: [&str; 5] = [
    "starting",
    "running",
    "awaiting_input",
    "compacting",
    "awaiting_checkpoint",
];

/// The final reply item is stored a moment before the daemon closes the run, and a command sent
/// in between is refused. Polls `/api/shell` until `thread` has no open run (10 s deadline).
pub async fn wait_idle(base: &str, token: &str, thread: &str) {
    let end = std::time::Instant::now() + Duration::from_secs(10);
    loop {
        let shell: serde_json::Value = reqwest::Client::new()
            .get(format!("{base}/api/shell"))
            .bearer_auth(token)
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let busy = shell["active_threads"]
            .as_array()
            .and_then(|a| a.iter().find(|t| t["id"] == thread))
            .and_then(|t| t["run_state"]["kind"].as_str())
            .is_some_and(|k| BUSY_STATES.contains(&k));
        if !busy {
            return;
        }
        assert!(
            std::time::Instant::now() < end,
            "thread {thread} still has an open run"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}
