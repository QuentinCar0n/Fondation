#![allow(dead_code)]
//! Real daemon on a loopback port for the client core tests. `stop`/`restart` keep the port and
//! the data dir, for the reconnect tests.

use std::net::SocketAddr;
use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use tempfile::TempDir;
use tokio::net::TcpListener;
use tokio::task::JoinHandle;

pub struct TestDaemon {
    pub addr: SocketAddr,
    pub api_token: String,
    pub dir: TempDir,
    pub runtime: Arc<FondationRuntime>,
    server: Option<JoinHandle<()>>,
}

fn build(
    dir: &std::path::Path,
    port: u16,
    listener: TcpListener,
) -> (Arc<FondationRuntime>, String, JoinHandle<()>) {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let token = fondation_remote::local_guard::ensure_token(rt.store.data_dir()).unwrap();
    let app = build_router(Arc::clone(&rt)).into_make_service_with_connect_info::<SocketAddr>();
    let handle = tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    (rt, token, handle)
}

impl TestDaemon {
    pub async fn start() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let (runtime, api_token, handle) = build(dir.path(), addr.port(), listener);
        Self {
            addr,
            api_token,
            dir,
            runtime,
            server: Some(handle),
        }
    }

    pub fn url(&self) -> String {
        format!("http://{}", self.addr)
    }

    /// Aborts the server task; open connections close with it.
    pub async fn stop(&mut self) {
        if let Some(h) = self.server.take() {
            h.abort();
            let _ = h.await;
        }
    }

    /// Starts a fresh runtime on the same port and data dir (after `stop`).
    pub async fn restart(&mut self) {
        self.stop().await;
        let mut listener = None;
        for _ in 0..50 {
            match TcpListener::bind(self.addr).await {
                Ok(l) => {
                    listener = Some(l);
                    break;
                }
                Err(_) => tokio::time::sleep(std::time::Duration::from_millis(100)).await,
            }
        }
        let (runtime, token, handle) = build(
            self.dir.path(),
            self.addr.port(),
            listener.expect("rebind port"),
        );
        self.runtime = runtime;
        self.api_token = token;
        self.server = Some(handle);
    }
}

/// The brief's tuple (the daemon stays alive as long as the runtime and dir are held).
pub async fn spawn() -> (SocketAddr, Arc<FondationRuntime>, TempDir, String) {
    let mut d = TestDaemon::start().await;
    let server = d.server.take();
    std::mem::forget(server); // detached: the task lives until the test runtime ends
    (d.addr, d.runtime, d.dir, d.api_token)
}
