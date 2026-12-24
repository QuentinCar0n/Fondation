//! The session of the account: what a waiting device shows, a refresh whose caller goes away, and
//! which service gets which token. Local servers and invented keys only.

mod support;

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
use std::time::Duration;

use axum::extract::State;
use axum::routing::post;
use axum::{Json, Router};
use fondation_client_core::*;
use serde_json::{Value, json};
use support::rig::{Via, new_client, rig, until};

async fn enter(c: &FondationClient, url: &str) {
    c.account_sign_in_with_code(
        url.into(),
        "t@fondation-test.invalid".into(),
        "1".into(),
        None,
    )
    .await
    .unwrap();
}

/// Bytes arrive `ms` later, in order; the end of a connection too.
async fn far(to: std::net::SocketAddr, ms: u64) -> String {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    async fn way(mut r: impl AsyncReadExt + Unpin, mut w: impl AsyncWriteExt + Unpin, ms: u64) {
        let (tx, mut rx) =
            tokio::sync::mpsc::unbounded_channel::<(tokio::time::Instant, Vec<u8>)>();
        let read = async move {
            let mut b = vec![0u8; 16384];
            loop {
                let n = r.read(&mut b).await.unwrap_or(0);
                let _ = tx.send((
                    tokio::time::Instant::now() + Duration::from_millis(ms),
                    b[..n].to_vec(),
                ));
                if n == 0 {
                    break;
                }
            }
        };
        let write = async move {
            while let Some((at, b)) = rx.recv().await {
                tokio::time::sleep_until(at).await;
                if b.is_empty() || w.write_all(&b).await.is_err() {
                    break;
                }
            }
            let _ = w.shutdown().await;
        };
        tokio::join!(read, write);
    }
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move {
        while let Ok((c, _)) = l.accept().await {
            let s = tokio::net::TcpStream::connect(to).await.unwrap();
            let ((cr, cw), (sr, sw)) = (c.into_split(), s.into_split());
            tokio::spawn(way(cr, sw, ms));
            tokio::spawn(way(sr, cw, ms));
        }
    });
    url
}

#[derive(Default)]
struct Turn {
    current: AtomicUsize,
    reused: AtomicUsize,
    dead: AtomicUsize,
}

/// The rule of `services/account/internal/app/tokens.go`: 50 ms of work in a transaction that a
/// closed connection rolls back, then the commit, then the answer. A refresh token shown twice
/// ends the session.
async fn account_service() -> (std::net::SocketAddr, Arc<Turn>) {
    let t: Arc<Turn> = Arc::default();
    fn sess(n: usize) -> Value {
        json!({"access_token": format!("a{n}"), "refresh_token": format!("r{n}"), "expires_in": 600, "account_id": "acc",
            "device_id": "dev_x", "device_status": "pending", "approval_code": "AAAA-BBBB"})
    }
    let app = Router::new()
        .route("/v1/auth/email/verify", post(|| async { Json(sess(0)) }))
        .route(
            "/v1/auth/refresh",
            post(
                |State(t): State<Arc<Turn>>, Json(b): Json<Value>| async move {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    let no = (
                        axum::http::StatusCode::UNAUTHORIZED,
                        Json(json!({"error": {"code": "auth_invalid"}})),
                    );
                    if t.dead.load(SeqCst) > 0 {
                        return no;
                    }
                    let n = t.current.load(SeqCst);
                    if b["refresh_token"] != format!("r{n}") {
                        t.reused.fetch_add(1, SeqCst);
                        t.dead.store(1, SeqCst);
                        return no;
                    }
                    t.current.store(n + 1, SeqCst);
                    (axum::http::StatusCode::OK, Json(sess(n + 1)))
                },
            ),
        )
        .fallback(|| async {
            (
                axum::http::StatusCode::FORBIDDEN,
                Json(json!({"error": {"code": "device_pending", "message": "wait"}})),
            )
        })
        .with_state(t.clone());
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(l, app).await.unwrap() });
    (addr, t)
}

/// The user goes on while a poll runs: the poll is dropped and the same call starts again.
#[tokio::test(flavor = "multi_thread")]
async fn a_call_dropped_during_a_refresh_keeps_the_session() {
    for at in (25..=525).step_by(100) {
        let (addr, t) = account_service().await;
        let url = far(addr, 100).await;
        let d = tempfile::tempdir().unwrap();
        let (c, ..) = new_client(d.path());
        enter(&c, &url).await;
        let _ = tokio::time::timeout(Duration::from_millis(at), c.account_machines()).await;
        let next = c.account_machines().await;
        assert!(
            matches!(next, Err(ClientError::Server { code: 403, .. })),
            "{at} ms: {next:?}"
        );
        assert_eq!(
            (t.reused.load(SeqCst), c.account_signed_in()),
            (0, true),
            "{at} ms"
        );
    }
}

/// Signed in at another service while a tunnel of the first one runs.
#[tokio::test(flavor = "multi_thread")]
async fn a_tunnel_never_gives_its_service_the_token_of_another() {
    let r = rig(Via::Bridge).await;
    let fake = r.fake.as_ref().unwrap();
    let dials = fake.links();
    // Another service: any session that comes from elsewhere.
    let app = Router::new().route(
        "/v1/auth/email/verify",
        post(|| async {
            Json(
                json!({"access_token": "TOKEN-OF-B", "refresh_token": "r", "expires_in": 900,
            "account_id": "acc_b", "device_id": "dev_x", "device_status": "approved"}),
            )
        }),
    );
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url_b = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(l, app).await.unwrap() });
    enter(&r.client, &url_b).await;
    assert_eq!(fake.links(), dials);
    fake.kill_links();
    // It dials again at once, then after a while.
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(
        fake.relay_tokens()
            .iter()
            .all(|t| !t.contains("TOKEN-OF-B")),
        "{:?}",
        fake.relay_tokens()
    );
}

/// After a sign-out nothing of the account's machines can be read in the folder of the app.
#[tokio::test(flavor = "multi_thread")]
async fn a_sign_out_leaves_no_title_on_the_disk() {
    let r = rig(Via::Bridge).await;
    r.create_thread("PROBEMARK01").await;
    r.client.refresh_shell().await.unwrap();
    r.client.mark_thread_visited("PROBEMARK01".into());
    let marks = || {
        let files = std::fs::read_dir(r.data.path()).unwrap().flatten();
        let bytes = files.filter_map(|f| std::fs::read(f.path()).ok());
        bytes
            .filter(|b| b.windows(9).any(|w| w == b"PROBEMARK"))
            .count()
    };
    until("the shell is kept", || marks() >= 2).await;
    r.client.account_sign_out().await.unwrap();
    until("nothing is left", || marks() == 0).await;
}
