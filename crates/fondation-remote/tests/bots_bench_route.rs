//! Route de banc des bots (tâche 25, `POST /api/bots/{id}/bench-turn`) dans le vrai routeur du
//! démon : montée avec `FONDATION_BOTS_BENCH=1`, derrière la même garde que le reste de l'API
//! (jeton d'API exigé pour un pair non local), absente sans la variable.
//!
//! La variable est lue quand le routeur est construit. Chaque test se relance seul dans un
//! processus fils (`in_child`), la variable posée ou retirée pour ce fils seulement : aucun
//! `set_var` dans le processus de test. Le helper est un faux coupé (aucun socket réel), les
//! dossiers des bots sont dans un dossier temporaire.

use std::net::SocketAddr;
use std::process::Command;
use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_bots::api::BENCH_COMPILED;
use fondation_bots::computer::{HelperClient, HelperError, HelperRequest, HelperResponse};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, bots_glue, build_router, local_guard};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// Helper coupé : chaque appel répond `helper_unavailable`.
struct HelperOff;

#[async_trait::async_trait]
impl HelperClient for HelperOff {
    async fn call(&self, _req: HelperRequest) -> Result<HelperResponse, HelperError> {
        Err(HelperError::HelperUnavailable("off in this test".into()))
    }
}

/// Une requête HTTP/1.1 brute (Host exactement celui donné) ; rend le code et le corps.
async fn raw(
    addr: SocketAddr,
    method: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: &str,
) -> (u16, String) {
    let mut s = TcpStream::connect(addr).await.unwrap();
    let mut req = format!("{method} {path} HTTP/1.1\r\n");
    for (k, v) in headers {
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    req.push_str(&format!(
        "Content-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    ));
    s.write_all(req.as_bytes()).await.unwrap();
    let mut got = Vec::new();
    tokio::time::timeout(std::time::Duration::from_secs(10), s.read_to_end(&mut got))
        .await
        .expect("response in time")
        .unwrap();
    let text = String::from_utf8_lossy(&got).to_string();
    let code = text
        .split_whitespace()
        .nth(1)
        .and_then(|c| c.parse().ok())
        .unwrap_or(0);
    let body = text
        .split_once("\r\n\r\n")
        .map(|(_, b)| b.to_string())
        .unwrap_or_default();
    (code, body)
}

/// Corps JSON d'une réponse, découpage `chunked` compris.
fn json_body(body: &str) -> Value {
    if let Ok(v) = serde_json::from_str(body) {
        return v;
    }
    let start = body.find('{').unwrap_or(0);
    let end = body.rfind('}').map_or(body.len(), |i| i + 1);
    serde_json::from_str(&body[start..end]).unwrap_or(Value::Null)
}

/// Marque le processus fils qui exécute vraiment le corps d'un test.
const CHILD_ENV: &str = "FONDATION_BENCH_ROUTE_CHILD";

/// Relance le test `name` seul dans un processus fils, `FONDATION_BOTS_BENCH` posé à `bench`
/// ou retiré pour ce fils seulement. Rend `true` dans le fils, qui exécute alors le corps.
fn in_child(name: &str, bench: Option<&str>) -> bool {
    if std::env::var_os(CHILD_ENV).is_some() {
        return true;
    }
    let mut cmd = Command::new(std::env::current_exe().unwrap());
    cmd.args(["--exact", name, "--nocapture", "--test-threads=1"])
        .env(CHILD_ENV, "1");
    match bench {
        Some(v) => cmd.env("FONDATION_BOTS_BENCH", v),
        None => cmd.env_remove("FONDATION_BOTS_BENCH"),
    };
    let out = cmd.output().unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        out.status.success() && stdout.contains("1 passed"),
        "child {name} failed:\n{stdout}\n{}",
        String::from_utf8_lossy(&out.stderr)
    );
    false
}

fn block_on<F: std::future::Future>(f: F) -> F::Output {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(f)
}

/// Un démon servi sur un port local, un bot Full access créé. Rend l'adresse, le dossier
/// temporaire (à garder en vie), le runtime, le jeton d'API et l'id du bot.
async fn daemon_with_bot() -> (
    SocketAddr,
    tempfile::TempDir,
    Arc<FondationRuntime>,
    String,
    String,
) {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("data")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let rt = FondationRuntime::new(id, store, assets, reg, addr.port());
    let _ = bots_glue::install_with(
        &rt,
        Some(Arc::new(HelperOff)),
        Some(dir.path().join("bots")),
    );
    let app = build_router(Arc::clone(&rt)).into_make_service_with_connect_info::<SocketAddr>();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let token = local_guard::ensure_token(&dir.path().join("data")).unwrap();
    let new_bot = json!({
        "name": "Bench",
        "avatar": "B",
        "engine": { "kind": "provider", "providerInstanceId": "replay", "model": "m" },
        "mode": "full_access",
        "template": "empty",
    });
    // Creating a bot needs the API token, even on loopback (Ruling I11, C-2).
    let bearer = format!("Bearer {token}");
    let local = [("Host", "127.0.0.1"), ("Authorization", bearer.as_str())];
    let (c, body) = raw(addr, "POST", "/api/bots", &local, &new_bot.to_string()).await;
    assert_eq!(c, 201, "{body}");
    let bot_id = json_body(&body)["id"].as_str().unwrap().to_string();
    (addr, dir, rt, token, bot_id)
}

const TS_HOST: &str = "mac.tail1234.ts.net";

#[test]
fn bench_turn_route_is_mounted_behind_the_api_token() {
    if in_child(
        "bench_turn_route_is_mounted_behind_the_api_token",
        Some("1"),
    ) {
        block_on(mounted());
    }
}

#[test]
fn bench_turn_route_is_absent_without_the_variable() {
    if in_child("bench_turn_route_is_absent_without_the_variable", None) {
        block_on(absent(None));
    }
}

#[test]
fn bench_turn_route_needs_exactly_1() {
    if in_child("bench_turn_route_needs_exactly_1", Some(" 1")) {
        block_on(absent(Some(" 1")));
    }
}

/// Le vrai routeur sans la route : 404 même avec le jeton, aucun tour ouvert.
async fn absent(expected_var: Option<&str>) {
    assert_eq!(
        std::env::var("FONDATION_BOTS_BENCH").ok().as_deref(),
        expected_var
    );
    let (addr, _dir, rt, token, bot_id) = daemon_with_bot().await;
    let path = format!("/api/bots/{bot_id}/bench-turn");
    let auth = format!("Bearer {token}");
    let secs = json!({ "secs": 1 }).to_string();
    let (c, _) = raw(
        addr,
        "POST",
        &path,
        &[("Host", TS_HOST), ("Authorization", &auth)],
        &secs,
    )
    .await;
    assert_eq!(c, 404);
    let local = [("Host", "127.0.0.1"), ("Authorization", auth.as_str())];
    let (c, _) = raw(addr, "POST", &path, &local, &secs).await;
    assert_eq!(c, 404);
    // SEC1: without the token a local write stops at the guard.
    let (c, _) = raw(addr, "POST", &path, &[("Host", "127.0.0.1")], &secs).await;
    assert_eq!(c, 401);
    assert!(
        rt.bots
            .get()
            .unwrap()
            .supervisor
            .active_turn(&bot_id)
            .is_none()
    );
}

async fn mounted() {
    assert_eq!(
        std::env::var("FONDATION_BOTS_BENCH").ok().as_deref(),
        Some("1")
    );
    let (addr, _dir, rt, token, bot_id) = daemon_with_bot().await;
    let auth = format!("Bearer {token}");
    let path = format!("/api/bots/{bot_id}/bench-turn");
    let secs = json!({ "secs": 1 }).to_string();
    let sup = rt.bots.get().unwrap().supervisor.clone();

    // Pair non local (`tailscale serve` : loopback, Host du tailnet) : jeton d'API exigé.
    let (c, _) = raw(addr, "POST", &path, &[("Host", TS_HOST)], &secs).await;
    assert_eq!(c, 401);
    let (c, _) = raw(
        addr,
        "POST",
        &path,
        &[("Host", TS_HOST), ("Authorization", "Bearer wrong")],
        &secs,
    )
    .await;
    assert_eq!(c, 401);
    assert!(
        sup.active_turn(&bot_id).is_none(),
        "no turn without the token"
    );

    let (c, body) = raw(
        addr,
        "POST",
        &path,
        &[("Host", TS_HOST), ("Authorization", &auth)],
        &secs,
    )
    .await;
    if !BENCH_COMPILED {
        // Build release sans la feature `bench` : la variable ne monte rien.
        assert_eq!(c, 404, "{body}");
        return;
    }
    // Avec le jeton : la route existe et ouvre le tour.
    assert_eq!(c, 200, "{body}");
    let v = json_body(&body);
    assert_eq!(v["botId"], bot_id.as_str());
    assert_eq!(v["secs"], 1);
    assert!(v["mcpToken"].as_str().is_some_and(|t| t.len() == 64));
    assert!(sup.active_turn(&bot_id).is_some());

    // Le tour se ferme seul après `secs`.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while sup.active_turn(&bot_id).is_some() {
        assert!(
            std::time::Instant::now() < deadline,
            "bench turn never closed"
        );
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
}
