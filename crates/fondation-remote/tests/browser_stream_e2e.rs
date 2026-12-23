//! Agent browser end to end: MCP `preview_*` against a local login page with a fake captcha,
//! the intervention card, a multi-field secret card, the `/api/preview-stream` viewer (frames and
//! input), and the agent/viewer control handoff. Skipped when the host has no Chromium.

mod app_auth;

use std::sync::Arc;
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

const THREAD: &str = "t_browser";

/// Data directory of each test server, by `host:port`, so helpers send its API token (SEC1).
static DIRS: std::sync::Mutex<Vec<(String, std::path::PathBuf)>> =
    std::sync::Mutex::new(Vec::new());

fn dir_of(host: &str) -> std::path::PathBuf {
    let dirs = DIRS.lock().unwrap();
    dirs.iter().find(|(h, _)| h == host).unwrap().1.clone()
}

/// An HTTP client with the API token of the server at `host`.
fn client(host: &str) -> reqwest::Client {
    app_auth::http(&dir_of(host))
}

async fn spawn_server() -> (String, tempfile::TempDir, Arc<FondationRuntime>) {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    rt.dispatch(CommandEnvelope {
        idempotency_key: "p".into(),
        command: OrchestrationCommand::CreateProject {
            project_id: "p_b".into(),
            name: "B".into(),
            root_path: dir.path().display().to_string(),
        },
    })
    .unwrap();
    rt.dispatch(CommandEnvelope {
        idempotency_key: "t".into(),
        command: OrchestrationCommand::CreateThread {
            thread_id: THREAD.into(),
            project_id: "p_b".into(),
            title: "Browser".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    })
    .unwrap();
    let host = format!("127.0.0.1:{port}");
    DIRS.lock()
        .unwrap()
        .push((host.clone(), rt.store.data_dir().to_path_buf()));
    (host, dir, rt)
}

/// Static server for the browser crate's fixtures on an OS-assigned loopback port (above 20000).
async fn serve_fixtures() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../fondation-browser/tests/fixtures");
    tokio::spawn(async move {
        while let Ok((mut sock, _)) = listener.accept().await {
            let root = root.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 8192];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let path = req
                    .split_whitespace()
                    .nth(1)
                    .unwrap_or("/")
                    .trim_start_matches('/')
                    .to_string();
                let body = std::fs::read(root.join(&path)).unwrap_or_default();
                let head = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = sock.write_all(head.as_bytes()).await;
                let _ = sock.write_all(&body).await;
            });
        }
    });
    port
}

async fn mcp(host: &str, tool: &str, args: Value) -> Result<Value, String> {
    let r: Value = client(host)
        .post(format!("http://{host}/mcp"))
        .json(&json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": { "name": tool, "arguments": args } }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    if let Some(e) = r.get("error") {
        return Err(e["message"].as_str().unwrap_or("").to_string());
    }
    Ok(serde_json::from_str(r["result"]["content"][0]["text"].as_str().unwrap()).unwrap())
}

async fn timeline(host: &str) -> Vec<Value> {
    let r: Value = reqwest::get(format!("http://{host}/api/threads/{THREAD}?limit=200"))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    r["items"].as_array().cloned().unwrap_or_default()
}

async fn wait_item(host: &str, pred: impl Fn(&Value) -> bool) -> Value {
    for _ in 0..100 {
        if let Some(i) = timeline(host).await.into_iter().find(|i| pred(i)) {
            return i;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("timeline item never appeared");
}

/// Stops the server's browser at the end, also after a failure, as the daemon does when it stops:
/// on Windows a runtime waits for the browser's output to close.
struct StopBrowsers;

impl Drop for StopBrowsers {
    fn drop(&mut self) {
        fondation_browser::stop_all_browsers();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn agent_browser_intervention_secret_stream_and_handoff() {
    let _stop = StopBrowsers;
    if fondation_browser::find_browser().is_none() {
        eprintln!("no Chromium on this host; skipping");
        return;
    }
    #[cfg(windows)]
    if fondation_browser::find_browser().is_some_and(|b| b.kind == "edge")
        && fondation_platform::service::check_account().is_err()
    {
        eprintln!("skipped: Edge does not start for a service account");
        return;
    }
    let (host, _dir, _rt) = spawn_server().await;
    let pages = serve_fixtures().await;

    // 1. The agent opens the login page in a server browser tab.
    let st = mcp(&host, "preview_open", json!({ "thread_id": THREAD, "url": format!("http://127.0.0.1:{pages}/login.html"), "width": 600, "height": 700 })).await.unwrap();
    let tab = st["tabId"].as_str().unwrap().to_string();
    assert_eq!(st["control"]["owner"], "agent");
    let listed: Value = reqwest::get(format!("http://{host}/api/preview"))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(listed[0]["headless"], true);
    assert_eq!(listed[0]["thread_id"], THREAD);

    // 2. EXTRA Fondation: the intervention card lands in the timeline.
    let card = wait_item(&host, |i| i["kind"]["type"] == "browser_intervention").await;
    let reasons = card["kind"]["reasons"].to_string();
    assert!(
        reasons.contains("captcha") && reasons.contains("password"),
        "{reasons}"
    );
    assert_eq!(card["kind"]["status"], "pending");
    assert_eq!(card["kind"]["tab_id"], tab.as_str());
    let pending: Value = reqwest::get(format!("http://{host}/api/preview-stream/interventions"))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(pending[0]["thread_id"], THREAD);

    // 3. preview_snapshot / act / status / evaluate / resize / appearance.
    let snap = mcp(&host, "preview_snapshot", json!({ "tabId": tab }))
        .await
        .unwrap();
    assert!(snap["accessibilityTree"].to_string().contains("textbox"));
    assert!(
        snap["screenshot"]["url"]
            .as_str()
            .unwrap()
            .starts_with("/api/assets/")
    );
    mcp(
        &host,
        "preview_act",
        json!({ "tabId": tab, "action": "type", "selector": "#user", "text": "ada@example.com" }),
    )
    .await
    .unwrap();
    let ev = mcp(
        &host,
        "preview_evaluate",
        json!({ "tabId": tab, "expression": "document.getElementById('user').value" }),
    )
    .await
    .unwrap();
    assert_eq!(ev["value"], "ada@example.com");
    let rs = mcp(
        &host,
        "preview_resize",
        json!({ "tabId": tab, "mode": "preset", "preset": "iphone-12-pro" }),
    )
    .await
    .unwrap();
    assert_eq!(rs["viewport"]["width"], 390);
    mcp(
        &host,
        "preview_set_appearance",
        json!({ "tabId": tab, "colorScheme": "light" }),
    )
    .await
    .unwrap();
    let st = mcp(&host, "preview_status", json!({ "thread_id": THREAD }))
        .await
        .unwrap();
    assert_eq!(st["tabId"], tab.as_str());

    // 4. Multi-field secret card: the agent waits, the user answers.
    let h2 = host.clone();
    let asking = tokio::spawn(async move {
        mcp(
            &h2,
            "request_secret",
            json!({
                "thread_id": THREAD,
                "label": "Local Test sign-in",
                "reason": "The page at http://127.0.0.1 asks for a password.",
                "url": "http://127.0.0.1/login",
                "fields": [{ "name": "password", "label": "Password" }, { "name": "note", "label": "Note", "secret": false }],
                "timeoutMs": 30000
            }),
        )
        .await
    });
    let sc = wait_item(&host, |i| i["kind"]["type"] == "secret_request").await;
    assert_eq!(sc["kind"]["fields"].as_array().unwrap().len(), 2);
    assert_eq!(sc["kind"]["url"], "http://127.0.0.1/login");
    assert_eq!(sc["kind"]["status"], "pending");
    let rid = sc["kind"]["request_id"].as_str().unwrap().to_string();
    let client = client(&host);
    let url = format!("http://{host}/api/threads/{THREAD}/requests/{rid}/secret");
    // One value for a two-field card: fields_mismatch.
    let bad = client
        .post(&url)
        .json(&json!({ "answer": { "type": "save", "secret": "x" } }))
        .send()
        .await
        .unwrap();
    assert_eq!(bad.status(), 409);
    assert_eq!(
        bad.json::<Value>().await.unwrap()["reason"],
        "fields_mismatch"
    );
    let ok = client
        .post(&url)
        .json(&json!({ "answer": { "type": "save", "values": { "password": "pw-ZZTOP-123", "note": "hello" } } }))
        .send()
        .await
        .unwrap();
    assert!(ok.status().is_success());
    let res = asking.await.unwrap().unwrap();
    assert_eq!(res["status"], "saved");
    let pw_ref = res["secretRefs"]["password"].as_str().unwrap().to_string();
    // A second answer is refused.
    let again = client
        .post(&url)
        .json(&json!({ "answer": { "type": "decline" } }))
        .send()
        .await
        .unwrap();
    assert_eq!(
        again.json::<Value>().await.unwrap()["reason"],
        "already_answered"
    );
    // The value never reaches the timeline.
    let saved = wait_item(&host, |i| {
        i["kind"]["type"] == "secret_request" && i["kind"]["status"] == "saved"
    })
    .await;
    assert_eq!(saved["kind"]["answered"], true);
    // Asked outside any turn: the thread goes back to idle once answered (no stuck "running").
    let th: Value = reqwest::get(format!("http://{host}/api/threads/{THREAD}?limit=1"))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(
        th["thread"]["run_state"]["kind"], "idle",
        "{}",
        th["thread"]["run_state"]
    );
    assert!(
        !serde_json::to_string(&timeline(&host).await)
            .unwrap()
            .contains("pw-ZZTOP-123")
    );
    // The agent types it through the secretRef, once.
    let typed = mcp(
        &host,
        "preview_act",
        json!({ "tabId": tab, "action": "type", "selector": "#pass", "secretRef": pw_ref }),
    )
    .await
    .unwrap();
    assert_eq!(typed["secret"], true);
    let reuse = mcp(
        &host,
        "preview_act",
        json!({ "tabId": tab, "action": "type", "selector": "#pass", "secretRef": pw_ref }),
    )
    .await
    .unwrap_err();
    assert!(reuse.contains("already used"), "{reuse}");

    // Where the captcha widget is, before the human takes over.
    let at = mcp(&host, "preview_evaluate", json!({ "tabId": tab, "expression": "(() => { const r = document.getElementById('captcha').getBoundingClientRect(); return [r.left + 20, r.top + r.height / 2]; })()" })).await.unwrap();
    let (cx, cy) = (
        at["value"][0].as_f64().unwrap(),
        at["value"][1].as_f64().unwrap(),
    );

    // 5. The iPhone opens the stream: frames, viewport, control.
    let ws_url = format!(
        "ws://{host}/api/preview-stream/ws?threadId={THREAD}&tabId={tab}&maxWidth=780&maxHeight=1688&viewer=ios:test"
    );
    let (mut ws, _) = tokio_tungstenite::connect_async(app_auth::ws(&ws_url, &dir_of(&host)))
        .await
        .unwrap();
    let mut got_frame = false;
    let mut got_viewport = false;
    let mut controller = String::new();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !(got_frame && got_viewport && !controller.is_empty())
        && tokio::time::Instant::now() < deadline
    {
        match tokio::time::timeout(Duration::from_secs(2), ws.next()).await {
            Ok(Some(Ok(Message::Binary(b)))) => {
                assert_eq!(&b[..2], &[0xFF, 0xD8]);
                got_frame = true;
                ws.send(Message::Text(r#"{"type":"ack"}"#.into()))
                    .await
                    .unwrap();
            }
            Ok(Some(Ok(Message::Text(t)))) => {
                let v: Value = serde_json::from_str(&t).unwrap();
                if v["type"] == "viewport" {
                    got_viewport = true;
                }
                if v["type"] == "control" {
                    controller = v["controller"].as_str().unwrap().into();
                }
            }
            _ => {}
        }
    }
    assert!(got_frame && got_viewport);
    assert_eq!(controller, "agent");

    async fn next_control(
        ws: &mut tokio_tungstenite::WebSocketStream<
            tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
        >,
    ) -> String {
        loop {
            match tokio::time::timeout(Duration::from_secs(5), ws.next())
                .await
                .expect("control message")
            {
                Some(Ok(Message::Text(t))) => {
                    let v: Value = serde_json::from_str(&t).unwrap();
                    if v["type"] == "control" {
                        return v["controller"].as_str().unwrap().into();
                    }
                }
                Some(Ok(Message::Binary(_))) => {
                    ws.send(Message::Text(r#"{"type":"ack"}"#.into()))
                        .await
                        .unwrap();
                }
                other => panic!("stream ended: {other:?}"),
            }
        }
    }

    // 6. Take control: the agent is refused while the human drives.
    ws.send(Message::Text(r#"{"type":"takeControl"}"#.into()))
        .await
        .unwrap();
    assert_eq!(next_control(&mut ws).await, "you");
    let refused = mcp(
        &host,
        "preview_act",
        json!({ "tabId": tab, "action": "click", "selector": "#submit" }),
    )
    .await
    .unwrap_err();
    assert_eq!(
        refused,
        "A human controls this browser tab. Wait until they release control."
    );

    // 7. The human solves the captcha through stream input (a real mouse click on the page).
    for action in ["down", "up"] {
        let m = json!({ "type": "mouse", "action": action, "x": cx, "y": cy, "button": "left", "buttons": if action == "down" { 1 } else { 0 }, "clickCount": 1, "modifiers": 0 });
        ws.send(Message::Text(m.to_string().into())).await.unwrap();
    }
    tokio::time::sleep(Duration::from_millis(400)).await;

    // 8. Release control: the agent continues.
    ws.send(Message::Text(r#"{"type":"releaseControl"}"#.into()))
        .await
        .unwrap();
    assert_eq!(next_control(&mut ws).await, "unclaimed");
    let solved = mcp(
        &host,
        "preview_evaluate",
        json!({ "tabId": tab, "expression": "document.getElementById('box').textContent" }),
    )
    .await
    .unwrap();
    assert_eq!(
        solved["value"], "\u{2713}",
        "the stream click reached the page"
    );
    mcp(
        &host,
        "preview_act",
        json!({ "tabId": tab, "action": "click", "selector": "#submit" }),
    )
    .await
    .unwrap();
    mcp(
        &host,
        "preview_wait_for",
        json!({ "tabId": tab, "selector": "#ok", "timeoutMs": 5000 }),
    )
    .await
    .unwrap();

    // 9. The intervention card resolves once the page no longer asks for anything.
    let resolved = wait_item(&host, |i| {
        i["kind"]["type"] == "browser_intervention" && i["kind"]["status"] == "resolved"
    })
    .await;
    assert_eq!(resolved["kind"]["tab_id"], tab.as_str());
    let pending: Value = reqwest::get(format!("http://{host}/api/preview-stream/interventions"))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(pending.as_array().unwrap().len(), 0);

    // 10. Recording, then close (the stream gets 4404).
    if fondation_browser::find_ffmpeg().is_some() {
        mcp(&host, "preview_recording_start", json!({ "tabId": tab }))
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(300)).await;
        let art = mcp(&host, "preview_recording_stop", json!({ "tabId": tab }))
            .await
            .unwrap();
        assert_eq!(art["mimeType"], "video/webm");
        let _ = std::fs::remove_file(art["path"].as_str().unwrap());
    }
    mcp(&host, "fondation_preview_close", json!({ "tabId": tab }))
        .await
        .unwrap();
    let closed = tokio::time::timeout(Duration::from_secs(5), async {
        while let Some(Ok(m)) = ws.next().await {
            if let Message::Close(Some(f)) = m {
                return u16::from(f.code);
            }
        }
        0
    })
    .await
    .unwrap_or(0);
    assert_eq!(closed, 4404);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn secret_decline_and_timeout_notes() {
    let (host, _dir, _rt) = spawn_server().await;
    let h2 = host.clone();
    let asking = tokio::spawn(async move {
        mcp(
            &h2,
            "request_secret",
            json!({ "thread_id": THREAD, "label": "Token", "reason": "API" }),
        )
        .await
    });
    let sc = wait_item(&host, |i| i["kind"]["type"] == "secret_request").await;
    let rid = sc["kind"]["request_id"].as_str().unwrap();
    client(&host)
        .post(format!(
            "http://{host}/api/threads/{THREAD}/requests/{rid}/secret"
        ))
        .json(&json!({ "answer": { "type": "decline" } }))
        .send()
        .await
        .unwrap();
    let res = asking.await.unwrap().unwrap();
    assert_eq!(res["status"], "declined");
    assert!(
        res["note"]
            .as_str()
            .unwrap()
            .starts_with("The user declined.")
    );
    wait_item(&host, |i| {
        i["kind"]["type"] == "secret_request" && i["kind"]["status"] == "declined"
    })
    .await;

    let timed = mcp(&host, "request_secret", json!({ "thread_id": THREAD, "label": "Code", "reason": "2FA", "timeoutMs": 1000, "delivery": "file" })).await.unwrap();
    assert_eq!(timed["status"], "timed_out");
    // A bad url is refused before any card.
    assert!(
        mcp(
            &host,
            "request_secret",
            json!({ "thread_id": THREAD, "label": "x", "url": "javascript:alert(1)" })
        )
        .await
        .is_err()
    );
}
