//! The account calls of the app, against the stand-in of the account service: the ways to sign
//! in, the overview, and what this device signs to let others in.

mod support;

use ed25519_dalek::{Signature, SigningKey, VerifyingKey};
use fondation_client_core::*;
use serde_json::{Value, json};
use support::fake_connect::{
    FakeConnect, b64, device_cert, device_id, host_cert, host_id, sha, unb64,
};
use support::rig::{new_client, sign_in};

fn code_of(sign: &[u8], noise: &[u8]) -> String {
    let sum = sha(&[b"fondation-code/1", sign, noise].concat());
    let v = sum[..5].iter().fold(0u64, |v, b| (v << 8) | u64::from(*b));
    let letter =
        |i: u64| b"0123456789ABCDEFGHJKMNPQRSTVWXYZ"[((v >> (i * 5)) & 31) as usize] as char;
    let half = |r: std::ops::Range<u64>| r.rev().map(letter).collect::<String>();
    format!("{}-{}", half(4..8), half(0..4))
}

/// A record of the service with real keys: its id, its code, the JSON.
fn record(host: bool) -> (String, String, Value) {
    let sign = SigningKey::from_bytes(&rand::random())
        .verifying_key()
        .to_bytes();
    let noise: [u8; 32] = rand::random();
    let id = if host {
        host_id(&sign)
    } else {
        device_id(&sign)
    };
    let v = json!({
        "id": id, "name": "Attic", "platform": "macos", "os": "linux", "arch": "arm64", "version": "1.2",
        "status": "pending", "noise_pub": b64(&noise), "sign_pub": b64(&sign), "requested_ip": "192.0.2.7",
        "code": "SAID-SERV", "approval_code": "SAID-SERV", "created_at": "2026-12-23T10:11:12Z",
    });
    (id, code_of(&sign, &noise), v)
}

/// The signature of this device over a statement.
fn signed_by(fake: &FakeConnect, statement: &[u8], sig: &Value) -> bool {
    let (_, sign) = fake.client_device();
    let key = VerifyingKey::from_bytes(&sign.try_into().unwrap()).unwrap();
    let sig = Signature::from_slice(&unb64(sig.as_str().unwrap())).unwrap();
    key.verify_strict(statement, &sig).is_ok()
}

struct Bench {
    client: std::sync::Arc<FondationClient>,
    fake: FakeConnect,
    dir: tempfile::TempDir,
}

async fn bench() -> Bench {
    let nowhere = "127.0.0.1:9".parse().unwrap();
    let fake = FakeConnect::start(nowhere).await;
    let dir = tempfile::tempdir().unwrap();
    let (client, ..) = new_client(dir.path());
    Bench { client, fake, dir }
}

#[tokio::test]
async fn the_ways_to_sign_in_end_in_a_session() {
    let b = bench().await;
    let on = b
        .client
        .account_providers(b.fake.url.clone())
        .await
        .unwrap();
    assert!(on.email && on.github && !on.apple && !on.passkey);

    let url = b.fake.url.clone();
    let bad = b
        .client
        .account_sign_in_with_github(url.clone(), "other".into(), None)
        .await;
    let Err(AccountError::Refused {
        status,
        code,
        text,
        trace_id,
    }) = bad
    else {
        panic!("{bad:?}")
    };
    assert_eq!(
        (status, code.as_str(), text.as_str()),
        (400, "bad_code", "This sign-in expired.")
    );
    assert_eq!(trace_id.as_deref(), Some("req-7"));
    assert!(!b.client.account_signed_in());

    b.client
        .account_sign_in_with_github(url.clone(), "gh-code".into(), None)
        .await
        .unwrap();
    assert!(b.client.account_signed_in());
    assert!(b.client.account_device_pending());

    b.client.account_sign_out().await.unwrap();
    assert!(!b.client.account_signed_in());
    let name = Some("Pixel".to_string());
    b.client
        .account_sign_in_with_link(url, "mail-token".into(), name)
        .await
        .unwrap();
    assert!(b.client.account_signed_in());
    assert_eq!(b.fake.device_names(), ["Pixel"]);
}

#[tokio::test]
async fn the_overview_has_the_account_and_stays_for_the_next_launch() {
    let b = bench().await;
    assert!(matches!(
        b.client.account_overview(None).await,
        Err(AccountError::SignedOut)
    ));
    sign_in(&b.client, &b.fake).await;
    let (waiting, code, d) = record(false);
    b.fake.add_waiting_device(d);
    let (_, host_code, h) = record(true);
    b.fake.add_waiting_host(&host_code, h);

    let o = b
        .client
        .account_overview(Some(" My phone ".into()))
        .await
        .unwrap();
    assert!(o.profile.approved);
    assert_eq!(o.profile.display_name, "Tester");
    assert_eq!(o.profile.avatar_etag.as_deref(), Some("e1"));
    assert_eq!(o.profile.plan, None);
    assert_ne!(
        o.profile.root_fingerprint, "from-the-service",
        "made from the pinned root"
    );
    assert_eq!(o.profile.root_fingerprint.len(), 16);
    let (me, _) = b.fake.client_device();
    assert_eq!(o.profile.device_id, me);
    assert_eq!((o.host_limit, o.hosts_used), (Some(5), Some(1)));
    assert_eq!(o.hosts[0].approved_at_ms, Some(1_798_020_672_000));
    // The code is made here from the keys: the one of the service is not shown.
    assert_eq!(o.requests[0].code, host_code);
    let pending = o.devices.iter().find(|x| x.id == waiting).unwrap();
    assert_eq!(
        (pending.status.as_str(), &pending.approval_code),
        ("pending", &code)
    );
    // The new name of this device reached the account.
    assert_eq!(
        b.fake.asked("/v1/devices/name"),
        [json!({"name": "My phone"})]
    );
    assert_eq!(
        o.devices.iter().find(|x| x.is_current).unwrap().name,
        "My phone"
    );

    let kept = b.client.account_snapshot().unwrap();
    assert_eq!((&kept.profile, &kept.hosts), (&o.profile, &o.hosts));
    assert!(kept.requests.is_empty());
    let file = std::fs::read_to_string(b.dir.path().join("account-snapshot.json")).unwrap();
    assert!(
        !file.contains("access-") && !file.contains("refresh"),
        "no token on disk"
    );

    b.client.account_sign_out().await.unwrap();
    assert_eq!(b.client.account_snapshot(), None);
    assert!(!b.dir.path().join("account-snapshot.json").exists());
}

#[tokio::test]
async fn a_machine_list_that_fails_leaves_the_rest() {
    let b = bench().await;
    sign_in(&b.client, &b.fake).await;
    b.fake.fail_hosts(
        403,
        json!({"error": {"code": "not_authorized", "message": "no"}}),
    );
    let o = b.client.account_overview(None).await.unwrap();
    assert_eq!(
        o.hosts_error.as_deref(),
        Some("Your session does not have permission to manage Fondation Connect access.")
    );
    assert_eq!(o.profile.display_name, "Tester");
    b.fake.fail_hosts(
        503,
        json!({"error": {"code": "down", "message": "Back in a minute."}}),
    );
    let o = b.client.account_overview(None).await.unwrap();
    assert_eq!(o.hosts_error.as_deref(), Some("Back in a minute."));
}

#[tokio::test]
async fn another_root_is_refused_until_the_sign_out() {
    let b = bench().await;
    sign_in(&b.client, &b.fake).await;
    b.client.account_overview(None).await.unwrap();
    b.fake.switch_root();
    for _ in 0..2 {
        let e = b.client.account_overview(None).await;
        assert!(matches!(e, Err(AccountError::RootChanged)), "{e:?}");
    }
}

#[tokio::test]
async fn a_device_is_approved_with_the_keys_the_user_compared() {
    let b = bench().await;
    sign_in(&b.client, &b.fake).await;
    b.client.account_overview(None).await.unwrap();
    let (id, code, mut d) = record(false);
    b.fake.add_waiting_device(d.clone());
    let path = format!("/v1/devices/{id}/approve");

    // The service swaps the key of the channel after the code was shown.
    let good = d["noise_pub"].clone();
    d["noise_pub"] = json!(b64(&[7u8; 32]));
    b.fake.add_waiting_device(d.clone());
    let e = b
        .client
        .account_approve_device(id.clone(), code.clone())
        .await
        .unwrap_err();
    assert_eq!(e.to_string(), "This device's keys do not match. Deny it.");
    assert!(b.fake.asked(&path).is_empty(), "nothing was signed");

    d["noise_pub"] = good;
    b.fake.add_waiting_device(d.clone());
    b.client
        .account_approve_device(id.clone(), code)
        .await
        .unwrap();
    let (me, _) = b.fake.client_device();
    let key = |k: &str| unb64(d[k].as_str().unwrap());
    let statement = device_cert(&id, &key("noise_pub"), &key("sign_pub"), &me);
    assert!(signed_by(
        &b.fake,
        &statement,
        &b.fake.asked(&path)[0]["cert_sig"]
    ));

    b.client.account_revoke_device(id.clone()).await.unwrap();
    let sent = &b.fake.asked(&format!("/v1/devices/{id}/revoke"))[0];
    let statement = format!(
        "fondation-revoke/1\ntarget:{id}\nissuer:{me}\nat:{}",
        sent["at"]
    );
    assert!(signed_by(
        &b.fake,
        statement.as_bytes(),
        &sent["revocation_sig"]
    ));
    b.client.account_deny_device(id.clone()).await.unwrap();
    assert_eq!(b.fake.asked(&format!("/v1/devices/{id}/deny")).len(), 1);
}

#[tokio::test]
async fn machines_join_by_request_and_by_code() {
    let b = bench().await;
    sign_in(&b.client, &b.fake).await;
    b.client.account_overview(None).await.unwrap();
    let (id, code, h) = record(true);
    b.fake.add_waiting_host(&code, h.clone());
    let (me, _) = b.fake.client_device();
    let key = |k: &str| unb64(h[k].as_str().unwrap());
    let statement = host_cert(&id, &key("noise_pub"), &key("sign_pub"), &me);

    b.client
        .account_approve_request(id.clone(), code.clone())
        .await
        .unwrap();
    let sent = b.fake.asked(&format!("/v1/host-requests/{id}/approve"));
    assert!(signed_by(&b.fake, &statement, &sent[0]["cert_sig"]));
    let wrong = b
        .client
        .account_approve_request(id.clone(), "AAAA-AAAA".into())
        .await;
    assert_eq!(
        wrong.unwrap_err().to_string(),
        "This request's key does not match. Reject it."
    );
    b.client.account_reject_request(id.clone()).await.unwrap();
    assert_eq!(
        b.fake
            .asked(&format!("/v1/host-requests/{id}/reject"))
            .len(),
        1
    );

    let typed = code.replace('-', " ").to_lowercase();
    let found = b.client.account_find_link(typed).await.unwrap();
    assert_eq!((found.id.as_str(), &found.code), (id.as_str(), &code));
    assert_eq!(found.requested_ip.as_deref(), Some("192.0.2.7"));
    b.client.account_link_machine(code.clone()).await.unwrap();
    let sent = b.fake.asked(&format!("/v1/host-links/{code}/approve"));
    assert!(signed_by(&b.fake, &statement, &sent[0]["cert_sig"]));

    let short = b.client.account_find_link("ABC".into()).await.unwrap_err();
    assert_eq!(
        short.to_string(),
        "Enter the 8-character code shown by `fondationd connect link`."
    );
    let none = b
        .client
        .account_find_link("AAAA-AAAA".into())
        .await
        .unwrap_err();
    assert_eq!(none.to_string(), "No machine shows this code.");
    // Another machine behind the same code.
    b.fake.add_waiting_host(&code, record(true).2);
    let swapped = b.client.account_link_machine(code).await.unwrap_err();
    assert_eq!(
        swapped.to_string(),
        "This machine's keys do not match the code. Do not link it."
    );

    b.client.account_deregister(id.clone()).await.unwrap();
    assert_eq!(b.fake.asked(&format!("/v1/hosts/{id}")).len(), 1);
}
