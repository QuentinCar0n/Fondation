//! The real `fondationd` binary is killed (SIGKILL) and restarted on the same port and data
//! directory while a `/ws-json` client follows it, the way the iOS and Mac apps do. After each
//! restart the client must get a shell snapshot holding everything that happened while it was
//! away, then live events again: nothing lost, nothing delivered twice, seq strictly rising.

use std::net::TcpListener;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use futures_util::StreamExt;
use serde_json::{Value, json};
use tokio_tungstenite::connect_async;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;

type Ws =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

struct Daemon {
    child: Option<Child>,
}

impl Daemon {
    fn start(dir: &Path, port: u16) -> Self {
        let child = Command::new(env!("CARGO_BIN_EXE_fondationd"))
            .arg("--data-dir")
            .arg(dir)
            .args(["up", "--port", &port.to_string()])
            .env("FONDATION_DIRECT_DISABLED", "1")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn fondationd");
        Daemon { child: Some(child) }
    }

    fn kill(&mut self) {
        if let Some(mut c) = self.child.take() {
            let _ = c.kill(); // SIGKILL: no graceful shutdown, like a crash
            let _ = c.wait();
        }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        self.kill();
    }
}

async fn wait_ready(http: &reqwest::Client, base: &str) {
    let t0 = Instant::now();
    while t0.elapsed() < Duration::from_secs(20) {
        if let Ok(r) = http.get(format!("{base}/api/shell")).send().await
            && r.status().is_success()
        {
            return;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    panic!("daemon never became ready");
}

async fn create_project(http: &reqwest::Client, base: &str, name: &str, root: &Path) {
    let body = json!({
        "idempotency_key": format!("k_{}", uuid::Uuid::new_v4()),
        "command": {
            "type": "create_project",
            "project_id": format!("prj_{}", &uuid::Uuid::new_v4().simple().to_string()[..8]),
            "name": name,
            "root_path": root.to_string_lossy(),
        }
    });
    let r = http
        .post(format!("{base}/api/dispatch"))
        .json(&body)
        .send()
        .await
        .expect("dispatch");
    assert!(r.status().is_success(), "dispatch {}", r.status());
}

/// Next JSON frame's payload, skipping pings and frames other than shell / event_delta.
async fn next_payload(ws: &mut Ws) -> Value {
    loop {
        let msg = tokio::time::timeout(Duration::from_secs(10), ws.next())
            .await
            .expect("no frame within 10 s")
            .expect("stream ended")
            .expect("ws error");
        if let Message::Text(t) = msg {
            let v: Value = serde_json::from_str(&t).unwrap();
            let p = v["payload"].clone();
            if matches!(p["frame"].as_str(), Some("shell" | "event_delta")) {
                return p;
            }
        }
    }
}

fn project_names(shell: &Value) -> Vec<String> {
    shell["snapshot"]["projects"]
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|p| p["name"].as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default()
}

/// Reads frames until the delta announcing project `name`; returns its seq and checks that
/// no other delta for the same project shows up twice.
async fn expect_project_delta(ws: &mut Ws, name: &str, seen: &mut Vec<u64>) -> u64 {
    loop {
        let p = next_payload(ws).await;
        if p["frame"] != "event_delta" {
            continue;
        }
        let seq = p["seq"].as_u64().expect("seq");
        if let Some(&last) = seen.last() {
            assert!(
                seq > last,
                "seq went from {last} to {seq}: duplicate or reordered event"
            );
        }
        seen.push(seq);
        let ev = &p["event"];
        if ev["type"] == "project_upserted" && ev.to_string().contains(name) {
            return seq;
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ws_clients_resume_after_daemon_kill_without_gaps_or_duplicates() {
    let dir = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let port = free_port();
    let base = format!("http://127.0.0.1:{port}");
    let ws_url = format!("ws://127.0.0.1:{port}/ws-json");
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .build()
        .unwrap();

    let mut daemon = Daemon::start(dir.path(), port);
    wait_ready(&http, &base).await;
    // Writes and WebSocket upgrades need the API token, even on loopback (SEC1), as the apps
    // send it. The daemon wrote it at start; it stays the same across restarts.
    let token = std::fs::read_to_string(dir.path().join("api-token")).unwrap();
    let auth = format!("Bearer {}", token.trim());
    let mut headers = reqwest::header::HeaderMap::new();
    headers.insert(reqwest::header::AUTHORIZATION, auth.parse().unwrap());
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .default_headers(headers)
        .build()
        .unwrap();
    let ws_req = || {
        let mut req = ws_url.as_str().into_client_request().unwrap();
        req.headers_mut()
            .insert("authorization", auth.parse().unwrap());
        req
    };
    let (mut ws, _) = connect_async(ws_req()).await.unwrap();
    let first = next_payload(&mut ws).await;
    assert_eq!(
        first["frame"], "shell",
        "a new stream starts with a snapshot"
    );

    let mut seen_seqs = Vec::new();
    create_project(&http, &base, "before-any-restart", root.path()).await;
    expect_project_delta(&mut ws, "before-any-restart", &mut seen_seqs).await;

    let mut reconnect_ms = Vec::new();
    for i in 0..3 {
        daemon.kill();
        // The client notices: its stream ends (or errors) instead of hanging.
        let ended = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                match ws.next().await {
                    None | Some(Err(_)) | Some(Ok(Message::Close(_))) => break,
                    Some(Ok(_)) => {}
                }
            }
        })
        .await;
        assert!(
            ended.is_ok(),
            "restart {i}: a killed daemon left the stream hanging"
        );

        let t0 = Instant::now();
        daemon = Daemon::start(dir.path(), port);
        wait_ready(&http, &base).await;
        // Happens while the client is still away: it must not be lost.
        let missed = format!("while-away-{i}");
        create_project(&http, &base, &missed, root.path()).await;

        let (new_ws, _) = connect_async(ws_req()).await.unwrap();
        ws = new_ws;
        reconnect_ms.push(t0.elapsed().as_millis() as u64);
        let snap = next_payload(&mut ws).await;
        assert_eq!(
            snap["frame"], "shell",
            "restart {i}: resubscribe starts with a snapshot"
        );
        let names = project_names(&snap);
        assert!(
            names.contains(&missed),
            "restart {i}: event during the outage lost: {names:?}"
        );
        let unique: std::collections::HashSet<_> = names.iter().collect();
        assert_eq!(
            unique.len(),
            names.len(),
            "restart {i}: duplicated project {names:?}"
        );

        // And live events flow again, exactly once, with rising seq (it persists across restarts).
        let live = format!("after-restart-{i}");
        create_project(&http, &base, &live, root.path()).await;
        expect_project_delta(&mut ws, &live, &mut seen_seqs).await;
    }
    eprintln!("daemon restart to resubscribed stream (ms): {reconnect_ms:?}");
}
