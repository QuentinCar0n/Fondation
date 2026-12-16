//! Route de banc des bots (tâche 25, `POST /api/bots/{id}/bench-turn`) dans le vrai routeur du
//! démon : montée quand `FONDATION_BOTS_BENCH=1`, derrière la même garde que le reste de l'API
//! (jeton d'API exigé pour un pair non local). Le cas sans la variable (404) est couvert par
//! `fondation-bots` (`api::tests::bench_turn_route_is_hidden_without_env`).
//!
//! Seul test de ce binaire : il pose la variable avant de démarrer le runtime tokio. Le helper
//! est un faux coupé (aucun socket réel), les dossiers des bots sont dans un dossier temporaire.

use std::net::SocketAddr;
use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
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

#[test]
fn bench_turn_route_is_mounted_behind_the_api_token() {
    // SAFETY: seul test du binaire, posé avant le runtime : aucun autre fil ne lit
    // l'environnement à ce moment.
    unsafe { std::env::set_var("FONDATION_BOTS_BENCH", "1") };
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(run());
}

async fn run() {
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
    let auth = format!("Bearer {token}");

    let local = [("Host", "127.0.0.1")];
    let new_bot = json!({
        "name": "Bench",
        "avatar": "B",
        "engine": { "kind": "provider", "providerInstanceId": "replay", "model": "m" },
        "mode": "full_access",
        "template": "empty",
    });
    let (c, body) = raw(addr, "POST", "/api/bots", &local, &new_bot.to_string()).await;
    assert_eq!(c, 201, "{body}");
    let bot_id = json_body(&body)["id"].as_str().unwrap().to_string();
    let path = format!("/api/bots/{bot_id}/bench-turn");
    let secs = json!({ "secs": 1 }).to_string();

    // Pair non local (`tailscale serve` : loopback, Host du tailnet) : jeton d'API exigé.
    let ts = "mac.tail1234.ts.net";
    let (c, _) = raw(addr, "POST", &path, &[("Host", ts)], &secs).await;
    assert_eq!(c, 401);
    let (c, _) = raw(
        addr,
        "POST",
        &path,
        &[("Host", ts), ("Authorization", "Bearer wrong")],
        &secs,
    )
    .await;
    assert_eq!(c, 401);
    assert!(
        rt.bots
            .get()
            .unwrap()
            .supervisor
            .active_turn(&bot_id)
            .is_none(),
        "no turn without the token"
    );

    // Avec le jeton : la route existe et ouvre le tour.
    let (c, body) = raw(
        addr,
        "POST",
        &path,
        &[("Host", ts), ("Authorization", &auth)],
        &secs,
    )
    .await;
    assert_eq!(c, 200, "{body}");
    let v = json_body(&body);
    assert_eq!(v["botId"], bot_id.as_str());
    assert_eq!(v["secs"], 1);
    assert!(v["mcpToken"].as_str().is_some_and(|t| t.len() == 64));
    let sup = rt.bots.get().unwrap().supervisor.clone();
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
