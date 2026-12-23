//! The generic calls (`request`, `request_bytes`, `account_request`) against a real daemon, on a
//! direct attach and through the Connect bridge.

mod support;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use fondation_client_core::{
    BytesOptions, ClientError, ConnectionState, FilePart, HttpHeader, QueryItem, RequestBody,
    RequestMethod, RequestOptions, Transfer, TransferObserver, TransferPhase,
};
use serde_json::{Value, json};
use support::rig::{BOTH, Rig, Via, new_client, rig, sign_in};

fn q(name: &str, value: &str) -> QueryItem {
    QueryItem {
        name: name.into(),
        value: value.into(),
    }
}

async fn call(
    r: &Rig,
    method: RequestMethod,
    path: &str,
    body: Option<Value>,
) -> Result<fondation_client_core::JsonResponse, ClientError> {
    r.client
        .request(
            method,
            path.into(),
            vec![],
            body.map(|b| b.to_string()),
            RequestOptions::default(),
        )
        .await
}

#[tokio::test(flavor = "multi_thread")]
async fn json_calls_read_write_and_refuse_alike_on_both_transports() {
    for via in BOTH {
        let r = rig(via).await;
        let shell = call(&r, RequestMethod::Get, "/api/shell", None)
            .await
            .unwrap();
        assert_eq!(shell.status, 200, "{via:?}");
        let v: Value = serde_json::from_str(shell.body_json.as_deref().unwrap()).unwrap();
        assert_eq!(v["projects"][0]["name"], "demo");
        assert!(shell.body_text.is_none());
        assert!(
            shell
                .headers
                .iter()
                .any(|h| h.name == "content-type" && h.value.starts_with("application/json"))
        );

        // Written, read back.
        let put = call(
            &r,
            RequestMethod::Put,
            "/api/kv/core1.test",
            Some(json!({"a": [1, "é"]})),
        )
        .await;
        assert!(put.is_ok(), "{via:?} {put:?}");
        let got = call(&r, RequestMethod::Get, "/api/kv/core1.test", None)
            .await
            .unwrap();
        let v: Value = serde_json::from_str(got.body_json.as_deref().unwrap()).unwrap();
        assert!(v.to_string().contains("é"), "{v}");

        // A query with characters that need encoding reaches the handler.
        let found = r
            .client
            .request(
                RequestMethod::Get,
                "/api/shell/active".into(),
                vec![q("offset", "0"), q("limit", "2")],
                None,
                RequestOptions::default(),
            )
            .await
            .unwrap();
        assert!(found.body_json.unwrap().contains("threads"));

        // An unknown thread: `Server`, or the answer itself when the app asks for it.
        let gone = call(&r, RequestMethod::Get, "/api/threads/nope", None).await;
        assert!(
            matches!(gone, Err(ClientError::Server { code: 404, .. })),
            "{via:?} {gone:?}"
        );
        let any = r
            .client
            .request(
                RequestMethod::Get,
                "/api/threads/nope".into(),
                vec![],
                None,
                RequestOptions {
                    any_status: true,
                    ..Default::default()
                },
            )
            .await
            .unwrap();
        assert_eq!(any.status, 404);
        assert_eq!(r.client.connection_state(), ConnectionState::Offline);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn nothing_leaves_for_a_bad_argument_or_without_a_daemon() {
    let r = rig(Via::Direct).await;
    for path in [
        "http://127.0.0.1:1/x",
        "//h/x",
        "/api/../x",
        "/api/%2e%2e/x",
    ] {
        let e = call(&r, RequestMethod::Get, path, None).await.unwrap_err();
        assert!(matches!(e, ClientError::Server { code: 400, .. }), "{path}");
    }
    let e = r
        .client
        .request(
            RequestMethod::Post,
            "/api/dispatch".into(),
            vec![],
            Some("{\"secret\": oops".into()),
            RequestOptions::default(),
        )
        .await
        .unwrap_err();
    assert!(!e.to_string().contains("secret"), "{e}");
    let d = tempfile::tempdir().unwrap();
    let (c, ..) = new_client(d.path());
    let e = c
        .request(
            RequestMethod::Get,
            "/api/shell".into(),
            vec![],
            None,
            RequestOptions::default(),
        )
        .await;
    assert!(matches!(e, Err(ClientError::InvalidState { .. })));
}

/// A server that answers every request the same way, with its request count.
async fn canned(status: u16, body: &'static str, delay: Duration) -> String {
    let app = axum::Router::new().fallback(move || async move {
        tokio::time::sleep(delay).await;
        (axum::http::StatusCode::from_u16(status).unwrap(), body)
    });
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move {
        let _ = axum::serve(l, app).await;
    });
    url
}

#[tokio::test(flavor = "multi_thread")]
async fn refusals_follow_the_rules_of_the_typed_calls() {
    let d = tempfile::tempdir().unwrap();
    let get = |c: Arc<fondation_client_core::FondationClient>, o: RequestOptions| async move {
        c.request(RequestMethod::Get, "/api/x".into(), vec![], None, o)
            .await
    };
    // A removed device: the state changes and the event comes, whatever `any_status` says.
    let (c, _, events, _) = new_client(d.path());
    let url = canned(
        401,
        r#"{"error":"gone","code":"client_revoked"}"#,
        Duration::ZERO,
    )
    .await;
    let _ = c.attach(url, Some("0123456789abcdef".into())).await;
    let any = RequestOptions {
        any_status: true,
        ..Default::default()
    };
    assert!(matches!(
        get(c.clone(), any).await,
        Err(ClientError::Revoked)
    ));
    assert_eq!(c.connection_state(), ConnectionState::Revoked);
    drop(events);
    // Plain text of a refusal is the detail.
    let url = canned(409, "thread is busy", Duration::ZERO).await;
    let _ = c.attach(url, None).await;
    let e = get(c.clone(), Default::default()).await.unwrap_err();
    assert!(
        matches!(e, ClientError::Server { code: 409, ref detail } if detail == "thread is busy")
    );
    // The time limit is the call's own.
    let url = canned(200, "{}", Duration::from_millis(600)).await;
    let _ = c.attach(url, None).await;
    let short = RequestOptions {
        timeout_ms: Some(150),
        ..Default::default()
    };
    let t = std::time::Instant::now();
    assert!(matches!(
        get(c.clone(), short).await,
        Err(ClientError::Network { .. })
    ));
    assert!(t.elapsed() < Duration::from_millis(500));
    assert!(get(c.clone(), Default::default()).await.is_ok());
}

#[tokio::test(flavor = "multi_thread")]
async fn a_call_under_way_ends_when_the_client_moves_to_another_daemon() {
    let r = rig(Via::Direct).await;
    let slow = canned(200, "{}", Duration::from_secs(8)).await;
    let _ = r.client.attach(slow, None).await;
    let c = r.client.clone();
    let pending = tokio::spawn(async move {
        c.request(
            RequestMethod::Get,
            "/api/x".into(),
            vec![],
            None,
            RequestOptions::default(),
        )
        .await
    });
    tokio::time::sleep(Duration::from_millis(200)).await;
    let t = std::time::Instant::now();
    r.client
        .attach(r.daemon_url.clone(), Some(r.daemon_token.clone()))
        .await
        .unwrap();
    assert!(matches!(
        pending.await.unwrap(),
        Err(ClientError::Network { .. })
    ));
    assert!(t.elapsed() < Duration::from_secs(4));
}

#[derive(Default)]
struct Steps(Mutex<Vec<(TransferPhase, u64, Option<u64>)>>);
impl TransferObserver for Steps {
    fn on_progress(&self, phase: TransferPhase, done: u64, total: Option<u64>) {
        self.0.lock().unwrap().push((phase, done, total));
    }
}

fn noise(len: usize) -> Vec<u8> {
    (0..len).map(|i| (i * 31 % 251) as u8).collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn an_attachment_goes_up_from_a_file_and_comes_back() {
    for via in BOTH {
        let r = rig(via).await;
        let d = tempfile::tempdir().unwrap();
        let bytes = noise(1_500_000);
        let path = d.path().join("photo.bin");
        std::fs::write(&path, &bytes).unwrap();
        let steps = Arc::new(Steps::default());
        let up = r
            .client
            .request_bytes(
                RequestMethod::Post,
                "/api/assets".into(),
                vec![q("filename", "ph oto&.bin"), q("mime", "image/png")],
                Some(RequestBody::File {
                    content_type: "image/png".into(),
                    path: path.to_string_lossy().into(),
                }),
                BytesOptions::default(),
                Some(Transfer::new(Some(steps.clone()))),
            )
            .await
            .unwrap();
        let asset: Value = serde_json::from_slice(&up.data.unwrap()).unwrap();
        assert_eq!(asset["filename"], "ph oto&.bin");
        assert_eq!(asset["size_bytes"], 1_500_000);
        let seen = steps.0.lock().unwrap().clone();
        assert!(
            seen.contains(&(TransferPhase::Sending, 1_500_000, Some(1_500_000))),
            "{via:?} {seen:?}"
        );

        // Small enough: in memory. A folder is not touched.
        let hash = asset["hash_blake3"].as_str().unwrap();
        let folder = d.path().join("downloads");
        let get = |max: Option<u64>, folder: Option<String>| {
            r.client.request_bytes(
                RequestMethod::Get,
                format!("/api/assets/{hash}"),
                vec![],
                None,
                BytesOptions {
                    max_in_memory: max,
                    folder,
                    ..Default::default()
                },
                None,
            )
        };
        let small = get(None, Some(folder.to_string_lossy().into()))
            .await
            .unwrap();
        assert_eq!(small.data.as_deref(), Some(&bytes[..]), "{via:?}");
        assert!(small.file_path.is_none() && !folder.exists());
        // Too large for memory: a file, or a refusal without a folder.
        let big = get(Some(1000), Some(folder.to_string_lossy().into()))
            .await
            .unwrap();
        assert!(big.data.is_none());
        assert_eq!(std::fs::read(big.file_path.unwrap()).unwrap(), bytes);
        assert_eq!(std::fs::read_dir(&folder).unwrap().count(), 1);
        assert!(matches!(
            get(Some(1000), None).await,
            Err(ClientError::Server { code: 400, .. })
        ));
    }
}

/// 40 MiB through both transports: progress, then a second time cancelled half way.
#[tokio::test(flavor = "multi_thread")]
async fn a_large_download_goes_to_a_file_with_progress_and_cancel() {
    for via in BOTH {
        let r = rig(via).await;
        let bytes = noise(40 << 20);
        let asset = r.rt.assets.put_bytes("big", "video/mp4", &bytes).unwrap();
        let d = tempfile::tempdir().unwrap();
        let get = |t: Arc<Transfer>| {
            r.client.request_bytes(
                RequestMethod::Get,
                format!("/api/assets/{}", asset.hash_blake3),
                vec![],
                None,
                BytesOptions {
                    folder: Some(d.path().to_string_lossy().into()),
                    ..Default::default()
                },
                Some(t),
            )
        };
        let steps = Arc::new(Steps::default());
        let done = get(Transfer::new(Some(steps.clone()))).await.unwrap();
        assert_eq!(done.size, 40 << 20);
        let path = done.file_path.unwrap();
        assert!(std::fs::read(&path).unwrap() == bytes, "{via:?} same bytes");
        std::fs::remove_file(path).unwrap();
        let seen = steps.0.lock().unwrap().clone();
        assert_eq!(
            seen.last(),
            Some(&(TransferPhase::Receiving, 40 << 20, Some(40 << 20)))
        );
        assert!(seen.windows(2).all(|w| w[0].1 <= w[1].1), "in order");

        struct StopAt(Mutex<Option<Arc<Transfer>>>);
        impl TransferObserver for StopAt {
            fn on_progress(&self, _: TransferPhase, done: u64, _: Option<u64>) {
                if done > 0
                    && let Some(t) = self.0.lock().unwrap().take()
                {
                    t.cancel();
                }
            }
        }
        let stop = Arc::new(StopAt(Mutex::new(None)));
        let t = Transfer::new(Some(stop.clone()));
        *stop.0.lock().unwrap() = Some(t.clone());
        assert!(
            matches!(get(t).await, Err(ClientError::Cancelled)),
            "{via:?}"
        );
        support::rig::until("the part file goes", || {
            std::fs::read_dir(d.path()).unwrap().count() == 0
        })
        .await;
        // The connection is fine after a cancel.
        assert!(
            call(&r, RequestMethod::Get, "/api/shell", None)
                .await
                .is_ok()
        );
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_form_carries_files_and_a_missing_file_sends_nothing() {
    let app = axum::Router::new().fallback(
        |h: axum::http::HeaderMap, b: axum::body::Bytes| async move {
            format!(
                "{}|{}|{}",
                h["content-type"].to_str().unwrap(),
                h["content-length"].to_str().unwrap() == b.len().to_string(),
                String::from_utf8_lossy(&b)
            )
        },
    );
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move {
        let _ = axum::serve(l, app).await;
    });
    let d = tempfile::tempdir().unwrap();
    let (c, ..) = new_client(d.path());
    let _ = c.attach(url, None).await;
    let part = |name: &str| FilePart {
        name: "file".into(),
        file_name: "a \"q\".txt".into(),
        content_type: "text/plain".into(),
        path: d.path().join(name).to_string_lossy().into(),
    };
    std::fs::write(d.path().join("one"), "ONE").unwrap();
    let send = |parts| {
        c.request_bytes(
            RequestMethod::Post,
            "/api/preview-stream/upload".into(),
            vec![],
            Some(RequestBody::Form { parts }),
            BytesOptions::default(),
            None,
        )
    };
    let echo = String::from_utf8(
        send(vec![part("one"), part("one")])
            .await
            .unwrap()
            .data
            .unwrap(),
    )
    .unwrap();
    assert!(echo.starts_with("multipart/form-data; boundary="), "{echo}");
    assert!(echo.contains("|true|"), "{echo}");
    assert_eq!(echo.matches("ONE").count(), 2, "{echo}");
    assert!(matches!(
        send(vec![part("missing")]).await,
        Err(ClientError::InvalidState { .. })
    ));
}

#[tokio::test(flavor = "multi_thread")]
async fn account_calls_use_and_refresh_the_session() {
    let r = rig(Via::Bridge).await;
    let fake = r.fake.as_ref().unwrap();
    let acct = |m: RequestMethod, path: &str, body: Option<&str>| {
        r.client.account_request(
            m,
            path.into(),
            vec![],
            body.map(Into::into),
            RequestOptions::default(),
        )
    };
    let me = acct(RequestMethod::Get, "/v1/account", None).await.unwrap();
    assert!(me.body_json.unwrap().contains("Tester"));
    // An access token refused once is refreshed; refused twice, the call is `Unauthorized`.
    fake.refuse_access(1);
    assert!(acct(RequestMethod::Get, "/v1/account", None).await.is_ok());
    fake.refuse_access(2);
    assert!(matches!(
        acct(RequestMethod::Get, "/v1/account", None).await,
        Err(ClientError::Unauthorized)
    ));
    let e = acct(RequestMethod::Patch, "/v1/account", Some(r#"{"name":""}"#)).await;
    assert!(
        matches!(e, Err(ClientError::Server { code: 400, ref detail }) if detail == "Give a name.")
    );
    for closed in [
        "/v1/auth/refresh",
        "/v1/auth/logout",
        "/v1/relay/connect",
        "/api/shell",
    ] {
        let e = acct(RequestMethod::Post, closed, None).await;
        assert!(
            matches!(e, Err(ClientError::Server { code: 400, .. })),
            "{closed}"
        );
    }
    // The picture, up and down.
    let avatar = |m: RequestMethod, body: Option<RequestBody>| {
        r.client.account_request_bytes(
            m,
            "/v1/account/avatar".into(),
            vec![],
            body,
            BytesOptions::default(),
            None,
        )
    };
    let png = RequestBody::Bytes {
        content_type: "image/png".into(),
        data: noise(5000),
    };
    assert_eq!(
        avatar(RequestMethod::Put, Some(png)).await.unwrap().status,
        204
    );
    assert_eq!(
        avatar(RequestMethod::Get, None)
            .await
            .unwrap()
            .data
            .unwrap(),
        noise(5000)
    );
    // Without an account session nothing is sent.
    r.client.account_sign_out().await.unwrap();
    assert!(matches!(
        acct(RequestMethod::Get, "/v1/account", None).await,
        Err(ClientError::Unauthorized)
    ));
    sign_in(&r.client, fake).await;
    assert!(acct(RequestMethod::Get, "/v1/account", None).await.is_ok());
}

#[tokio::test(flavor = "multi_thread")]
async fn no_header_of_the_app_can_replace_the_credential() {
    let r = rig(Via::Direct).await;
    let e = r
        .client
        .request(
            RequestMethod::Get,
            "/api/shell".into(),
            vec![],
            None,
            RequestOptions {
                headers: Some(vec![HttpHeader {
                    name: "Authorization".into(),
                    value: "Bearer x".into(),
                }]),
                ..Default::default()
            },
        )
        .await;
    assert!(matches!(e, Err(ClientError::Server { code: 400, .. })));
}

/// A disk or an app slower than the relay slows the daemon down; it does not lose the download.
#[tokio::test(flavor = "multi_thread")]
async fn a_slow_reader_behind_the_bridge_gets_every_byte() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let r = rig(Via::Bridge).await;
    let bytes = noise(24 << 20);
    let asset = r.rt.assets.put_bytes("slow", "x/y", &bytes).unwrap();
    let (port, secret) = r.client.bridge_endpoint().unwrap();
    // The usual receive buffer: a tiny one makes the kernel itself stop for seconds.
    let mut c = tokio::net::TcpStream::connect(("127.0.0.1", port))
        .await
        .unwrap();
    let head = format!(
        "GET /api/assets/{} HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: close\r\nx-fondation-bridge: {secret}\r\n\r\n",
        asset.hash_blake3
    );
    c.write_all(head.as_bytes()).await.unwrap();
    let mut got = Vec::new();
    let mut buf = vec![0u8; 64 * 1024];
    loop {
        // About 12 MiB/s, under what the loopback relay can push.
        tokio::time::sleep(Duration::from_millis(5)).await;
        match c.read(&mut buf).await.unwrap() {
            0 => break,
            n => got.extend_from_slice(&buf[..n]),
        }
    }
    let body = got.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
    assert_eq!(got.len() - body, bytes.len());
    assert!(got[body..] == bytes);
}

/// The ported logic calls the daemon through the same door.
#[tokio::test(flavor = "multi_thread")]
async fn the_logic_modules_reach_the_daemon() {
    use fondation_client_core::logic::calls::DaemonCalls;
    for via in BOTH {
        let r = rig(via).await;
        let calls: &dyn DaemonCalls = r.client.as_ref();
        let a = calls
            .call(
                "GET",
                "/api/shell/active?offset=0&limit=1".into(),
                None,
                5000,
            )
            .await;
        assert!(a.ok() && a.body.contains("threads"), "{via:?} {a:?}");
        let a = calls
            .call("GET", "/api/threads/nope".into(), None, 5000)
            .await;
        assert_eq!(a.status, 404);
        let _ = r.client.attach("http://127.0.0.1:1".into(), None).await;
        let a = calls.call("GET", "/api/shell".into(), None, 5000).await;
        assert_eq!(a.status, 0);
    }
}
