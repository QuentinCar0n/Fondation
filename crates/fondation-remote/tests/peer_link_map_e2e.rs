//! Links between machines on the real router (T3 EnvironmentsMap, LinkSeveralEnvironments):
//! three daemons A, B, C. A links to B and C, reads B's links through its own link, asks B to
//! link back to A and to C, then asks B to forget C.

use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::net::TcpListener;

struct Daemon {
    base: String,
    env_id: String,
    pubkey: String,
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
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    Daemon {
        base: format!("http://127.0.0.1:{port}"),
        env_id,
        pubkey,
        _dir: dir,
    }
}

async fn link(http: &reqwest::Client, from: &Daemon, to: &Daemon, name: &str) {
    let r = http
        .post(format!("{}/api/peers", from.base))
        .json(&json!({
            "environment_id": to.env_id, "name": name, "endpoint": to.base,
            "host_pubkey_b64": to.pubkey, "status": "paired", "linked_at_ms": 1, "access": "auto",
        }))
        .send()
        .await
        .unwrap();
    assert!(r.status().is_success());
}

async fn peers_of(http: &reqwest::Client, d: &Daemon) -> Vec<Value> {
    http.get(format!("{}/api/peers", d.base))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap()
}

#[tokio::test]
async fn links_between_machines_round_trip() {
    let (a, b, c) = (daemon().await, daemon().await, daemon().await);
    let http = reqwest::Client::new();
    link(&http, &a, &b, "B").await;
    link(&http, &a, &c, "C").await;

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
    let on_b = peers_of(&http, &b).await;
    assert_eq!(on_b.len(), 1);
    assert_eq!(on_b[0]["environment_id"], a.env_id.as_str());
    assert_eq!(on_b[0]["access"], "read-only");
    assert_eq!(on_b[0]["name"], "A");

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
    let on_b = peers_of(&http, &b).await;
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
