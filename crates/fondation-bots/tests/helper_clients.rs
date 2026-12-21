//! The Computer helper is a Mac app: its clients are tested on Unix only.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;

use fondation_bots::BotWorkspace;
use fondation_bots::computer::*;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

fn fake() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/support/fake_computer_helper.py")
}

fn req(tool: &str, args: Value) -> HelperRequest {
    HelperRequest {
        id: format!("r-{tool}"),
        token: String::new(),
        tool: tool.into(),
        args,
        workspace: BotWorkspace::Session,
    }
}

fn process_client(dir: &tempfile::TempDir, script: Value) -> ProcessHelperClient {
    let s = dir.path().join("script.json");
    std::fs::write(&s, script.to_string()).unwrap();
    ProcessHelperClient::spawn_with_env(
        &fake(),
        vec![
            ("FAKE_HELPER_SCRIPT".into(), s.display().to_string()),
            (
                "FAKE_HELPER_LOG".into(),
                dir.path().join("log.jsonl").display().to_string(),
            ),
        ],
    )
    .unwrap()
}

#[tokio::test]
async fn process_client_round_trips_a_tool_call() {
    let dir = tempfile::tempdir().unwrap();
    let c = process_client(&dir, json!({}));
    let resp = c.call(req("ax_tree", json!({"app": "x"}))).await.unwrap();
    assert!(resp.ok);
    assert!(resp.screenshot_jpeg_b64.is_some());
    assert!(resp.thumb_jpeg_b64.is_some());
    let log = std::fs::read_to_string(dir.path().join("log.jsonl")).unwrap();
    assert!(log.contains("ax_tree"));
    assert!(!log.contains("token"));
}

/// The real helper binary serves JSON lines on stdin and stdout only with `--stdio`; without
/// it, it starts in socket mode and never reads stdin.
#[tokio::test]
async fn process_client_starts_the_helper_in_stdio_mode() {
    let dir = tempfile::tempdir().unwrap();
    let c = process_client(&dir, json!({}));
    let resp = c.call(req("fake_argv", json!({}))).await.unwrap();
    assert_eq!(resp.result.unwrap()["argv"], json!(["--stdio"]));
}

#[tokio::test]
async fn process_client_maps_error_codes() {
    let dir = tempfile::tempdir().unwrap();
    let c = process_client(&dir, json!({"locked": true}));
    assert_eq!(
        c.call(req("click", json!({}))).await.unwrap_err(),
        HelperError::ScreenLocked
    );

    let dir = tempfile::tempdir().unwrap();
    let c = process_client(&dir, json!({}));
    c.call(req(CONTROL_SET_STOPPED, json!({"stopped": true})))
        .await
        .unwrap();
    assert_eq!(
        c.call(req("click", json!({}))).await.unwrap_err(),
        HelperError::Stopped
    );
    let st = status(&c).await.unwrap();
    assert!(st.stopped && st.running);

    let dir = tempfile::tempdir().unwrap();
    let c = process_client(&dir, json!({"takeoverAfter": 1}));
    c.call(req("click", json!({}))).await.unwrap();
    assert_eq!(
        c.call(req("click", json!({}))).await.unwrap_err(),
        HelperError::UserTookControl
    );
}

#[tokio::test]
async fn process_client_inspects_elements() {
    let dir = tempfile::tempdir().unwrap();
    let c = process_client(
        &dir,
        json!({"frontmostApp": "com.apple.TextEdit", "screen": [1440.0, 900.0],
               "elements": {"e1": {"app": "com.apple.TextEdit", "role": "AXTextField",
                                    "frame": [1.0, 2.0, 3.0, 4.0]}}}),
    );
    let r = inspect(&c, "ax_press", &json!({"elementId": "e1"}))
        .await
        .unwrap();
    assert_eq!(r.element_role.as_deref(), Some("AXTextField"));
    assert_eq!(r.element_frame, Some([1.0, 2.0, 3.0, 4.0]));
    assert_eq!(r.screen_size, Some([1440.0, 900.0]));
    assert_eq!(r.frontmost_app.as_deref(), Some("com.apple.TextEdit"));
}

#[tokio::test]
async fn process_client_respawns_after_exit() {
    let dir = tempfile::tempdir().unwrap();
    let c = process_client(&dir, json!({}));
    c.call(req("ax_tree", json!({}))).await.unwrap();
    let err = c.call(req("fake_exit", json!({}))).await.unwrap_err();
    assert!(matches!(err, HelperError::HelperUnavailable(_)));
    assert!(c.call(req("ax_tree", json!({}))).await.unwrap().ok);
}

#[tokio::test]
async fn process_client_recovers_after_a_dropped_call() {
    let dir = tempfile::tempdir().unwrap();
    let c = process_client(&dir, json!({"delayMs": {"type": 1000}}));
    // The caller gives up mid-call (its MCP request went away): the call future is dropped.
    let cut = tokio::time::timeout(
        std::time::Duration::from_millis(200),
        c.call(req("type", json!({"text": "abc"}))),
    )
    .await;
    assert!(cut.is_err());
    // The next calls get their own replies, never the late one of the dropped call.
    let st = status(&c).await.unwrap();
    assert!(st.running);
    let resp = c.call(req("click", json!({}))).await.unwrap();
    assert_eq!(resp.id, "r-click");
}

/// A helper that writes one stray line before its very first reply (marker file), then
/// answers every request in turn.
const STRAY_HELPER: &str = r#"#!/usr/bin/env python3
import json, os, sys
mark = os.environ["STRAY_MARK"]
for raw in sys.stdin:
    req = json.loads(raw)
    if not os.path.exists(mark):
        open(mark, "w").close()
        sys.stdout.write(json.dumps({"id": "stray", "ok": True, "result": {}}) + "\n")
    sys.stdout.write(json.dumps({"id": req["id"], "ok": True, "result": {}}) + "\n")
    sys.stdout.flush()
"#;

#[tokio::test]
async fn process_client_drops_a_child_that_answers_out_of_turn() {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("stray-helper");
    std::fs::write(&bin, STRAY_HELPER).unwrap();
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    let c = ProcessHelperClient::spawn_with_env(
        &bin,
        vec![(
            "STRAY_MARK".into(),
            dir.path().join("mark").display().to_string(),
        )],
    )
    .unwrap();
    let err = c.call(req("ax_tree", json!({}))).await.unwrap_err();
    assert!(matches!(err, HelperError::Protocol(_)), "{err:?}");
    // The out-of-turn child is gone: later calls are not off by one.
    for tool in ["click", "type", "key"] {
        assert_eq!(
            c.call(req(tool, json!({}))).await.unwrap().id,
            format!("r-{tool}")
        );
    }
}

#[test]
fn socket_client_writes_owner_only_token() {
    let dir = tempfile::tempdir().unwrap();
    let tok = dir.path().join("sub/computer.token");
    SocketHelperClient::new(dir.path().join("s.sock"), &tok).unwrap();
    let mode = std::fs::metadata(&tok).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600);
    let dmode = std::fs::metadata(tok.parent().unwrap())
        .unwrap()
        .permissions()
        .mode()
        & 0o777;
    assert_eq!(dmode, 0o700);
    let t = std::fs::read_to_string(&tok).unwrap();
    assert_eq!(t.len(), 64);
    assert!(t.bytes().all(|b| b.is_ascii_hexdigit()));
}

#[tokio::test]
async fn socket_client_sends_token_and_reads_reply() {
    let dir = tempfile::tempdir().unwrap();
    let sock = dir.path().join("c.sock");
    let tok = dir.path().join("c.token");
    let client = SocketHelperClient::new(sock.clone(), &tok).unwrap();
    let listener = tokio::net::UnixListener::bind(&sock).unwrap();
    let tok2 = tok.clone();
    let server = tokio::spawn(async move {
        let (s, _) = listener.accept().await.unwrap();
        let (r, mut w) = s.into_split();
        let mut line = String::new();
        BufReader::new(r).read_line(&mut line).await.unwrap();
        let req: HelperRequest = serde_json::from_str(&line).unwrap();
        assert_eq!(req.token, std::fs::read_to_string(&tok2).unwrap());
        let resp = json!({"id": req.id, "ok": false,
            "error": {"code": "not_found", "message": "gone"}});
        w.write_all(format!("{resp}\n").as_bytes()).await.unwrap();
    });
    let err = client.call(req("ax_press", json!({}))).await.unwrap_err();
    assert_eq!(err, HelperError::NotFound("gone".into()));
    server.await.unwrap();
}

#[tokio::test]
async fn missing_socket_is_helper_unavailable() {
    let dir = tempfile::tempdir().unwrap();
    let c = SocketHelperClient::new(dir.path().join("none.sock"), &dir.path().join("t")).unwrap();
    let err = c.call(req("ax_tree", json!({}))).await.unwrap_err();
    assert!(matches!(err, HelperError::HelperUnavailable(_)));
}

#[tokio::test]
async fn env_selects_process_client() {
    let dir = tempfile::tempdir().unwrap();
    let c = helper_client_from(Some(fake().display().to_string()), dir.path());
    assert!(c.call(req("ax_tree", json!({}))).await.unwrap().ok);

    let c = helper_client_with(None, dir.path().join("x.sock"), &dir.path().join("x.token"));
    assert!(dir.path().join("x.token").exists());
    assert!(matches!(
        c.call(req("ax_tree", json!({}))).await.unwrap_err(),
        HelperError::HelperUnavailable(_)
    ));
}

#[test]
fn protocol_matches_interface_lines() {
    let lines = [
        r#"{"id":"r1","token":"abc","tool":"ax_press","args":{"app":"com.apple.TextEdit","elementId":"e1"},"workspace":{"kind":"session"}}"#,
        r#"{"id":"r1","ok":true,"result":{"a":1},"screenshotJpegB64":"AAAA","durationMs":42}"#,
        r#"{"id":"r1","ok":false,"error":{"code":"screen_locked","message":"locked"}}"#,
    ];
    let want: Vec<Value> = lines
        .iter()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    let a: HelperRequest = serde_json::from_str(lines[0]).unwrap();
    let b: HelperResponse = serde_json::from_str(lines[1]).unwrap();
    let c: HelperResponse = serde_json::from_str(lines[2]).unwrap();
    assert_eq!(serde_json::to_value(&a).unwrap(), want[0]);
    assert_eq!(serde_json::to_value(&b).unwrap(), want[1]);
    assert_eq!(serde_json::to_value(&c).unwrap(), want[2]);
    assert_eq!(
        HelperError::from_body(c.error.as_ref().unwrap()).code(),
        "screen_locked"
    );
}

/// A daemon with its own `--data-dir` writes its token there, never in another daemon's folder.
#[tokio::test]
async fn socket_client_token_follows_the_data_dir() {
    let a = tempfile::tempdir().unwrap();
    let b = tempfile::tempdir().unwrap();
    let _ca = helper_client_from(None, a.path());
    let before = std::fs::read(a.path().join("computer.token")).unwrap();
    let _cb = helper_client_from(None, b.path());
    assert!(b.path().join("computer.token").exists());
    assert_eq!(
        std::fs::read(a.path().join("computer.token")).unwrap(),
        before
    );
}
