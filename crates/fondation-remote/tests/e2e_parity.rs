use std::sync::Arc;
mod app_auth;

use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, FramePayload, InteractionMode, OrchestrationCommand,
    PROTOCOL_VERSION, RuntimeMode, WireFrame,
};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

async fn spawn_test_server() -> (String, tempfile::TempDir, Arc<FondationRuntime>) {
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
    tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    (format!("127.0.0.1:{port}"), dir, rt)
}

/// Waits for a state instead of a fixed pause: a loaded machine can need seconds.
async fn until(what: &str, mut ready: impl FnMut() -> bool) {
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    while !ready() {
        assert!(
            std::time::Instant::now() < deadline,
            "{what}: not reached in 30s"
        );
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

#[tokio::test]
async fn full_e2e_over_ws_mcp_pty_git_and_assets() {
    let (host_port, dir, rt) = spawn_test_server().await;
    let ws_bin_url = format!("ws://{host_port}/ws");
    let ws_json_url = format!("ws://{host_port}/ws-json");

    // 1. Binary WS (`rmp+zstd`) roundtrip: Hello + CreateProject + CreateThread + SendTurn (/plan /todo /html)
    let (mut ws_bin, _) =
        tokio_tungstenite::connect_async(app_auth::ws(&ws_bin_url, rt.store.data_dir()))
            .await
            .unwrap();
    let send_bin = |payload: FramePayload, req_id: u64| {
        WireFrame {
            protocol_version: PROTOCOL_VERSION,
            request_id: Some(req_id),
            payload,
        }
        .encode()
        .unwrap()
    };

    ws_bin
        .send(Message::Binary(
            send_bin(
                FramePayload::Hello {
                    client_name: "e2e-mac".into(),
                    protocol_version: PROTOCOL_VERSION,
                    resume_seq: None,
                },
                1,
            )
            .into(),
        ))
        .await
        .unwrap();

    // Expect Welcome
    let mut welcomed = false;
    while let Some(Ok(Message::Binary(bin))) = ws_bin.next().await {
        let f = WireFrame::decode(&bin).unwrap();
        if f.request_id == Some(1) {
            assert!(matches!(f.payload, FramePayload::Welcome { .. }));
            welcomed = true;
            break;
        }
    }
    assert!(welcomed);

    // 2. JSON WS (`/ws-json`) receives initial Shell push immediately
    let (mut ws_json, _) =
        tokio_tungstenite::connect_async(app_auth::ws(&ws_json_url, rt.store.data_dir()))
            .await
            .unwrap();
    let first_json = ws_json.next().await.unwrap().unwrap();
    match first_json {
        Message::Text(txt) => {
            let v: Value = serde_json::from_str(&txt).unwrap();
            assert_eq!(v["payload"]["frame"], "shell");
        }
        other => panic!("expected json text shell frame, got {other:?}"),
    }

    // 3. Create project + thread + run turn triggering Reasoning + Plan + Todo + HTML + Command + Assistant + Checkpoint
    rt.dispatch(CommandEnvelope {
        idempotency_key: "e2e_p1".into(),
        command: OrchestrationCommand::CreateProject {
            project_id: "p_e2e".into(),
            name: "E2E Repo".into(),
            root_path: dir.path().display().to_string(),
        },
    })
    .unwrap();

    rt.dispatch(CommandEnvelope {
        idempotency_key: "e2e_t1".into(),
        command: OrchestrationCommand::CreateThread {
            thread_id: "t_e2e".into(),
            project_id: "p_e2e".into(),
            title: "Full Parity Verification".into(),
            provider_instance_id: "replay".into(),
            model_id: Some("replay-v1".into()),
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Plan,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    })
    .unwrap();

    rt.dispatch(CommandEnvelope {
        idempotency_key: "e2e_turn1".into(),
        command: OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t_e2e".into(),
            run_id: "r_1".into(),
            text: "Build /plan /todo /html".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    })
    .unwrap();

    until("the first turn's cards", || {
        rt.store
            .get_thread_page("t_e2e", None, 50)
            .unwrap()
            .items
            .len()
            >= 7
    })
    .await;
    let page = rt.store.get_thread_page("t_e2e", None, 50).unwrap();
    assert!(
        page.items.len() >= 7,
        "expected rich multi-card timeline, got {}",
        page.items.len()
    );

    // 4. Interactive Approval flow (`/approve`) -> AwaitingInput -> RespondApproval -> Completed
    // Le tour précédent peut encore capturer son checkpoint git : on réessaie tant que le thread est occupé.
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    loop {
        match rt.dispatch(CommandEnvelope {
            idempotency_key: "e2e_turn_apr".into(),
            command: OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t_e2e".into(),
                run_id: "r_apr".into(),
                text: "Please /approve git push".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        }) {
            Ok(_) => break,
            Err(e)
                if e.to_string().contains("thread is busy")
                    && std::time::Instant::now() < deadline =>
            {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            Err(e) => panic!("send /approve turn: {e}"),
        }
    }
    until("the approval request", || {
        let st = rt.store.load_orchestrator_state().unwrap();
        !st.open_requests.is_empty() && st.threads["t_e2e"].pending_approvals == 1
    })
    .await;

    let st = rt.store.load_orchestrator_state().unwrap();
    let req_id = st
        .open_requests
        .keys()
        .next()
        .expect("approval request should be open")
        .clone();
    assert_eq!(st.threads["t_e2e"].pending_approvals, 1);

    rt.dispatch(CommandEnvelope {
        idempotency_key: "e2e_resp_apr".into(),
        command: OrchestrationCommand::RespondApproval {
            thread_id: "t_e2e".into(),
            request_id: req_id,
            decision: ApprovalDecision::ApproveOnce,
        },
    })
    .unwrap();
    until("the approval to close", || {
        let st = rt.store.load_orchestrator_state().unwrap();
        st.threads["t_e2e"].pending_approvals == 0
    })
    .await;
    let st_after = rt.store.load_orchestrator_state().unwrap();
    assert_eq!(st_after.threads["t_e2e"].pending_approvals, 0);

    // 5. Real PTY spawn, execute command, verify output lands in ScreenGrid snapshot
    rt.pty
        .open("term_e2e".into(), &dir.path().display().to_string(), 80, 24)
        .unwrap();
    // Enter is `\r` for a console (ConPTY on Windows), `\n` for a Unix tty as before. The
    // output line is the one that does not hold the command itself.
    let enter: &[u8] = if cfg!(windows) { b"\r" } else { b"\n" };
    rt.pty
        .write(
            "term_e2e",
            &[b"echo FONDATION_PTY_\"OK\"".as_slice(), enter].concat(),
        )
        .unwrap();
    until("the shell output", || {
        let snap = rt.pty.snapshot("term_e2e").unwrap();
        snap.lines
            .iter()
            .any(|l| l.contains("FONDATION_PTY_OK") && !l.contains("echo"))
    })
    .await;
    let snap = rt.pty.snapshot("term_e2e").unwrap();
    assert!(
        snap.lines
            .iter()
            .any(|l| l.contains("FONDATION_PTY_OK") && !l.contains("echo")),
        "PTY snapshot did not contain output: {:?}",
        snap.lines
    );
    rt.pty.close("term_e2e");

    // 6. Content-addressed BLAKE3 Asset store roundtrip
    let asset = rt
        .assets
        .put_bytes("screenshot.png", "image/png", b"PNGDATA123")
        .unwrap();
    assert_eq!(
        rt.assets.get_bytes(&asset.hash_blake3).unwrap(),
        b"PNGDATA123"
    );

    // 7. Diagnostics report & WAL reclaim
    let diag = rt.diagnostics();
    assert!(diag.total_events >= 10);
    rt.store.reclaim_space().unwrap();
}
