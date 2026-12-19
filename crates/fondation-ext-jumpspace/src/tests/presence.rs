//! Trusted devices with Face ID (`docs/superpowers/specs/2026-12-17-trusted-device-biometric-design.md`):
//! a Connect device with a proof of presence goes live with no answer on the Mac.

use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use p256::ecdsa::signature::Signer as _;
use p256::ecdsa::{Signature, SigningKey};

use super::*;
use fondation_runtime::server::presence::{Presence, presence_routes};

const DEV: (&str, &str) = ("dev-iphone", "Quentin's iPhone");

fn key(seed: u8) -> SigningKey {
    SigningKey::from_slice(&[seed; 32]).unwrap()
}

fn pub_b64(k: &SigningKey) -> String {
    URL_SAFE_NO_PAD.encode(k.verifying_key().to_sec1_point(false).as_bytes())
}

fn sign_b64(k: &SigningKey, message: &str) -> String {
    let sig: Signature = k.sign(message.as_bytes());
    URL_SAFE_NO_PAD.encode(sig.to_der().as_bytes())
}

/// Registers `k` for the device, as the app does at its first connection.
fn enroll(p: &Presence, device_id: &str, k: &SigningKey) {
    let now = fondation_runtime::now_ms();
    let c = p.challenge("host", device_id, "desktop", now).unwrap();
    p.register(device_id, &pub_b64(k), &c.id, &sign_b64(k, &c.message), now)
        .unwrap();
}

/// A fresh `presence=` value signed by `k` for the device.
fn proof(p: &Presence, device_id: &str, k: &SigningKey) -> String {
    let c = p
        .challenge("host", device_id, "desktop", fondation_runtime::now_ms())
        .unwrap();
    format!("{}.{}", c.id, sign_b64(k, &c.message))
}

async fn tunnel_harness(device_list_age: Option<i64>) -> Harness {
    harness(Opts {
        path: Path::Tunnel(Some(DEV)),
        device_list_age,
        ..Opts::default()
    })
    .await
}

fn consents(cmds: &[Value]) -> usize {
    cmds.iter().filter(|c| c["type"] == "consent").count()
}

#[tokio::test]
async fn tunnel_device_with_valid_presence_goes_live_without_consent() {
    let h = tunnel_harness(Some(60_000)).await;
    let mut helper = h.helper(Consent::Manual);
    let k = key(1);
    enroll(h.desk.presence(), DEV.0, &k);
    let token = proof(h.desk.presence(), DEV.0, &k);
    // Hello, then `live` at once: no `waiting_consent` state.
    let _ws = join_live(&h, &format!("presence={token}")).await;
    assert_eq!(consents(&helper.drain(Duration::from_millis(200)).await), 0);
    assert_eq!(h.desk.status()["requests"], json!([]));
    // Allowed from then on, without "Ask every time".
    let s = h.desk.settings();
    let d = s.device(DEV.0).expect("device added to the allowed list");
    assert!(!d.ask);
    assert_eq!(d.name, DEV.1);
    assert_eq!(d.platform, "ios");
}

#[tokio::test]
async fn presence_in_grace_skips_consent_without_a_new_proof() {
    let h = tunnel_harness(Some(60_000)).await;
    let mut helper = h.helper(Consent::Manual);
    let k = key(1);
    enroll(h.desk.presence(), DEV.0, &k);
    let ws = join_live(
        &h,
        &format!("presence={}", proof(h.desk.presence(), DEV.0, &k)),
    )
    .await;
    drop(ws);
    wait_until(|| h.desk.status()["sessions"] == json!([])).await;
    // A reconnection within 5 minutes needs no new proof.
    let _ws = join_live(&h, "").await;
    assert_eq!(consents(&helper.drain(Duration::from_millis(200)).await), 0);
}

#[tokio::test]
async fn missing_or_bad_presence_falls_back_to_consent() {
    let h = tunnel_harness(Some(60_000)).await;
    let mut helper = h.helper(Consent::Manual);
    let k = key(1);
    enroll(h.desk.presence(), DEV.0, &k);
    // No proof.
    let (ws, wait) = join_waiting(&h, "").await;
    assert_eq!(wait["known"], false);
    helper.expect("consent").await;
    drop(ws);
    wait_until(|| h.desk.status()["requests"] == json!([])).await;
    // Signed by another key.
    let bad = proof(h.desk.presence(), DEV.0, &key(2));
    let (ws, _) = join_waiting(&h, &format!("presence={bad}")).await;
    drop(ws);
    wait_until(|| h.desk.status()["requests"] == json!([])).await;
    // A challenge of another device, signed by that device's key.
    let other = key(3);
    enroll(h.desk.presence(), "dev-other", &other);
    let foreign = proof(h.desk.presence(), "dev-other", &other);
    let (ws, _) = join_waiting(&h, &format!("presence={foreign}")).await;
    drop(ws);
    wait_until(|| h.desk.status()["requests"] == json!([])).await;
    // Garbage.
    let (_ws, _) = join_waiting(&h, "presence=nope").await;
    assert!(h.desk.settings().devices.is_empty());
}

#[tokio::test]
async fn stale_device_list_ignores_presence() {
    for age in [Some(24 * 3_600_000 + 1), None] {
        let h = tunnel_harness(age).await;
        let _helper = h.helper(Consent::Manual);
        let k = key(1);
        enroll(h.desk.presence(), DEV.0, &k);
        let token = proof(h.desk.presence(), DEV.0, &k);
        let (_ws, wait) = join_waiting(&h, &format!("presence={token}")).await;
        assert_eq!(wait["known"], false, "{age:?}");
        assert!(h.desk.settings().devices.is_empty(), "{age:?}");
    }
}

#[tokio::test]
async fn local_viewer_without_token_still_asks() {
    let h = harness(Opts {
        path: Path::LocalNoToken,
        ..Opts::default()
    })
    .await;
    let k = key(1);
    enroll(h.desk.presence(), DEV.0, &k);
    let token = proof(h.desk.presence(), DEV.0, &k);
    // SEC1: refused at the door, a presence proof does not stand in for the API token.
    h.local_viewer_is_refused(&format!("device=Script&presence={token}"))
        .await;
}

#[tokio::test]
async fn revoking_a_device_forgets_its_presence_key() {
    let h = tunnel_harness(Some(60_000)).await;
    let _helper = h.helper(Consent::Manual);
    let k = key(1);
    enroll(h.desk.presence(), DEV.0, &k);
    let _ws = join_live(
        &h,
        &format!("presence={}", proof(h.desk.presence(), DEV.0, &k)),
    )
    .await;
    h.desk
        .update_settings(SettingsPatch {
            revoke_device: Some(DEV.0.into()),
            ..Default::default()
        })
        .unwrap();
    assert!(!h.desk.presence().has_key(DEV.0));
    assert!(
        !h.desk
            .presence()
            .in_grace(DEV.0, "desktop", fondation_runtime::now_ms())
    );
}

// ── Routes ──

/// How a route test reaches `/api/presence/*`.
#[derive(Clone, Copy)]
enum Caller {
    /// The Connect tunnel, with the paired device it found (or none).
    Tunnel(Option<&'static str>),
    /// This Mac, with or without the API token.
    Local,
}

struct Routes {
    dir: tempfile::TempDir,
    presence: Arc<Presence>,
    token: String,
}

impl Routes {
    fn new() -> Routes {
        let dir = tempfile::tempdir().unwrap();
        let presence = Arc::new(Presence::load(dir.path().join("trusted_devices.json")));
        let token = fondation_runtime::server::local_guard::ensure_token(dir.path()).unwrap();
        Routes {
            dir,
            presence,
            token,
        }
    }

    async fn call(
        &self,
        caller: Caller,
        with_token: bool,
        method: &str,
        uri: &str,
        body: Value,
    ) -> (StatusCode, Value) {
        let guard = Arc::new(fondation_runtime::server::local_guard::Guard::for_data_dir(
            self.dir.path(),
        ));
        let mut app = presence_routes(Arc::clone(&self.presence), "host".into()).layer(
            axum::middleware::from_fn_with_state(
                guard,
                fondation_runtime::server::local_guard::enforce,
            ),
        );
        if let Caller::Tunnel(device) = caller {
            app = app.layer(axum::middleware::from_fn(
                fondation_runtime::server::local_guard::mark_tunnel,
            ));
            if let Some(id) = device {
                app = app.layer(axum::Extension(
                    fondation_runtime::server::local_guard::TunnelDevice {
                        id: id.into(),
                        name: "iPhone".into(),
                        platform: "ios".into(),
                    },
                ));
            }
        }
        let mut req = Request::builder()
            .method(method)
            .uri(uri)
            .header("host", "127.0.0.1")
            .header("content-type", "application/json");
        if with_token {
            req = req.header("authorization", format!("Bearer {}", self.token));
        }
        let resp = app
            .oneshot(req.body(Body::from(body.to_string())).unwrap())
            .await
            .unwrap();
        let status = resp.status();
        let bytes = axum::body::to_bytes(resp.into_body(), 1 << 16)
            .await
            .unwrap();
        (
            status,
            serde_json::from_slice(&bytes).unwrap_or(Value::Null),
        )
    }
}

#[tokio::test]
async fn presence_routes_refuse_non_tunnel_callers() {
    let r = Routes::new();
    let calls = [
        ("/api/presence/challenge", json!({ "purpose": "desktop" })),
        (
            "/api/presence/register",
            json!({ "public_key": "a", "challenge_id": "b", "signature": "c" }),
        ),
        (
            "/api/presence/verify",
            json!({ "challenge_id": "b", "signature": "c" }),
        ),
    ];
    for (uri, body) in calls {
        for (caller, token) in [
            (Caller::Local, true),
            (Caller::Local, false),
            (Caller::Tunnel(None), false),
        ] {
            let bare_local = matches!(caller, Caller::Local) && !token;
            let (code, v) = r.call(caller, token, "POST", uri, body.clone()).await;
            if bare_local {
                // SEC1: the guard refuses a local write without the token first.
                assert_eq!(code, StatusCode::UNAUTHORIZED, "{uri} {v}");
                assert_eq!(v["code"], "local_token_required", "{uri}");
                continue;
            }
            assert_eq!(code, StatusCode::FORBIDDEN, "{uri} {v}");
            assert_eq!(v, json!({ "error": "not_tunnel" }), "{uri}");
        }
    }
}

#[tokio::test]
async fn presence_routes_register_then_verify_through_the_tunnel() {
    let r = Routes::new();
    let dev = Caller::Tunnel(Some(DEV.0));
    let k = key(1);
    let post = |uri: &'static str, body: Value| r.call(dev, false, "POST", uri, body);
    let (code, v) = post("/api/presence/challenge", json!({ "purpose": "files" })).await;
    assert_eq!(code, StatusCode::BAD_REQUEST);
    assert_eq!(v, json!({ "error": "unknown_purpose" }));
    let (code, c) = post("/api/presence/challenge", json!({ "purpose": "desktop" })).await;
    assert_eq!(code, StatusCode::OK);
    assert_eq!(c["registered"], false);
    let message = c["message"].as_str().unwrap();
    assert!(message.starts_with(&format!("fondation-presence/1\nhost\n{}\ndesktop\n", DEV.0)));
    assert!(c["expires_ms"].as_i64().unwrap() > fondation_runtime::now_ms());
    let (code, v) = post(
        "/api/presence/register",
        json!({
            "public_key": pub_b64(&k), "challenge_id": c["challenge_id"],
            "signature": sign_b64(&k, message),
        }),
    )
    .await;
    assert_eq!((code, v), (StatusCode::OK, json!({ "ok": true })));
    let (_, c) = post("/api/presence/challenge", json!({ "purpose": "desktop" })).await;
    assert_eq!(c["registered"], true);
    let body = json!({
        "challenge_id": c["challenge_id"],
        "signature": sign_b64(&k, c["message"].as_str().unwrap()),
    });
    let (code, v) = post("/api/presence/verify", body.clone()).await;
    assert_eq!((code, v), (StatusCode::OK, json!({ "ok": true })));
    assert!(
        r.presence
            .in_grace(DEV.0, "desktop", fondation_runtime::now_ms())
    );
    // Replayed: refused with the error code.
    let (code, v) = post("/api/presence/verify", body).await;
    assert_eq!(code, StatusCode::UNAUTHORIZED);
    assert_eq!(v, json!({ "error": "unknown_challenge" }));
    // Another device cannot use this device's challenge.
    let (_, c) = post("/api/presence/challenge", json!({ "purpose": "desktop" })).await;
    let (code, v) = r
        .call(
            Caller::Tunnel(Some("dev-other")),
            false,
            "POST",
            "/api/presence/verify",
            json!({
                "challenge_id": c["challenge_id"],
                "signature": sign_b64(&k, c["message"].as_str().unwrap()),
            }),
        )
        .await;
    assert_eq!(code, StatusCode::UNAUTHORIZED);
    assert_eq!(v, json!({ "error": "wrong_device" }));
}

#[tokio::test]
async fn presence_delete_needs_the_api_token() {
    let r = Routes::new();
    let k = key(1);
    enroll(&r.presence, DEV.0, &k);
    let uri = format!("/api/presence/{}", DEV.0);
    let (code, v) = r
        .call(
            Caller::Tunnel(Some(DEV.0)),
            false,
            "DELETE",
            &uri,
            json!({}),
        )
        .await;
    assert_eq!(
        (code, v),
        (StatusCode::FORBIDDEN, json!({ "error": "mac_only" }))
    );
    let (code, v) = r
        .call(Caller::Local, false, "DELETE", &uri, json!({}))
        .await;
    // SEC1: the guard answers first, with its own code.
    assert_eq!(
        (code, &v["code"]),
        (StatusCode::UNAUTHORIZED, &json!("local_token_required"))
    );
    assert!(r.presence.has_key(DEV.0));
    let (code, v) = r.call(Caller::Local, true, "DELETE", &uri, json!({})).await;
    assert_eq!((code, v), (StatusCode::OK, json!({ "ok": true })));
    assert!(!r.presence.has_key(DEV.0));
}

// ── Defaults ──

#[test]
fn enabled_by_default_once_linked() {
    let dir = tempfile::tempdir().unwrap();
    let link = |status: &str| {
        std::fs::write(
            dir.path().join("cloud.json"),
            json!({ "status": status }).to_string(),
        )
        .unwrap();
    };
    // Not linked, no desktop.json: off.
    let desk = Desktop::new(DesktopConfig::for_data_dir(dir.path()));
    assert!(!desk.settings().enabled);
    // Linked while the daemon runs: on, with no desktop.json written.
    link("linked");
    assert!(desk.settings().enabled);
    assert!(!dir.path().join("desktop.json").exists());
    assert!(
        Desktop::new(DesktopConfig::for_data_dir(dir.path()))
            .settings()
            .enabled
    );
    // A file without `enabled` follows the link too.
    std::fs::write(
        dir.path().join("desktop.json"),
        json!({ "ask_each_time": false }).to_string(),
    )
    .unwrap();
    let s = Desktop::new(DesktopConfig::for_data_dir(dir.path())).settings();
    assert!(s.enabled && !s.ask_each_time);
    // Turned off on the Mac: stays off, linked or not.
    desk.update_settings(SettingsPatch {
        enabled: Some(false),
        ..Default::default()
    })
    .unwrap();
    assert!(!desk.settings().enabled);
    assert!(
        !Desktop::new(DesktopConfig::for_data_dir(dir.path()))
            .settings()
            .enabled
    );
    // Unlinked with no file: off again.
    std::fs::remove_file(dir.path().join("desktop.json")).unwrap();
    link("unlinked");
    assert!(
        !Desktop::new(DesktopConfig::for_data_dir(dir.path()))
            .settings()
            .enabled
    );
}
