//! Links between machines on the real router:
//! three daemons A, B, C. A links to B and C, reads B's links through its own link, asks B to
//! link back to A and to C, then asks B to forget C. Every call between daemons carries the
//! token of the link (SEC1): a pairing link approved on the other machine, or the credential a
//! link-back hands over.

mod app_auth;

use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::net::TcpListener;

/// Pending pairing requests live in one map per process, which each daemon prunes against its
/// own tickets: daemons of two tests pairing at once would drop each other's requests. The
/// tests of this file run one at a time.
static SERIAL: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

struct Daemon {
    base: String,
    env_id: String,
    pubkey: String,
    /// This Mac's app: sends the daemon's API token (SEC1).
    http: reqwest::Client,
    _dir: tempfile::TempDir,
}

async fn daemon() -> Daemon {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let env_id = rt.identity.environment_id.clone();
    let pubkey = rt.identity.public_key_b64();
    let app =
        build_router(Arc::clone(&rt)).into_make_service_with_connect_info::<std::net::SocketAddr>();
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    Daemon {
        base: format!("http://127.0.0.1:{port}"),
        env_id,
        pubkey,
        http: app_auth::http(dir.path()),
        _dir: dir,
    }
}

/// Links `from` to `to` with a pairing link of `to`, approved on `to` like a new device.
async fn link(from: &Daemon, to: &Daemon, name: &str) {
    let pair: Value = to
        .http
        .get(format!("{}/api/pair", to.base))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let secret = pair["payload"]["secret"].as_str().unwrap().to_string();
    let body = |request_id: Option<&str>| {
        json!({
            "environment_id": to.env_id, "name": name, "endpoint": to.base,
            "host_pubkey_b64": to.pubkey, "status": "paired", "linked_at_ms": 1, "access": "auto",
            "pairing_secret": secret, "request_id": request_id,
        })
    };
    let post = |v: Value| {
        from.http
            .post(format!("{}/api/peers", from.base))
            .json(&v)
            .send()
    };
    let r = post(body(None)).await.unwrap();
    assert_eq!(r.status().as_u16(), 202, "approval is required by default");
    let v: Value = r.json().await.unwrap();
    assert_eq!(v["credential"], "pending");
    let id = v["request_id"].as_str().unwrap().to_string();
    let r = to
        .http
        .post(format!("{}/api/pair/requests/{id}/approve", to.base))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success());
    let r = post(body(Some(&id))).await.unwrap();
    assert!(r.status().is_success());
    let v: Value = r.json().await.unwrap();
    assert_eq!(v["credential"], "saved", "{v}");
    assert!(v.get("token").is_none());
}

async fn peers_of(d: &Daemon) -> Vec<Value> {
    d.http
        .get(format!("{}/api/peers", d.base))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap()
}

#[tokio::test]
async fn links_between_machines_round_trip() {
    let _serial = SERIAL.lock().await;
    let (a, b, c) = (daemon().await, daemon().await, daemon().await);
    let http = a.http.clone();
    link(&a, &b, "B").await;
    link(&a, &c, "C").await;

    // B links to no one yet: "Links to no one", and A to B is one way.
    let v: Value = http
        .get(format!("{}/api/peers/{}/links", a.base, b.env_id))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(v["links"].as_array().unwrap().len(), 0);

    // "Link back…": B links back to A at read-only.
    let r = http
        .post(format!("{}/api/peers/{}/link-back", a.base, b.env_id))
        .json(&json!({ "endpoint": a.base, "access": "read-only", "name": "A" }))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success(), "{:?}", r.text().await);
    let on_b = peers_of(&b).await;
    assert_eq!(on_b.len(), 1);
    assert_eq!(on_b[0]["environment_id"], a.env_id.as_str());
    assert_eq!(on_b[0]["access"], "read-only");
    assert_eq!(on_b[0]["name"], "A");
    assert!(
        on_b[0].get("token").is_none(),
        "a peer token is never listed"
    );
    // The link-back carried a credential for A: B reads A's links through its own link.
    let r = b
        .http
        .get(format!("{}/api/peers/{}/links", b.base, a.env_id))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success(), "{:?}", r.text().await);

    // Linking several from B: B links to C, which A already links to (no code to paste).
    let r = http
        .post(format!("{}/api/peers/{}/link-back", a.base, b.env_id))
        .json(&json!({ "target": c.env_id, "access": "full-access" }))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success());
    let v: Value = http
        .get(format!("{}/api/peers/{}/links", a.base, b.env_id))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let ids: Vec<&str> = v["links"]
        .as_array()
        .unwrap()
        .iter()
        .map(|l| l["environment_id"].as_str().unwrap())
        .collect();
    assert!(ids.contains(&a.env_id.as_str()) && ids.contains(&c.env_id.as_str()));
    let to_c = v["links"]
        .as_array()
        .unwrap()
        .iter()
        .find(|l| l["environment_id"] == c.env_id.as_str())
        .unwrap();
    assert_eq!(to_c["endpoint"], c.base.as_str());
    assert_eq!(to_c["access"], "full-access");

    // "Forget": B forgets C.
    let r = http
        .post(format!("{}/api/peers/{}/unlink", a.base, b.env_id))
        .json(&json!({ "target": c.env_id }))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success());
    let on_b = peers_of(&b).await;
    assert_eq!(on_b.len(), 1);

    // Refusals: unknown machine, bad access, unreachable peer.
    let r = http
        .get(format!("{}/api/peers/env_nope/links", a.base))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status().as_u16(), 404);
    let r = http
        .post(format!("{}/api/peers/{}/link-back", a.base, b.env_id))
        .json(&json!({ "endpoint": a.base, "access": "root" }))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status().as_u16(), 400);
    http.post(format!("{}/api/peers", a.base))
        .json(&json!({
            "environment_id": "env_gone", "name": "Gone", "endpoint": "http://127.0.0.1:9",
            "host_pubkey_b64": "", "status": "offline", "linked_at_ms": 1,
        }))
        .send()
        .await
        .unwrap();
    let r = http
        .get(format!("{}/api/peers/env_gone/links", a.base))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status().as_u16(), 502);
    let v: Value = r.json().await.unwrap();
    assert_eq!(v["error"], "unreachable");
}

/// Calls an MCP tool on `d` as an agent would. `Err` carries the tool's error text.
async fn mcp(d: &Daemon, tool: &str, args: Value) -> Result<Value, String> {
    let r: Value = d
        .http
        .post(format!("{}/mcp", d.base))
        .json(&json!({
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": { "name": tool, "arguments": args },
        }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    if let Some(e) = r.get("error") {
        return Err(e["message"].as_str().unwrap_or_default().to_string());
    }
    let text = r["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or_default();
    if r["result"]["isError"] == true {
        return Err(text.to_string());
    }
    Ok(serde_json::from_str(text).unwrap_or(Value::String(text.into())))
}

/// The token `d` holds for the machine `env_id` (`peer-tokens.json`).
fn stored_token(d: &Daemon, env_id: &str) -> String {
    let bytes = std::fs::read(d._dir.path().join("peer-tokens.json")).unwrap();
    let map: Value = serde_json::from_slice(&bytes).unwrap();
    map[env_id].as_str().unwrap().to_string()
}

#[tokio::test]
async fn an_agent_link_waits_for_approval_then_works() {
    let _serial = SERIAL.lock().await;
    let (a, b) = (daemon().await, daemon().await);
    // No tokenless shortcut: without a pairing link the tool refuses and saves nothing.
    let e = mcp(
        &a,
        "fondation_environment_link",
        json!({ "endpoint": b.base }),
    )
    .await
    .unwrap_err();
    assert!(e.contains("pairing_link"), "{e}");
    assert!(peers_of(&a).await.is_empty());

    let pair: Value = b
        .http
        .get(format!("{}/api/pair?host=127.0.0.1", b.base))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let uri = pair["uri"].as_str().unwrap();
    let v = mcp(
        &a,
        "fondation_environment_link",
        json!({ "pairing_link": uri, "name": "B", "access": "auto" }),
    )
    .await
    .unwrap();
    assert_eq!(v["status"], "pending", "{v}");
    let code = v["verification_code"].as_str().unwrap().to_string();
    assert!(
        !code.is_empty() && code.chars().all(|c| c.is_ascii_digit()),
        "{v}"
    );
    let message = v["message"].as_str().unwrap();
    assert!(
        message.contains("approval on B") && message.contains(&code),
        "{message}"
    );
    let id = v["request_id"].as_str().unwrap().to_string();
    assert!(
        peers_of(&a).await.is_empty(),
        "nothing is saved before approval"
    );

    // The user approves on B while the agent waits.
    let approve = {
        let (http, url) = (
            b.http.clone(),
            format!("{}/api/pair/requests/{id}/approve", b.base),
        );
        tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(1500)).await;
            assert!(http.post(url).send().await.unwrap().status().is_success());
        })
    };
    let v = mcp(
        &a,
        "fondation_environment_link",
        json!({ "request_id": id, "wait_seconds": 30 }),
    )
    .await
    .unwrap();
    approve.await.unwrap();
    assert_eq!(v["status"], "linked", "{v}");
    let on_a = peers_of(&a).await;
    assert_eq!(on_a.len(), 1);
    assert_eq!(on_a[0]["environment_id"], b.env_id.as_str());
    assert_eq!(on_a[0]["access"], "auto");

    // The link works: A reads B's links with the token B approved.
    let r = a
        .http
        .get(format!("{}/api/peers/{}/links", a.base, b.env_id))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success(), "{:?}", r.text().await);
    // The request is used up.
    let e = mcp(
        &a,
        "fondation_environment_link",
        json!({ "request_id": id }),
    )
    .await
    .unwrap_err();
    assert!(e.contains("request_id"), "{e}");
}

#[tokio::test]
async fn a_link_back_token_has_the_access_of_the_link() {
    let _serial = SERIAL.lock().await;
    let (a, b, c) = (daemon().await, daemon().await, daemon().await);
    link(&a, &b, "B").await;
    link(&a, &c, "C").await;
    for (peer, access) in [(&b, "read-only"), (&c, "full-access")] {
        let r = a
            .http
            .post(format!("{}/api/peers/{}/link-back", a.base, peer.env_id))
            .json(&json!({ "endpoint": a.base, "access": access, "name": "A" }))
            .send()
            .await
            .unwrap();
        assert!(r.status().is_success(), "{:?}", r.text().await);
    }
    let as_peer = |peer: &Daemon| {
        let token = stored_token(peer, &a.env_id);
        assert!(token.starts_with("fct_"));
        let mut h = reqwest::header::HeaderMap::new();
        h.insert(
            reqwest::header::AUTHORIZATION,
            format!("Bearer {token}").parse().unwrap(),
        );
        reqwest::Client::builder()
            .default_headers(h)
            .build()
            .unwrap()
    };
    let write = format!("{}/api/threads/archive", a.base);
    let read = format!("{}/api/peers", a.base);

    // Read-only: reads pass, a write is refused for its scope.
    let ro = as_peer(&b);
    let r = ro.get(&read).send().await.unwrap();
    assert!(r.status().is_success(), "{:?}", r.text().await);
    let r = ro.post(&write).json(&json!({})).send().await.unwrap();
    assert_eq!(r.status().as_u16(), 403);
    let v: Value = r.json().await.unwrap();
    assert_eq!(v["code"], "scope_required", "{v}");
    let r = ro
        .post(&read)
        .json(&json!({
            "environment_id": "env_x", "name": "X", "endpoint": "http://127.0.0.1:9",
            "host_pubkey_b64": "", "status": "paired", "linked_at_ms": 1,
        }))
        .send()
        .await
        .unwrap();
    assert_eq!(
        r.status().as_u16(),
        403,
        "a read-only link cannot add links"
    );

    // Full control stays full control.
    let full = as_peer(&c);
    let r = full.post(&write).json(&json!({})).send().await.unwrap();
    assert_ne!(r.status().as_u16(), 403, "{:?}", r.text().await);
    let r = full.get(&read).send().await.unwrap();
    assert!(r.status().is_success());
}

/// A client that sends `token` as its bearer.
fn bearer(token: &str) -> reqwest::Client {
    let mut h = reqwest::header::HeaderMap::new();
    h.insert(
        reqwest::header::AUTHORIZATION,
        format!("Bearer {token}").parse().unwrap(),
    );
    reqwest::Client::builder()
        .default_headers(h)
        .build()
        .unwrap()
}

#[tokio::test]
async fn a_relayed_link_back_token_has_the_access_of_the_link() {
    let _serial = SERIAL.lock().await;
    let (a, b, c) = (daemon().await, daemon().await, daemon().await);
    link(&a, &b, "B").await;
    link(&a, &c, "C").await;

    // A asks B to link to C at read-only: C mints B a read-only token, not A's own.
    let r = a
        .http
        .post(format!("{}/api/peers/{}/link-back", a.base, b.env_id))
        .json(&json!({ "target": c.env_id, "access": "read-only" }))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success(), "{:?}", r.text().await);
    let token = stored_token(&b, &c.env_id);
    assert!(token.starts_with("fct_"));
    assert_ne!(token, stored_token(&a, &c.env_id), "B never gets A's token");
    let as_b = bearer(&token);
    let read = format!("{}/api/peers", c.base);
    let r = as_b.get(&read).send().await.unwrap();
    assert!(r.status().is_success(), "{:?}", r.text().await);
    let r = as_b
        .post(format!("{}/api/threads/archive", c.base))
        .json(&json!({}))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status().as_u16(), 403);
    let v: Value = r.json().await.unwrap();
    assert_eq!(v["code"], "scope_required", "{v}");
    // B's read-only token cannot mint tokens of its own on C either.
    let r = as_b
        .post(format!("{}/api/peer-tokens/delegated", c.base))
        .json(&json!({ "name": "X", "access": "full-access" }))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status().as_u16(), 403);

    // C lists B's token under A; revoking A on C revokes B's token too.
    let v: Value = c
        .http
        .get(format!("{}/api/pair/clients", c.base))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let clients = v["clients"].as_array().unwrap();
    assert_eq!(clients.len(), 2, "{v}");
    let label = |cl: &Value| cl["label"].as_str().unwrap().to_string();
    assert!(
        clients
            .iter()
            .any(|cl| label(cl).starts_with("Linked machine: B (via "))
    );
    let of_a = clients
        .iter()
        .find(|cl| !label(cl).starts_with("Linked machine:"))
        .unwrap();
    let r = c
        .http
        .delete(format!(
            "{}/api/pair/clients/{}",
            c.base,
            of_a["id"].as_str().unwrap()
        ))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success());
    let r = as_b.get(&read).send().await.unwrap();
    assert_eq!(r.status().as_u16(), 401);
}

#[tokio::test]
async fn a_relayed_link_back_to_an_older_daemon_falls_back_or_says_to_pair() {
    let _serial = SERIAL.lock().await;
    let (a, b) = (daemon().await, daemon().await);
    link(&a, &b, "B").await;
    // An older C: no route to mint a limited token (every path answers 404).
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let old = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
    tokio::spawn(async move { axum::serve(listener, axum::Router::new()).await.unwrap() });
    let r = a
        .http
        .post(format!("{}/api/peers", a.base))
        .json(&json!({
            "environment_id": "env_old", "name": "Old", "endpoint": old,
            "host_pubkey_b64": "", "status": "paired", "linked_at_ms": 1, "token": "fct_old",
        }))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success());
    let link_back = |access: &str| {
        a.http
            .post(format!("{}/api/peers/{}/link-back", a.base, b.env_id))
            .json(&json!({ "target": "env_old", "access": access }))
            .send()
    };

    // A lower level is refused, with a message to pair directly; B keeps no link.
    let r = link_back("read-only").await.unwrap();
    assert_eq!(r.status().as_u16(), 409);
    let v: Value = r.json().await.unwrap();
    assert_eq!(v["error"], "refused");
    let detail = v["detail"].as_str().unwrap();
    assert!(detail.contains("Pair B with Old directly"), "{detail}");
    assert!(peers_of(&b).await.is_empty());

    // Full access keeps the earlier behaviour: B gets the token A holds.
    let r = link_back("full-access").await.unwrap();
    assert!(r.status().is_success(), "{:?}", r.text().await);
    assert_eq!(stored_token(&b, "env_old"), "fct_old");
}
