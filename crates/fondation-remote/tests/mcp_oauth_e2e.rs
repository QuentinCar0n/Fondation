//! End to end: the daemon signs in to a local OAuth 2.1 + MCP test server (127.0.0.1 only).
//! Covers discovery (401 hint, protected resource and authorization server metadata), dynamic
//! client registration, the manual client registration, PKCE S256, token storage that no route
//! returns, refresh, and revocation on sign out.

mod app_auth;

use std::collections::HashMap;
use std::sync::Arc;

use axum::extract::{Form, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Redirect, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use base64::Engine;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::net::TcpListener;

#[derive(Default)]
struct Mock {
    base: String,
    clients: HashMap<String, Option<String>>,
    codes: HashMap<String, (String, String, String)>, // code -> (client_id, challenge, resource)
    access: Vec<String>,
    refresh: Vec<String>,
    revoked: Vec<String>,
    refresh_grants: usize,
    seq: usize,
}

type M = Arc<Mutex<Mock>>;

fn next(m: &mut Mock, prefix: &str) -> String {
    m.seq += 1;
    format!("{prefix}-{}-{}", m.seq, "x".repeat(24))
}

async fn prm(State(m): State<M>) -> Json<Value> {
    let b = m.lock().base.clone();
    Json(
        json!({ "resource": format!("{b}/mcp"), "authorization_servers": [format!("{b}/auth")], "scopes_supported": ["docs.read"] }),
    )
}

async fn as_meta(State(m): State<M>) -> Json<Value> {
    let b = m.lock().base.clone();
    Json(json!({
        "issuer": format!("{b}/auth"),
        "authorization_endpoint": format!("{b}/auth/authorize"),
        "token_endpoint": format!("{b}/auth/token"),
        "registration_endpoint": format!("{b}/auth/register"),
        "revocation_endpoint": format!("{b}/auth/revoke"),
        "code_challenge_methods_supported": ["S256"],
        "token_endpoint_auth_methods_supported": ["none", "client_secret_basic"]
    }))
}

async fn register(State(m): State<M>, Json(v): Json<Value>) -> Response {
    assert_eq!(v["redirect_uris"][0], "http://127.0.0.1:33418/callback");
    let mut g = m.lock();
    let id = next(&mut g, "dyn-client");
    g.clients.insert(id.clone(), None);
    (
        StatusCode::CREATED,
        Json(json!({ "client_id": id, "token_endpoint_auth_method": "none" })),
    )
        .into_response()
}

async fn authorize(State(m): State<M>, Query(q): Query<HashMap<String, String>>) -> Response {
    assert_eq!(q["response_type"], "code");
    assert_eq!(q["code_challenge_method"], "S256");
    assert_eq!(q["scope"], "docs.read");
    let mut g = m.lock();
    assert!(g.clients.contains_key(&q["client_id"]), "unknown client");
    let code = next(&mut g, "code");
    g.codes.insert(
        code.clone(),
        (
            q["client_id"].clone(),
            q["code_challenge"].clone(),
            q["resource"].clone(),
        ),
    );
    Redirect::to(&format!(
        "{}?code={code}&state={}",
        q["redirect_uri"], q["state"]
    ))
    .into_response()
}

fn basic(headers: &HeaderMap) -> Option<(String, String)> {
    let h = headers
        .get("authorization")?
        .to_str()
        .ok()?
        .strip_prefix("Basic ")?;
    let raw = String::from_utf8(base64::engine::general_purpose::STANDARD.decode(h).ok()?).ok()?;
    let (a, b) = raw.split_once(':')?;
    Some((a.to_string(), b.to_string()))
}

async fn token(
    State(m): State<M>,
    headers: HeaderMap,
    Form(f): Form<HashMap<String, String>>,
) -> Response {
    let mut g = m.lock();
    let client = match basic(&headers) {
        Some((id, secret)) => {
            if g.clients.get(&id) != Some(&Some(secret)) {
                return (
                    StatusCode::UNAUTHORIZED,
                    Json(json!({"error": "invalid_client"})),
                )
                    .into_response();
            }
            id
        }
        None => {
            let id = f.get("client_id").cloned().unwrap_or_default();
            if g.clients.get(&id) != Some(&None) {
                return (
                    StatusCode::UNAUTHORIZED,
                    Json(json!({"error": "invalid_client"})),
                )
                    .into_response();
            }
            id
        }
    };
    match f.get("grant_type").map(String::as_str) {
        Some("authorization_code") => {
            let Some((cid, challenge, resource)) = g.codes.remove(&f["code"]) else {
                return (
                    StatusCode::BAD_REQUEST,
                    Json(json!({"error": "invalid_grant"})),
                )
                    .into_response();
            };
            let calc = base64::engine::general_purpose::URL_SAFE_NO_PAD
                .encode(Sha256::digest(f["code_verifier"].as_bytes()));
            assert_eq!(cid, client);
            assert_eq!(calc, challenge, "PKCE verifier does not match");
            assert_eq!(resource, f["resource"]);
        }
        Some("refresh_token") => {
            let r = f["refresh_token"].clone();
            if !g.refresh.contains(&r) || g.revoked.contains(&r) {
                return (
                    StatusCode::BAD_REQUEST,
                    Json(json!({"error": "invalid_grant"})),
                )
                    .into_response();
            }
            // Rotation: a refresh token works once.
            g.refresh.retain(|x| x != &r);
            g.refresh_grants += 1;
        }
        _ => {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({"error": "unsupported_grant_type"})),
            )
                .into_response();
        }
    }
    let a = next(&mut g, "access");
    let r = next(&mut g, "refresh");
    g.access.push(a.clone());
    g.refresh.push(r.clone());
    // One second: the daemon refreshes on its next use.
    Json(json!({ "access_token": a, "token_type": "Bearer", "expires_in": 1, "refresh_token": r }))
        .into_response()
}

async fn revoke(State(m): State<M>, Form(f): Form<HashMap<String, String>>) -> StatusCode {
    m.lock().revoked.push(f["token"].clone());
    StatusCode::OK
}

async fn mcp(State(m): State<M>, headers: HeaderMap) -> Response {
    let g = m.lock();
    let ok = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .is_some_and(|t| g.access.iter().any(|a| a == t) && !g.revoked.iter().any(|r| r == t));
    if ok {
        return Json(json!({"jsonrpc": "2.0", "id": 1, "result": {"protocolVersion": "2025-06-18", "capabilities": {}, "serverInfo": {"name": "mock"}}})).into_response();
    }
    let hint = format!(
        r#"Bearer resource_metadata="{}/.well-known/oauth-protected-resource/mcp""#,
        g.base
    );
    (StatusCode::UNAUTHORIZED, [("www-authenticate", hint)]).into_response()
}

async fn spawn_mock() -> (String, M) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
    let m: M = Arc::new(Mutex::new(Mock {
        base: base.clone(),
        ..Default::default()
    }));
    m.lock()
        .clients
        .insert("manual-client".into(), Some("manual-secret".into()));
    let app = Router::new()
        .route("/.well-known/oauth-protected-resource/mcp", get(prm))
        .route("/.well-known/oauth-authorization-server/auth", get(as_meta))
        .route("/auth/register", post(register))
        .route("/auth/authorize", get(authorize))
        .route("/auth/token", post(token))
        .route("/auth/revoke", post(revoke))
        .route("/mcp", post(mcp))
        .with_state(Arc::clone(&m));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (base, m)
}

async fn spawn_daemon() -> (String, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(rt);
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (format!("http://127.0.0.1:{port}"), dir)
}

async fn sign_in_state(c: &reqwest::Client, d: &str, server: &str) -> Value {
    c.post(format!("{d}/api/mcp-oauth/check"))
        .json(&json!({"server": server}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap()
}

#[tokio::test]
async fn mcp_oauth_sign_in_refresh_and_sign_out_against_local_server() {
    let (mock_base, mock) = spawn_mock().await;
    let (d, dir) = spawn_daemon().await;
    let mut auth = reqwest::header::HeaderMap::new();
    auth.insert(
        reqwest::header::AUTHORIZATION,
        app_auth::bearer(dir.path()).parse().unwrap(),
    );
    let c = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .default_headers(auth)
        .build()
        .unwrap();

    c.post(format!("{d}/api/mcp-servers"))
        .json(&json!({"name": "local-docs", "transport": "http", "command_or_url": format!("{mock_base}/mcp")}))
        .send().await.unwrap();

    // Before: the server answers 401, so it needs a sign-in.
    let list: Value = c
        .get(format!("{d}/api/mcp-oauth/servers"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(list["servers"][0]["sign_in"], "signed-out");

    // Start: discovery + dynamic registration + PKCE.
    let start: Value = c
        .post(format!("{d}/api/mcp-oauth/sign-in/start"))
        .json(&json!({"server": "local-docs"}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let auth_url = start["authorization_url"].as_str().unwrap().to_string();
    assert!(auth_url.starts_with(&format!("{mock_base}/auth/authorize?")));
    assert!(auth_url.contains("code_challenge_method=S256"));
    assert!(auth_url.contains("client_id=dyn-client-"));

    // The browser approves: the mock redirects to the callback page.
    let r = c.get(&auth_url).send().await.unwrap();
    let callback = r.headers()["location"].to_str().unwrap().to_string();
    assert!(callback.starts_with("http://127.0.0.1:33418/callback?code="));

    // A callback from another sign-in is refused.
    let bad = c.post(format!("{d}/api/mcp-oauth/sign-in/complete"))
        .json(&json!({"server": "local-docs", "callback_url": callback.replace("state=", "state=zz")}))
        .send().await.unwrap();
    assert_eq!(bad.status(), 400);
    let bad: Value = bad.json().await.unwrap();
    assert_eq!(
        bad["detail"],
        "This address belongs to another sign-in. Start again."
    );

    let done: Value = c
        .post(format!("{d}/api/mcp-oauth/sign-in/complete"))
        .json(&json!({"server": "local-docs", "callback_url": callback}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(done["signed_in_at_ms"].as_i64().unwrap() > 0);

    // Check again: the token expired (1 s), so the daemon refreshes, then the MCP server accepts it.
    let st = sign_in_state(&c, &d, "local-docs").await;
    assert_eq!(st["sign_in"], "signed-in");
    assert!(mock.lock().refresh_grants >= 1, "expected a refresh grant");

    // Concurrent checks share one refresh: rotation never loses the sign-in.
    let checks = (0..6).map(|_| sign_in_state(&c, &d, "local-docs"));
    for st in futures_util::future::join_all(checks).await {
        assert_eq!(st["sign_in"], "signed-in");
    }
    assert_eq!(
        sign_in_state(&c, &d, "local-docs").await["sign_in"],
        "signed-in"
    );

    // No route returns a token: neither the configs, nor the sign-in list, nor a kv read.
    let tokens: Vec<String> = {
        let g = mock.lock();
        g.access.iter().chain(g.refresh.iter()).cloned().collect()
    };
    for path in [
        "/api/mcp-servers",
        "/api/mcp-oauth/servers",
        "/api/kv/mcp-oauth",
        "/api/settings",
    ] {
        let body = c
            .get(format!("{d}{path}"))
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        for t in &tokens {
            assert!(!body.contains(t.as_str()), "{path} leaked a token");
        }
    }
    let file = std::fs::read_to_string(dir.path().join("mcp-oauth.json")).unwrap();
    assert!(file.contains("local-docs"));

    // Sign out: tokens are revoked at the server and forgotten.
    c.post(format!("{d}/api/mcp-oauth/sign-out"))
        .json(&json!({"server": "local-docs"}))
        .send()
        .await
        .unwrap();
    assert!(!mock.lock().revoked.is_empty());
    assert_eq!(
        sign_in_state(&c, &d, "local-docs").await["sign_in"],
        "signed-out"
    );
    let file = std::fs::read_to_string(dir.path().join("mcp-oauth.json")).unwrap();
    assert!(!file.contains("\"local-docs\""));

    // Manual client registration: the configured client and its secret (Basic auth) are used.
    c.post(format!("{d}/api/mcp-servers"))
        .json(&json!({"name": "manual-docs", "transport": "http", "command_or_url": format!("{mock_base}/mcp"),
            "oauth": {"client_id": "manual-client", "client_secret": "manual-secret"}}))
        .send().await.unwrap();
    let cfgs: Value = c
        .get(format!("{d}/api/mcp-servers"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let manual = cfgs
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["name"] == "manual-docs")
        .unwrap();
    assert_eq!(manual["oauth"]["client_id"], "manual-client");
    assert!(manual["oauth"].get("client_secret").is_none());
    assert_eq!(manual["oauth"]["client_secret_saved"], true);

    let start: Value = c
        .post(format!("{d}/api/mcp-oauth/sign-in/start"))
        .json(&json!({"server": "manual-docs"}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let auth_url = start["authorization_url"].as_str().unwrap();
    assert!(auth_url.contains("client_id=manual-client"));
    let callback = c.get(auth_url).send().await.unwrap().headers()["location"]
        .to_str()
        .unwrap()
        .to_string();
    let done = c
        .post(format!("{d}/api/mcp-oauth/sign-in/complete"))
        .json(&json!({"server": "manual-docs", "callback_url": callback}))
        .send()
        .await
        .unwrap();
    assert_eq!(done.status(), 200);
    assert_eq!(
        sign_in_state(&c, &d, "manual-docs").await["sign_in"],
        "signed-in"
    );

    // A sign-in that waits for its code belongs to the address it was started for.
    let start: Value = c
        .post(format!("{d}/api/mcp-oauth/sign-in/start"))
        .json(&json!({"server": "manual-docs"}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let auth_url = start["authorization_url"].as_str().unwrap();
    let callback = c.get(auth_url).send().await.unwrap().headers()["location"]
        .to_str()
        .unwrap()
        .to_string();
    let mut moved = manual.clone();
    moved["command_or_url"] = json!("http://127.0.0.1:9/mcp");
    let saved = c
        .post(format!("{d}/api/mcp-servers"))
        .json(&moved)
        .send()
        .await
        .unwrap();
    assert_eq!(saved.status(), 200);
    let done = c
        .post(format!("{d}/api/mcp-oauth/sign-in/complete"))
        .json(&json!({"server": "manual-docs", "callback_url": callback}))
        .send()
        .await
        .unwrap();
    assert_ne!(done.status(), 200, "no sign-in waits after the move");

    // Removing the server signs out of it too.
    c.delete(format!("{d}/api/mcp-servers/manual-docs"))
        .send()
        .await
        .unwrap();
    let file = std::fs::read_to_string(dir.path().join("mcp-oauth.json")).unwrap();
    assert!(!file.contains("manual-docs"));
}
