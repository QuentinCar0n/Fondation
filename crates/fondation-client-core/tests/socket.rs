//! `open_socket`: a real daemon on both transports, and a scripted server for the slow app.

mod support;

use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use fondation_client_core::{
    ClientError, FondationClient, QueryItem, SlowRule, SocketMessage, SocketObserver,
    SocketOptions, SocketState,
};
use serde_json::{Value, json};
use support::rig::{BOTH, new_client, rig, until};

/// Keeps what comes; blocks in `on_message` while `shut`.
#[derive(Default)]
struct Seen {
    messages: Mutex<Vec<SocketMessage>>,
    closed: Mutex<Vec<(Option<u16>, String)>>,
    shut: Mutex<bool>,
    opened: Condvar,
}
impl SocketObserver for Seen {
    fn on_message(&self, m: SocketMessage) {
        let mut shut = self.shut.lock().unwrap();
        while *shut {
            shut = self.opened.wait(shut).unwrap();
        }
        self.messages.lock().unwrap().push(m);
    }
    fn on_closed(&self, code: Option<u16>, reason: String) {
        self.closed.lock().unwrap().push((code, reason));
    }
}
impl Seen {
    fn hold(&self, on: bool) {
        *self.shut.lock().unwrap() = on;
        self.opened.notify_all();
    }
    fn frames(&self) -> Vec<Value> {
        self.messages
            .lock()
            .unwrap()
            .iter()
            .filter_map(|m| match m {
                SocketMessage::Text { text } => serde_json::from_str(text).ok(),
                SocketMessage::Binary { .. } => None,
            })
            .collect()
    }
    fn closed(&self) -> Vec<(Option<u16>, String)> {
        self.closed.lock().unwrap().clone()
    }
}

/// A terminal driven over a second `/ws-json`: text both ways, on both transports.
#[tokio::test(flavor = "multi_thread")]
async fn a_socket_carries_frames_both_ways_and_closes_once() {
    for via in BOTH {
        let r = rig(via).await;
        let seen = Arc::new(Seen::default());
        let s = r
            .client
            .open_socket(
                "/ws-json".into(),
                vec![],
                SocketOptions::default(),
                seen.clone(),
            )
            .await
            .unwrap();
        assert_eq!(s.state(), SocketState::Open);
        until("the first shell", || {
            seen.frames()
                .iter()
                .any(|f| f["payload"]["frame"] == "shell")
        })
        .await;
        let cwd = r.daemon_dir.path().join("demo-root");
        let send = |payload: Value| {
            s.send_text(
                json!({"protocol_version": 2, "request_id": 7, "payload": payload}).to_string(),
            )
            .unwrap()
        };
        send(
            json!({"frame": "terminal_open", "terminal_id": "t", "cwd": cwd.to_string_lossy(),
                    "cols": 80, "rows": 24}),
        );
        until("the terminal's answer", || {
            seen.frames()
                .iter()
                .any(|f| f["request_id"] == 7 && f["payload"]["frame"] == "terminal_snapshot_data")
        })
        .await;
        s.close(None);
        until("closed", || !seen.closed().is_empty()).await;
        assert_eq!(s.state(), SocketState::Closed);
        assert!(matches!(
            s.send_text("x".into()),
            Err(ClientError::InvalidState { .. })
        ));
        tokio::time::sleep(Duration::from_millis(100)).await;
        assert_eq!(seen.closed(), [(Some(1000), String::new())], "{via:?} once");
    }
}

/// The browser stream says why it ends with its own codes; the query reaches it.
#[tokio::test(flavor = "multi_thread")]
async fn the_close_code_of_the_daemon_reaches_the_app() {
    for via in BOTH {
        let r = rig(via).await;
        let seen = Arc::new(Seen::default());
        let _s = r
            .client
            .open_socket(
                "/api/preview-stream/ws".into(),
                vec![QueryItem {
                    name: "tabId".into(),
                    value: "no such tab".into(),
                }],
                SocketOptions::default(),
                seen.clone(),
            )
            .await
            .unwrap();
        until("closed", || !seen.closed().is_empty()).await;
        // 4404: the tab is gone. 4500: this machine has no browser.
        let code = seen.closed()[0].0;
        assert!(matches!(code, Some(4404 | 4500)), "{via:?} {code:?}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_refused_upgrade_is_an_error_of_the_typed_calls() {
    let r = rig(support::rig::Via::Direct).await;
    let open = |c: &Arc<FondationClient>, path: &str| {
        let (c, path) = (c.clone(), path.to_string());
        async move {
            c.open_socket(
                path,
                vec![],
                SocketOptions::default(),
                Arc::new(Seen::default()),
            )
            .await
            .map(|_| ())
        }
    };
    assert!(matches!(
        open(&r.client, "/api/no-such-socket").await,
        Err(ClientError::Server { .. })
    ));
    assert!(matches!(
        open(&r.client, "ws://127.0.0.1:1/x").await,
        Err(ClientError::Server { code: 400, .. })
    ));
    let d = tempfile::tempdir().unwrap();
    let (c, ..) = new_client(d.path());
    let _ = c
        .attach(
            r.daemon_url.clone(),
            Some("not-the-token-0123456789".into()),
        )
        .await;
    assert!(matches!(
        open(&c, "/ws-json").await,
        Err(ClientError::Unauthorized)
    ));
}

#[tokio::test(flavor = "multi_thread")]
async fn sockets_end_with_the_daemon_they_belong_to() {
    for via in BOTH {
        let r = rig(via).await;
        let seen = Arc::new(Seen::default());
        let s = r
            .client
            .open_socket(
                "/ws-json".into(),
                vec![],
                SocketOptions::default(),
                seen.clone(),
            )
            .await
            .unwrap();
        let _ = r.client.attach("http://127.0.0.1:1".into(), None).await;
        until("closed by the move", || !seen.closed().is_empty()).await;
        assert_eq!(seen.closed()[0].0, None, "{via:?}");
        assert_eq!(s.state(), SocketState::Closed);
    }
    // Dropping the client says the end too.
    let r = rig(support::rig::Via::Direct).await;
    let seen = Arc::new(Seen::default());
    let _s = r
        .client
        .open_socket(
            "/ws-json".into(),
            vec![],
            SocketOptions::default(),
            seen.clone(),
        )
        .await
        .unwrap();
    drop(r);
    until("closed by the drop", || !seen.closed().is_empty()).await;
}

/// 400 pictures of 64 KiB numbered in their first bytes, a text every 100, then a close.
async fn pictures(mut ws: WebSocket) {
    for n in 0..400u32 {
        if n % 100 == 0 {
            let _ = ws.send(Message::Text(format!("text {n}").into())).await;
        }
        let mut b = vec![0u8; 64 * 1024];
        b[..4].copy_from_slice(&n.to_be_bytes());
        if ws.send(Message::Binary(b.into())).await.is_err() {
            return;
        }
    }
    let _ = ws
        .send(Message::Close(Some(CloseFrame {
            code: 4001,
            reason: "that was all".into(),
        })))
        .await;
}

async fn slow_app(rule: SlowRule) -> (Arc<Seen>, u64) {
    let app = axum::Router::new().route(
        "/api/pictures",
        axum::routing::get(|ws: WebSocketUpgrade| async move { ws.on_upgrade(pictures) }),
    );
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move {
        let _ = axum::serve(l, app).await;
    });
    let d = tempfile::tempdir().unwrap();
    let (c, ..) = new_client(d.path());
    let _ = c.attach(url, None).await;
    let seen = Arc::new(Seen::default());
    seen.hold(true);
    let s = c
        .open_socket(
            "/api/pictures".into(),
            vec![],
            SocketOptions {
                slow_rule: Some(rule),
                max_queued: Some(8),
            },
            seen.clone(),
        )
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(1500)).await;
    seen.hold(false);
    until("the end", || !seen.closed().is_empty()).await;
    assert_eq!(seen.closed(), [(Some(4001), "that was all".to_string())]);
    let dropped = s.dropped();
    (seen, dropped)
}

fn numbers(seen: &Seen) -> Vec<u32> {
    seen.messages
        .lock()
        .unwrap()
        .iter()
        .filter_map(|m| match m {
            SocketMessage::Binary { data } => {
                Some(u32::from_be_bytes(data[..4].try_into().unwrap()))
            }
            SocketMessage::Text { .. } => None,
        })
        .collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn an_app_that_makes_the_daemon_wait_gets_everything_in_order() {
    let (seen, dropped) = slow_app(SlowRule::Wait).await;
    assert_eq!(dropped, 0);
    assert_eq!(numbers(&seen), (0..400).collect::<Vec<_>>());
}

#[tokio::test(flavor = "multi_thread")]
async fn an_app_that_wants_the_newest_picture_loses_only_old_ones() {
    let (seen, dropped) = slow_app(SlowRule::DropOldestBinary).await;
    let got = numbers(&seen);
    assert!(dropped > 0);
    assert_eq!(got.len() as u64 + dropped, 400);
    assert!(got.windows(2).all(|w| w[0] < w[1]), "in order");
    assert_eq!(got.last(), Some(&399), "the newest is there");
    let texts = seen
        .messages
        .lock()
        .unwrap()
        .iter()
        .filter(|m| matches!(m, SocketMessage::Text { .. }))
        .count();
    assert_eq!(texts, 4, "texts are never dropped");
}
