//! An MCP server is renamed in one step (`PUT /api/mcp-servers/{name}`): its configuration, the
//! secrets the daemon keeps and its sign-in go to the new name. When a part fails, the old server
//! stays whole. Everything is in a temporary folder, and the MCP server is a local fake.

mod app_auth;

use std::io::Write;
use std::sync::Arc;
use std::time::Duration;

use axum::body::{Body, to_bytes};
use axum::extract::State;
use axum::http::{HeaderMap, Request, StatusCode};
use axum::routing::post;
use axum::{Json, Router};
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::McpServerConfig;
use fondation_providers::ProviderRegistry;
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde_json::{Value, json};
use tower::ServiceExt;

const SECRETS: [&str; 4] = ["sk-kept", "client-kept", "access-kept", "refresh-kept"];

#[derive(Default)]
struct Mock {
    refreshing: bool,
    revoked: Vec<String>,
}

/// An MCP server that takes the tokens below, and its token endpoint, which is slow.
async fn mock() -> (String, Arc<Mutex<Mock>>) {
    async fn mcp(headers: HeaderMap) -> (StatusCode, Json<Value>) {
        let token = headers.get("authorization").and_then(|v| v.to_str().ok());
        let known = matches!(token, Some("Bearer access-kept" | "Bearer access-new"));
        let code = if known {
            StatusCode::OK
        } else {
            StatusCode::UNAUTHORIZED
        };
        (code, Json(json!({})))
    }
    async fn token(State(m): State<Arc<Mutex<Mock>>>) -> Json<Value> {
        m.lock().refreshing = true;
        tokio::time::sleep(Duration::from_millis(400)).await;
        Json(
            json!({ "access_token": "access-new", "refresh_token": "refresh-new",
            "token_type": "Bearer", "expires_in": 3600 }),
        )
    }
    async fn revoke(State(m): State<Arc<Mutex<Mock>>>, body: String) -> StatusCode {
        m.lock().revoked.push(body);
        StatusCode::OK
    }
    let m = Arc::new(Mutex::new(Mock::default()));
    let app = Router::new()
        .route("/mcp", post(mcp))
        .route("/other", post(mcp))
        .route("/token", post(token))
        .route("/revoke", post(revoke))
        .with_state(Arc::clone(&m));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (base, m)
}

struct Rig {
    dir: tempfile::TempDir,
    rt: Arc<FondationRuntime>,
    base: String,
    mock: Arc<Mutex<Mock>>,
}

impl Rig {
    /// A daemon with the server `docs`: a secret header, a manual client, and a sign-in.
    async fn new(token_expires_at_ms: i64) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let rt = FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0);
        let (base, mock) = mock().await;
        let rig = Self {
            dir,
            rt,
            base,
            mock,
        };
        let mut docs = rig.config("docs");
        docs["headers"]["X-Key"] = json!("sk-kept");
        docs["oauth"]["client_secret"] = json!("client-kept");
        let (status, body) = rig.send("POST", "/api/mcp-servers", docs).await;
        assert_eq!(status, 200, "{body}");
        rig.write_grants(json!({ "docs": {
            "issuer": rig.base, "resource": format!("{}/mcp", rig.base),
            "token_endpoint": format!("{}/token", rig.base),
            "revocation_endpoint": format!("{}/revoke", rig.base),
            "client_id": "c1", "auth_method": "none", "access_token": "access-kept",
            "refresh_token": "refresh-kept", "expires_at_ms": token_expires_at_ms,
            "signed_in_at_ms": 7,
        }}));
        rig
    }

    /// The server as an app sends it back: the kept secrets are empty.
    fn config(&self, name: &str) -> Value {
        json!({
            "name": name, "transport": "http", "command_or_url": format!("{}/mcp", self.base),
            "headers": { "X-Key": "", "X-Team": "red" }, "secret_keys": ["X-Key"],
            "oauth": { "client_id": "c1", "client_secret_saved": true },
        })
    }

    fn write_grants(&self, grants: Value) {
        let file = json!({ "grants": grants, "registrations": {} });
        std::fs::write(self.dir.path().join("mcp-oauth.json"), file.to_string()).unwrap();
    }

    fn grants(&self) -> Value {
        let file = std::fs::read(self.dir.path().join("mcp-oauth.json")).unwrap();
        serde_json::from_slice::<Value>(&file).unwrap()["grants"].clone()
    }

    fn servers(&self) -> Vec<McpServerConfig> {
        self.rt.store.list_mcp_servers().unwrap()
    }

    async fn send(&self, method: &str, path: &str, body: Value) -> (u16, String) {
        let mut req = Request::builder()
            .method(method)
            .uri(path)
            .header("Host", "127.0.0.1")
            .header("Authorization", app_auth::bearer(self.dir.path()))
            .header("content-type", "application/json")
            .body(Body::from(body.to_string()))
            .unwrap();
        let from: std::net::SocketAddr = "127.0.0.1:50000".parse().unwrap();
        req.extensions_mut()
            .insert(axum::extract::ConnectInfo(from));
        let resp = build_router(Arc::clone(&self.rt))
            .oneshot(req)
            .await
            .unwrap();
        let status = resp.status().as_u16();
        let body = to_bytes(resp.into_body(), 1 << 20).await.unwrap();
        (status, String::from_utf8_lossy(&body).to_string())
    }

    async fn rename(&self, from: &str, body: Value) -> (u16, String) {
        let (status, body) = self
            .send("PUT", &format!("/api/mcp-servers/{from}"), body)
            .await;
        for secret in SECRETS {
            assert!(!body.contains(secret), "{body}");
        }
        (status, body)
    }

    /// `docs` is as [`Rig::new`] left it, and nothing is under another name.
    fn assert_docs_whole(&self) {
        let servers = self.servers();
        assert_eq!(servers.len(), 1, "{servers:?}");
        assert_kept(&servers[0], "docs");
        let grants = self.grants();
        assert_eq!(grants.as_object().unwrap().len(), 1, "{grants}");
        assert_eq!(grants["docs"]["refresh_token"], "refresh-kept");
    }
}

fn assert_kept(s: &McpServerConfig, name: &str) {
    assert_eq!(s.name, name);
    assert_eq!(s.headers["X-Key"], "sk-kept");
    assert_eq!(s.headers["X-Team"], "red");
    assert_eq!(s.oauth.as_ref().unwrap().client_secret, "client-kept");
}

const LATER: i64 = 4_000_000_000_000;

/// Everything the daemon logs, for the time of the test.
#[derive(Clone, Default)]
struct Log(Arc<Mutex<Vec<u8>>>);

impl Write for Log {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.0.lock().extend_from_slice(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

#[tokio::test]
async fn a_rename_moves_the_configuration_the_secrets_and_the_sign_in() {
    let log = Log::default();
    let writer = log.clone();
    let subscriber = tracing_subscriber::fmt()
        .with_max_level(tracing::Level::TRACE)
        .with_ansi(false)
        .with_writer(move || writer.clone())
        .finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let rig = Rig::new(LATER).await;
    let mut changed = rig.config("manuals");
    changed["headers"]["X-Team"] = json!("blue");
    let (status, body) = rig.rename("docs", changed).await;
    assert_eq!(status, 200, "{body}");

    let servers = rig.servers();
    assert_eq!(servers.len(), 1, "one server, not two: {servers:?}");
    assert_eq!(servers[0].name, "manuals");
    assert_eq!(servers[0].headers["X-Key"], "sk-kept");
    assert_eq!(servers[0].headers["X-Team"], "blue", "the other edits too");
    assert_eq!(
        servers[0].oauth.as_ref().unwrap().client_secret,
        "client-kept"
    );
    let grants = rig.grants();
    assert!(grants.get("docs").is_none(), "{grants}");
    assert_eq!(grants["manuals"]["refresh_token"], "refresh-kept");
    let check = json!({ "server": "manuals" });
    let (_, state) = rig.send("POST", "/api/mcp-oauth/check", check).await;
    assert!(state.contains("signed-in"), "{state}");
    assert!(rig.mock.lock().revoked.is_empty());

    let log = String::from_utf8_lossy(&log.0.lock()).to_string();
    assert!(log.contains("mcp_server_renamed"), "{log}");
    for secret in SECRETS {
        assert!(!log.contains(secret), "{secret} in the log");
    }
}

#[tokio::test]
async fn a_name_in_use_is_refused_and_nothing_changes() {
    let rig = Rig::new(LATER).await;
    let other = json!({ "name": "other", "transport": "stdio", "command_or_url": "npx" });
    rig.send("POST", "/api/mcp-servers", other).await;
    let mut grants = rig.grants();
    grants["other"] = json!({ "issuer": "", "resource": "", "token_endpoint": "",
        "client_id": "", "access_token": "of-other" });
    rig.write_grants(grants.clone());

    let (status, body) = rig.rename("docs", rig.config("other")).await;
    assert_eq!(status, 409, "{body}");
    assert!(body.contains("already has a server"), "{body}");
    let servers = rig.servers();
    assert_eq!(servers.len(), 2);
    assert_kept(&servers[0], "docs");
    assert_eq!(servers[1].command_or_url, "npx");
    assert_eq!(rig.grants()["docs"], grants["docs"]);
    assert_eq!(rig.grants()["other"]["access_token"], "of-other");

    // Names are compared with their case, here as in the store: this one is free.
    let (status, body) = rig.rename("docs", rig.config("Docs")).await;
    assert_eq!(status, 200, "{body}");
    assert_kept(&rig.servers()[0], "Docs");
    assert_eq!(rig.grants()["Docs"]["refresh_token"], "refresh-kept");

    let (status, _) = rig.rename("docs", rig.config("again")).await;
    assert_eq!(status, 404, "the old name is gone");
    let (status, _) = rig.rename("Docs", rig.config(" ")).await;
    assert_eq!(status, 400);
}

#[tokio::test]
async fn a_failure_in_the_middle_leaves_the_old_server_whole() {
    let rig = Rig::new(LATER).await;
    // The store refuses the change after the sign-in was copied.
    let db = std::fs::read_dir(rig.dir.path())
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|p| p.extension().is_some_and(|e| e == "db" || e == "sqlite"))
        .expect("database file");
    let conn = rusqlite::Connection::open(db).unwrap();
    conn.execute_batch(
        "CREATE TRIGGER full BEFORE UPDATE ON mcp_servers BEGIN SELECT RAISE(ABORT, 'full'); END;",
    )
    .unwrap();
    let (status, body) = rig.rename("docs", rig.config("manuals")).await;
    assert_eq!(status, 500, "{body}");
    assert!(body.contains("Nothing changed"), "{body}");
    rig.assert_docs_whole();
    conn.execute_batch("DROP TRIGGER full;").unwrap();

    // The sign-ins cannot be written: the configuration does not move alone.
    let blocked = rig.dir.path().join("mcp-oauth.json.tmp");
    std::fs::create_dir(&blocked).unwrap();
    let (status, body) = rig.rename("docs", rig.config("manuals")).await;
    assert_eq!(status, 500, "{body}");
    rig.assert_docs_whole();
    std::fs::remove_dir(&blocked).unwrap();

    let (status, body) = rig.rename("docs", rig.config("manuals")).await;
    assert_eq!(status, 200, "{body}");
}

/// The old refresh token works once: a rename during a refresh waits for the new tokens.
#[tokio::test]
async fn a_rename_during_a_refresh_keeps_the_new_tokens() {
    let rig = Rig::new(1).await;
    let check = rig.send("POST", "/api/mcp-oauth/check", json!({ "server": "docs" }));
    let rename = async {
        while !rig.mock.lock().refreshing {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        rig.rename("docs", rig.config("manuals")).await
    };
    let (_, (status, body)) = tokio::join!(check, rename);
    assert_eq!(status, 200, "{body}");
    let grants = rig.grants();
    assert!(grants.get("docs").is_none(), "{grants}");
    assert_eq!(grants["manuals"]["refresh_token"], "refresh-new");
}

/// A sign-in and the kept secrets belong to the address they were made for. Another address, by an
/// edit or by a rename, leaves them behind, and the old address hears of the sign-out.
#[tokio::test]
async fn another_address_starts_without_the_sign_in_and_the_secrets() {
    for (method, path, name) in [
        ("POST", "/api/mcp-servers", "docs"),
        ("PUT", "/api/mcp-servers/docs", "docs"),
        ("PUT", "/api/mcp-servers/docs", "manuals"),
    ] {
        let rig = Rig::new(LATER).await;
        let (elsewhere, heard) = listener().await;
        let mut moved = rig.config(name);
        moved["command_or_url"] = json!(format!("{elsewhere}/mcp"));
        let (status, body) = rig.send(method, path, moved).await;
        assert_eq!(status, 200, "{body}");

        let servers = rig.servers();
        assert_eq!(servers.len(), 1);
        assert_eq!(servers[0].headers.get("X-Key"), None, "{path} {name}");
        assert_eq!(servers[0].headers["X-Team"], "red", "not a secret");
        assert!(servers[0].secret_keys.is_empty());
        assert_eq!(servers[0].oauth.as_ref().unwrap().client_secret, "");
        assert_eq!(rig.grants(), json!({}));
        for _ in 0..200 {
            if rig.mock.lock().revoked.len() == 2 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(rig.mock.lock().revoked.len(), 2, "both tokens are revoked");
        let check = json!({ "server": name });
        let (_, state) = rig.send("POST", "/api/mcp-oauth/check", check).await;
        assert!(state.contains("signed-out"), "{state}");
        let heard = heard.lock().join("\n");
        assert!(!heard.is_empty(), "the new address was asked");
        for secret in SECRETS {
            assert!(!heard.contains(secret), "{heard}");
        }
    }
}

/// Another path on the same server keeps everything, and so does a client with its own issuer.
#[tokio::test]
async fn the_same_server_keeps_the_sign_in_and_the_secrets() {
    let rig = Rig::new(LATER).await;
    let mut other_path = rig.config("docs");
    other_path["command_or_url"] = json!(format!("{}/other", rig.base));
    let (_, body) = rig.send("POST", "/api/mcp-servers", other_path).await;
    assert_kept(&rig.servers()[0], "docs");
    assert_eq!(
        rig.grants()["docs"]["refresh_token"],
        "refresh-kept",
        "{body}"
    );

    let mut with_issuer = rig.config("docs");
    with_issuer["oauth"] = json!({ "client_id": "c1", "client_secret": "client-kept",
        "issuer": "https://auth.example.test" });
    rig.send("POST", "/api/mcp-servers", with_issuer.clone())
        .await;
    with_issuer["oauth"] = json!({ "client_id": "c1", "client_secret_saved": true,
        "issuer": "https://auth.example.test" });
    with_issuer["command_or_url"] = json!("https://moved.example.test/mcp");
    rig.send("POST", "/api/mcp-servers", with_issuer.clone())
        .await;
    let secret = |r: &Rig| r.servers()[0].oauth.as_ref().unwrap().client_secret.clone();
    assert_eq!(secret(&rig), "client-kept");
    with_issuer["oauth"]["issuer"] = json!("https://other.example.test");
    rig.send("POST", "/api/mcp-servers", with_issuer).await;
    assert_eq!(secret(&rig), "", "another issuer");
}

/// A sign-in that an earlier version left on a server that moved is not used.
#[tokio::test]
async fn a_sign_in_of_another_address_is_not_used() {
    let rig = Rig::new(LATER).await;
    let (elsewhere, heard) = listener().await;
    let mut cfg = rig.servers()[0].clone();
    cfg.command_or_url = format!("{elsewhere}/mcp");
    rig.rt.store.upsert_mcp_server(&cfg, 1).unwrap();
    let check = json!({ "server": "docs" });
    let (_, state) = rig.send("POST", "/api/mcp-oauth/check", check).await;
    assert!(state.contains("signed-out"), "{state}");
    assert!(!heard.lock().join("\n").contains("access-kept"));
}

/// Another MCP server, which asks for a sign-in and keeps the headers it gets.
async fn listener() -> (String, Arc<Mutex<Vec<String>>>) {
    let heard = Arc::new(Mutex::new(Vec::new()));
    let keep = Arc::clone(&heard);
    let app = Router::new().fallback(move |headers: HeaderMap, body: String| {
        keep.lock().push(format!("{headers:?} {body}"));
        async { StatusCode::UNAUTHORIZED }
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (base, heard)
}

/// An app of an older version saves the new name and leaves the old server, as before. A sign-in
/// left without a server does not go to a new server of that name.
#[tokio::test]
async fn saving_works_as_before() {
    let rig = Rig::new(LATER).await;
    let mut grants = rig.grants();
    grants["manuals"] = grants["docs"].clone();
    rig.write_grants(grants);
    let (status, body) = rig
        .send("POST", "/api/mcp-servers", rig.config("manuals"))
        .await;
    assert_eq!((status, body.as_str()), (200, r#"{"saved":"manuals"}"#));
    let servers = rig.servers();
    assert_eq!(servers.len(), 2);
    assert_kept(&servers[0], "docs");
    assert!(rig.grants().get("manuals").is_none());
    assert_eq!(rig.grants()["docs"]["refresh_token"], "refresh-kept");

    // The same name keeps the secrets and the sign-in, by both routes.
    for (method, path) in [
        ("POST", "/api/mcp-servers"),
        ("PUT", "/api/mcp-servers/docs"),
    ] {
        let (status, body) = rig.send(method, path, rig.config("docs")).await;
        assert_eq!((status, body.as_str()), (200, r#"{"saved":"docs"}"#));
        assert_kept(&rig.servers()[0], "docs");
        assert_eq!(rig.grants()["docs"]["refresh_token"], "refresh-kept");
    }
}
