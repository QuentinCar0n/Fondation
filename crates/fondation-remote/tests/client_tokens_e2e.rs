//! Client tokens of paired devices over a real listener (security gap A4): a pairing link is
//! redeemed once for a token of its own, the token admits the device with the link's scopes
//! (on loopback too), a revoked token gets 401, and pairing management stays on the Mac.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::AuthScope;
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio_tungstenite::tungstenite::{Message, client::IntoClientRequest};

/// API token of each test daemon, by address: a call with no header at all is the Mac app,
/// which sends it (SEC1).
static MAC_TOKENS: std::sync::Mutex<Vec<(SocketAddr, String)>> = std::sync::Mutex::new(Vec::new());

fn mac_token(addr: SocketAddr) -> String {
    let tokens = MAC_TOKENS.lock().unwrap();
    tokens.iter().find(|(a, _)| *a == addr).unwrap().1.clone()
}

async fn spawn() -> (SocketAddr, Arc<FondationRuntime>, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let rt = FondationRuntime::new(id, store, assets, reg, addr.port());
    // These tests are about tokens: links pair at once. The approval tests turn it back on.
    let mut settings = rt.store.get_settings().unwrap();
    settings.device_approval = fondation_protocol::DeviceApproval::Never;
    rt.store.save_settings(&settings, 0).unwrap();
    let token = fondation_remote::local_guard::ensure_token(rt.store.data_dir()).unwrap();
    MAC_TOKENS.lock().unwrap().push((addr, token));
    let app = build_router(Arc::clone(&rt)).into_make_service_with_connect_info::<SocketAddr>();
    tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    (addr, rt, dir)
}

/// One raw HTTP/1.1 request (Host exactly as given), answered as (status, JSON body).
async fn call(
    addr: SocketAddr,
    method: &str,
    path: &str,
    headers: &[(&str, &str)],
    body: Option<Value>,
) -> (u16, Value) {
    let mut s = TcpStream::connect(addr).await.unwrap();
    let mut req = format!("{method} {path} HTTP/1.1\r\n");
    let mut has_host = false;
    for (k, v) in headers {
        has_host |= k.eq_ignore_ascii_case("host");
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    if !has_host {
        req.push_str(&format!("Host: 127.0.0.1:{}\r\n", addr.port()));
    }
    if headers.is_empty() {
        req.push_str(&format!("Authorization: Bearer {}\r\n", mac_token(addr)));
    }
    let body = body.map(|b| b.to_string()).unwrap_or_default();
    if method != "GET" && method != "HEAD" {
        req.push_str(&format!(
            "Content-Type: application/json\r\nContent-Length: {}\r\n",
            body.len()
        ));
    }
    req.push_str("Connection: close\r\n\r\n");
    req.push_str(&body);
    s.write_all(req.as_bytes()).await.unwrap();
    let mut got = Vec::new();
    tokio::time::timeout(Duration::from_secs(10), s.read_to_end(&mut got))
        .await
        .expect("response in time")
        .unwrap();
    let text = String::from_utf8_lossy(&got).to_string();
    let code = text
        .split_whitespace()
        .nth(1)
        .and_then(|c| c.parse().ok())
        .unwrap_or(0);
    let body = text.split_once("\r\n\r\n").map(|x| x.1).unwrap_or("");
    (code, serde_json::from_str(body).unwrap_or(Value::Null))
}

/// A pairing link minted on the Mac (loopback, API token) and its one-time secret.
async fn link(addr: SocketAddr, scopes: &str, label: &str) -> String {
    let (c, v) = call(
        addr,
        "GET",
        &format!("/api/pair/scoped?scopes={scopes}&label={label}"),
        &[],
        None,
    )
    .await;
    assert_eq!(c, 200, "{v}");
    let uri = v["uri"].as_str().unwrap();
    uri.split_once("#secret=").unwrap().1.to_string()
}

async fn exchange(addr: SocketAddr, secret: &str, headers: &[(&str, &str)]) -> (u16, Value) {
    call(
        addr,
        "POST",
        "/api/pair/exchange",
        headers,
        Some(json!({ "secret": secret })),
    )
    .await
}

async fn pair(addr: SocketAddr, scopes: &str, label: &str) -> (String, String) {
    let secret = link(addr, scopes, label).await;
    let (c, v) = exchange(addr, &secret, &[]).await;
    assert_eq!(c, 200, "{v}");
    (
        v["token"].as_str().unwrap().to_string(),
        v["client_id"].as_str().unwrap().to_string(),
    )
}

fn bearer(token: &str) -> String {
    format!("Bearer {token}")
}

fn scope_names(v: &Value) -> Vec<String> {
    v.as_array()
        .unwrap()
        .iter()
        .map(|s| s.as_str().unwrap().to_string())
        .collect()
}

fn send_turn(thread: &str) -> Value {
    json!({
        "idempotency_key": format!("k_{}", uuid::Uuid::new_v4().simple()),
        "command": {
            "type": "send_turn", "thread_id": thread, "run_id": format!("run_{}", uuid::Uuid::new_v4().simple()),
            "text": "hello", "attachments": [], "model_id": null, "provider_instance_id": null,
            "runtime_mode": null, "interaction_mode": null
        }
    })
}

async fn create_thread(addr: SocketAddr, project_dir: &std::path::Path) -> String {
    let dispatch = |command: Value| async move {
        let (c, v) = call(
            addr,
            "POST",
            "/api/dispatch",
            &[],
            Some(json!({ "idempotency_key": format!("k_{}", uuid::Uuid::new_v4().simple()), "command": command })),
        )
        .await;
        assert_eq!(c, 200, "{v}");
    };
    dispatch(json!({ "type": "create_project", "project_id": "prj_t", "name": "t", "root_path": project_dir.display().to_string() })).await;
    dispatch(json!({
        "type": "create_thread", "thread_id": "thr_t", "project_id": "prj_t", "title": "T",
        "provider_instance_id": "replay", "model_id": null, "runtime_mode": "auto", "interaction_mode": "default",
        "use_worktree": false, "base_branch": null, "parent_thread_id": null, "link_origin": null, "is_side_chat": false
    }))
    .await;
    "thr_t".into()
}

#[tokio::test]
async fn exchange_redeems_a_link_once() {
    let (addr, rt, dir) = spawn().await;
    let secret = link(addr, "read-only", "e2e-readonly").await;
    // A remote peer (`tailscale serve`: loopback with the tailnet name) needs no API token here.
    let ts = [("Host", "mac.tail1234.ts.net")];
    let (c, v) = exchange(addr, &secret, &ts).await;
    assert_eq!(c, 200, "{v}");
    let token = v["token"].as_str().unwrap();
    assert!(token.starts_with("fct_") && token.len() == 68, "{token}");
    assert_eq!(v["label"], "e2e-readonly");
    let scopes = scope_names(&v["scopes"]);
    assert!(
        scopes.contains(&"orchestration:read".to_string()),
        "{scopes:?}"
    );
    assert!(!scopes.contains(&"orchestration:operate".to_string()));
    // The store keeps the hash, never the token.
    let file = std::fs::read_to_string(dir.path().join("client-tokens.json")).unwrap();
    assert!(!file.contains(token));
    assert!(file.contains("e2e-readonly"));

    // Used once: the same link is refused.
    let (c, v) = exchange(addr, &secret, &ts).await;
    assert_eq!(c, 401, "{v}");
    assert!(v["error"].as_str().unwrap().contains("already used"));
    // Unknown and expired tickets too.
    let (c, _) = exchange(addr, "tkt_00000000000000000000000000000000", &[]).await;
    assert_eq!(c, 401);
    let expired = rt
        .tickets
        .mint_expiring_at("old".into(), AuthScope::ALL.to_vec(), 1);
    let (c, _) = exchange(addr, &expired, &[]).await;
    assert_eq!(c, 401);
}

#[tokio::test]
async fn client_token_admits_remote_peers_and_revoked_gets_401() {
    let (addr, _rt, _dir) = spawn().await;
    let (token, id) = pair(addr, "all", "phone").await;
    let auth = bearer(&token);
    let ts = ("Host", "mac.tail1234.ts.net");
    let (c, _) = call(addr, "GET", "/api/shell", &[ts], None).await;
    assert_eq!(c, 401, "a remote peer without a token is refused");
    let (c, v) = call(
        addr,
        "GET",
        "/api/shell",
        &[ts, ("Authorization", &auth)],
        None,
    )
    .await;
    assert_eq!(c, 200, "{v}");
    let (c, _) = call(
        addr,
        "GET",
        "/api/shell",
        &[ts, ("Authorization", "Bearer fct_unknown")],
        None,
    )
    .await;
    assert_eq!(c, 401);

    // The Mac lists and revokes it (loopback, no token).
    let (c, v) = call(addr, "GET", "/api/pair/clients", &[], None).await;
    assert_eq!(c, 200);
    let rows = v["clients"].as_array().unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["label"], "phone");
    assert!(rows[0].get("token_sha256").is_none(), "no hash in the list");
    let (c, _) = call(
        addr,
        "DELETE",
        &format!("/api/pair/clients/{id}"),
        &[],
        None,
    )
    .await;
    assert_eq!(c, 200);
    // Refused everywhere now, loopback included, with a code the app can tell apart.
    for host in [
        "mac.tail1234.ts.net".to_string(),
        format!("127.0.0.1:{}", addr.port()),
    ] {
        let (c, v) = call(
            addr,
            "GET",
            "/api/shell",
            &[("Host", &host), ("Authorization", &auth)],
            None,
        )
        .await;
        assert_eq!(c, 401, "{host}");
        assert_eq!(v["code"], "client_revoked");
    }
    let (c, _) = call(
        addr,
        "DELETE",
        &format!("/api/pair/clients/{id}"),
        &[],
        None,
    )
    .await;
    assert_eq!(c, 404);
}

#[tokio::test]
async fn read_only_token_narrows_loopback_requests() {
    let (addr, _rt, dir) = spawn().await;
    let project = dir.path().join("proj");
    std::fs::create_dir_all(&project).unwrap();
    let thread = create_thread(addr, &project).await;
    let (token, _) = pair(addr, "read-only", "ro").await;
    let auth = bearer(&token);
    let h = [("Authorization", auth.as_str())];

    let (c, v) = call(addr, "GET", "/api/connection/scopes", &h, None).await;
    assert_eq!(c, 200);
    let scopes = scope_names(&v["scopes"]);
    assert!(
        scopes.contains(&"orchestration:read".to_string()),
        "{scopes:?}"
    );
    assert!(!scopes.contains(&"orchestration:operate".to_string()));
    // Without the token, loopback keeps its full grant.
    let (_, v) = call(addr, "GET", "/api/connection/scopes", &[], None).await;
    assert_eq!(scope_names(&v["scopes"]).len(), AuthScope::ALL.len());

    // Reading works.
    let (c, _) = call(addr, "GET", "/api/shell", &h, None).await;
    assert_eq!(c, 200);
    let (c, v) = call(addr, "GET", &format!("/api/threads/{thread}"), &h, None).await;
    assert_eq!(c, 200, "{v}");
    // Writing does not: a message, a thread change, a terminal, settings.
    let (c, v) = call(addr, "POST", "/api/dispatch", &h, Some(send_turn(&thread))).await;
    assert_eq!(c, 403, "{v}");
    let archive = json!({ "idempotency_key": "k_arch", "command": { "type": "archive_thread", "thread_id": thread, "archived": true } });
    let (c, _) = call(addr, "POST", "/api/dispatch", &h, Some(archive)).await;
    assert_eq!(c, 403);
    let (c, _) = call(addr, "POST", "/api/terminals", &h, Some(json!({}))).await;
    assert_eq!(c, 403);
    let (c, _) = call(addr, "PUT", "/api/settings", &h, Some(json!({}))).await;
    assert_eq!(c, 403);
    let (c, _) = call(
        addr,
        "POST",
        "/api/something-not-mapped",
        &h,
        Some(json!({})),
    )
    .await;
    assert_eq!(c, 403, "unknown writes are closed to scoped clients");
    // The same send from the Mac itself goes through.
    let (c, v) = call(addr, "POST", "/api/dispatch", &[], Some(send_turn(&thread))).await;
    assert_eq!(c, 200, "{v}");
}

#[tokio::test]
async fn management_refuses_client_tokens() {
    let (addr, _rt, _dir) = spawn().await;
    let (token, id) = pair(addr, "all", "full").await;
    let auth = bearer(&token);
    let h = [("Authorization", auth.as_str())];
    for path in [
        "/api/pair/clients",
        "/api/pair/scoped?scopes=all",
        "/api/pair",
    ] {
        let (c, _) = call(addr, "GET", path, &h, None).await;
        assert_eq!(c, 403, "{path}");
    }
    let (c, _) = call(addr, "DELETE", &format!("/api/pair/clients/{id}"), &h, None).await;
    assert_eq!(c, 403);
    // A full client still reaches the admin surfaces.
    let (c, _) = call(addr, "GET", "/api/shell", &h, None).await;
    assert_eq!(c, 200);
}

async fn next_frame<S>(ws: &mut S, frame: &str) -> Value
where
    S: StreamExt<Item = Result<Message, tokio_tungstenite::tungstenite::Error>> + Unpin,
{
    loop {
        let msg = tokio::time::timeout(Duration::from_secs(10), ws.next())
            .await
            .expect("frame in time")
            .expect("socket open")
            .expect("frame");
        if let Message::Text(t) = msg {
            let v: Value = serde_json::from_str(&t).unwrap();
            if v["payload"]["frame"] == frame {
                return v;
            }
        }
    }
}

#[tokio::test]
async fn websocket_keeps_the_client_grant_and_closes_on_revoke() {
    let (addr, _rt, dir) = spawn().await;
    let project = dir.path().join("proj");
    std::fs::create_dir_all(&project).unwrap();
    let thread = create_thread(addr, &project).await;
    let (token, id) = pair(addr, "read-only", "ro-ws").await;
    let mut req = format!("ws://127.0.0.1:{}/ws-json", addr.port())
        .into_client_request()
        .unwrap();
    req.headers_mut()
        .insert("Authorization", bearer(&token).parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();

    let hello = json!({ "protocol_version": 2, "request_id": 1, "payload": { "frame": "hello", "client_name": "test", "protocol_version": 2, "resume_seq": null } });
    ws.send(Message::Text(hello.to_string().into()))
        .await
        .unwrap();
    let welcome = next_frame(&mut ws, "welcome").await;
    let granted = scope_names(&welcome["payload"]["granted_scopes"]);
    assert!(
        granted.contains(&"orchestration-read".to_string()),
        "{granted:?}"
    );
    assert!(
        !granted.contains(&"orchestration-operate".to_string()),
        "{granted:?}"
    );

    let dispatch = json!({ "protocol_version": 2, "request_id": 2, "payload": { "frame": "dispatch", "envelope": send_turn(&thread) } });
    ws.send(Message::Text(dispatch.to_string().into()))
        .await
        .unwrap();
    let err = next_frame(&mut ws, "error").await;
    assert_eq!(err["payload"]["code"], "forbidden");
    let open = json!({ "protocol_version": 2, "request_id": 3, "payload": { "frame": "terminal_open", "terminal_id": "t1", "cwd": "/", "cols": 80, "rows": 24 } });
    ws.send(Message::Text(open.to_string().into()))
        .await
        .unwrap();
    let err = next_frame(&mut ws, "error").await;
    assert_eq!(err["payload"]["code"], "forbidden");

    // Revoked on the Mac: the socket closes.
    let (c, _) = call(
        addr,
        "DELETE",
        &format!("/api/pair/clients/{id}"),
        &[],
        None,
    )
    .await;
    assert_eq!(c, 200);
    let closed = tokio::time::timeout(Duration::from_secs(10), async {
        while let Some(m) = ws.next().await {
            match m {
                Ok(Message::Close(f)) => return f.map(|f| u16::from(f.code)),
                Ok(_) => continue,
                Err(_) => return None,
            }
        }
        None
    })
    .await
    .expect("closed in time");
    assert_eq!(closed, Some(1008));
}

async fn client_socket(
    addr: SocketAddr,
    token: &str,
) -> tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>> {
    let mut req = format!("ws://127.0.0.1:{}/ws-json", addr.port())
        .into_client_request()
        .unwrap();
    req.headers_mut()
        .insert("Authorization", bearer(token).parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let hello = json!({ "protocol_version": 2, "request_id": 1, "payload": { "frame": "hello", "client_name": "test", "protocol_version": 2, "resume_seq": null } });
    ws.send(Message::Text(hello.to_string().into()))
        .await
        .unwrap();
    next_frame(&mut ws, "welcome").await;
    ws
}

#[tokio::test]
async fn command_output_reaches_only_sockets_granted_terminal_read() {
    let (addr, rt, _dir) = spawn().await;
    let (full, _) = pair(addr, "all", "full-ws").await;
    // "threads" grants no terminal:read ("read-only" does).
    let (threads, _) = pair(addr, "threads", "threads-ws").await;
    let mut full_ws = client_socket(addr, &full).await;
    let mut threads_ws = client_socket(addr, &threads).await;

    rt.output_hub.push("cmd_1", b"secret output");
    let chunk = next_frame(&mut full_ws, "command_output_chunk").await;
    assert_eq!(chunk["payload"]["command_id"], "cmd_1");

    // That socket answers a later request without having seen the chunk.
    let open = json!({ "protocol_version": 2, "request_id": 2, "payload": { "frame": "terminal_open", "terminal_id": "t1", "cwd": "/", "cols": 80, "rows": 24 } });
    threads_ws
        .send(Message::Text(open.to_string().into()))
        .await
        .unwrap();
    loop {
        let msg = tokio::time::timeout(Duration::from_secs(10), threads_ws.next())
            .await
            .expect("frame in time")
            .expect("socket open")
            .expect("frame");
        let Message::Text(t) = msg else { continue };
        let v: Value = serde_json::from_str(&t).unwrap();
        assert_ne!(v["payload"]["frame"], "command_output_chunk", "{v}");
        if v["payload"]["frame"] == "error" {
            break;
        }
    }
}

async fn exchange_waiting(addr: SocketAddr, secret: &str, request_id: &str) -> (u16, Value) {
    call(
        addr,
        "POST",
        "/api/pair/exchange",
        &[],
        Some(json!({ "secret": secret, "request_id": request_id })),
    )
    .await
}

#[tokio::test]
async fn exchange_waits_for_approval_when_required() {
    let (addr, rt, dir) = spawn().await;
    let mut settings = rt.store.get_settings().unwrap();
    settings.device_approval = fondation_protocol::DeviceApproval::Always;
    rt.store.save_settings(&settings, 0).unwrap();
    let api_token = std::fs::read_to_string(dir.path().join("api-token")).unwrap();
    let auth = bearer(api_token.trim());
    let mac = [("Authorization", auth.as_str())];

    // Pending: the ticket is kept, a device request carries the code the device shows.
    let secret = link(addr, "all", "phone").await;
    let (c, v) = exchange(addr, &secret, &[]).await;
    assert_eq!(c, 202, "{v}");
    let id = v["request_id"].as_str().unwrap().to_string();
    assert_eq!(v["verification_code"].as_str().unwrap().len(), 6, "{v}");
    let (c, v) = exchange_waiting(addr, &secret, &id).await;
    assert_eq!(c, 202, "{v}");
    // The request only releases the ticket it was filed for.
    let other = link(addr, "all", "other").await;
    let (c, _) = exchange_waiting(addr, &other, &id).await;
    assert_eq!(c, 202, "a new request, not this one");

    let path = format!("/api/pair/requests/{id}/approve");
    let (c, v) = call(addr, "POST", &path, &mac, None).await;
    assert_eq!(c, 200, "{v}");
    let (c, v) = exchange_waiting(addr, &secret, &id).await;
    assert_eq!(c, 200, "{v}");
    assert!(v["token"].as_str().unwrap().starts_with("fct_"));
    // Redeemed once.
    let (c, _) = exchange_waiting(addr, &secret, &id).await;
    assert_eq!(c, 401);

    // Denied on the Mac: 403 and no token.
    let secret = link(addr, "all", "denied").await;
    let (_, v) = exchange(addr, &secret, &[]).await;
    let id = v["request_id"].as_str().unwrap().to_string();
    let path = format!("/api/pair/requests/{id}/deny");
    let (c, _) = call(addr, "POST", &path, &mac, None).await;
    assert_eq!(c, 200);
    let (c, v) = exchange_waiting(addr, &secret, &id).await;
    assert_eq!(c, 403, "{v}");
}

#[tokio::test]
async fn approval_defaults_to_always() {
    assert_eq!(
        fondation_protocol::ServerSettings::default().device_approval,
        fondation_protocol::DeviceApproval::Always
    );
    let old: fondation_protocol::ServerSettings =
        serde_json::from_value(json!({ "require_device_approval": false })).unwrap();
    assert_eq!(
        old.device_approval,
        fondation_protocol::DeviceApproval::Always
    );
    let unknown: fondation_protocol::ServerSettings =
        serde_json::from_value(json!({ "device_approval": "someday" })).unwrap();
    assert_eq!(
        unknown.device_approval,
        fondation_protocol::DeviceApproval::Always
    );
}

#[tokio::test]
async fn outside_local_network_pairs_loopback_at_once_and_holds_tailnet() {
    let (addr, rt, _dir) = spawn().await;
    let mut settings = rt.store.get_settings().unwrap();
    settings.device_approval = fondation_protocol::DeviceApproval::OutsideLocalNetwork;
    rt.store.save_settings(&settings, 0).unwrap();

    // Same machine: no approval.
    let secret = link(addr, "all", "local").await;
    let (c, v) = exchange(addr, &secret, &[]).await;
    assert_eq!(c, 200, "{v}");
    assert!(v["token"].as_str().is_some(), "{v}");

    // Through `tailscale serve` (loopback peer, tailnet Host): waits for the Mac.
    let secret = link(addr, "all", "tailnet").await;
    let (c, v) = exchange(addr, &secret, &[("Host", "mac.tail1234.ts.net")]).await;
    assert_eq!(c, 202, "{v}");
    assert_eq!(v["status"], "pending", "{v}");

    // Behind a proxy: waits too.
    let secret = link(addr, "all", "proxied").await;
    let (c, v) = exchange(addr, &secret, &[("X-Forwarded-For", "203.0.113.9")]).await;
    assert_eq!(c, 202, "{v}");
}

/// `GET /api/threads/overview` follows the rule of `/api/shell`: any admitted client reads it,
/// nobody else does, and nothing can be written there.
#[tokio::test]
async fn the_threads_overview_is_read_only_and_needs_a_token() {
    let (addr, _rt, dir) = spawn().await;
    let thread = create_thread(addr, dir.path()).await;
    let ts = ("Host", "mac.tail1234.ts.net");
    let path = "/api/threads/overview?limit=5";
    let (c, _) = call(addr, "GET", path, &[ts], None).await;
    assert_eq!(c, 401, "a remote peer without a token is refused");

    let (token, _) = pair(addr, "read-only", "tablet").await;
    let auth = bearer(&token);
    let headers = [ts, ("Authorization", auth.as_str())];
    let (c, v) = call(addr, "GET", path, &headers, None).await;
    assert_eq!(c, 200, "{v}");
    assert_eq!(v["counts"]["total"], 1);
    let t = &v["threads"][0];
    assert_eq!(t["thread_id"], thread);
    assert_eq!(t["title"], "T");
    assert_eq!(t["project_name"], "t");
    assert_eq!(t["status"], "idle");
    assert_eq!(t["waiting_for"], "none");
    assert_eq!(t["needs_attention"], false);
    let root = dir.path().display().to_string();
    assert!(!v.to_string().contains(&root), "no folder path: {v}");

    let (c, _) = call(addr, "POST", path, &[], Some(json!({}))).await;
    assert_eq!(c, 405);
}
