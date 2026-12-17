//! One request frame of the binary WebSocket (`WireFrame`), answered with one response frame.
//! Frames the socket loop in `lib.rs` does not handle itself land here.

use std::sync::Arc;

use fondation_protocol::{AuthScope, FramePayload, PROTOCOL_VERSION, WireFrame};

use crate::FondationRuntime;

pub(crate) async fn handle_single_frame(rt: &Arc<FondationRuntime>, frame: WireFrame) -> WireFrame {
    let req_id = frame.request_id;
    let payload = match frame.payload {
        FramePayload::Hello { .. } => FramePayload::Welcome {
            environment: rt.descriptor(),
            granted_scopes: AuthScope::ALL.to_vec(),
        },
        FramePayload::Ping { nonce } => FramePayload::Pong { nonce },
        FramePayload::GetShell => match rt.store.get_shell_snapshot(rt.descriptor()) {
            Ok(snapshot) => FramePayload::Shell { snapshot },
            Err(e) => FramePayload::Error {
                code: "store".into(),
                message: e.to_string(),
            },
        },
        FramePayload::Dispatch { envelope } => match rt.dispatch(envelope) {
            Ok(receipt) => FramePayload::Receipt { receipt },
            Err(e) => FramePayload::Error {
                code: "dispatch".into(),
                message: e,
            },
        },
        FramePayload::GetThreadPage {
            thread_id,
            before_ordinal,
            limit,
        } => match rt.store.get_thread_page(&thread_id, before_ordinal, limit) {
            Ok(page) => FramePayload::ThreadPage { page },
            Err(e) => FramePayload::Error {
                code: "not_found".into(),
                message: e.to_string(),
            },
        },
        FramePayload::GetDiff { thread_id } => {
            let cwd = rt
                .resolve_thread_cwd(&thread_id)
                .unwrap_or_else(|| std::path::PathBuf::from("."));
            let git = Arc::clone(&rt.git);
            match tokio::task::spawn_blocking(move || git.workspace_diff(&cwd)).await {
                Ok(Ok(files)) => FramePayload::Diff { files },
                _ => FramePayload::Diff { files: vec![] },
            }
        }
        FramePayload::Search { query, limit } => match rt.store.search(&query, limit as usize) {
            Ok(hits) => FramePayload::SearchResults { hits },
            Err(e) => FramePayload::Error {
                code: "search".into(),
                message: e.to_string(),
            },
        },
        FramePayload::GetTerminalSnapshot { terminal_id } => match rt.pty.snapshot(&terminal_id) {
            Ok(snapshot) => FramePayload::TerminalSnapshotData { snapshot },
            Err(e) => FramePayload::Error {
                code: "pty".into(),
                message: e.to_string(),
            },
        },
        _ => FramePayload::Pong { nonce: 0 },
    };
    WireFrame {
        protocol_version: PROTOCOL_VERSION,
        request_id: req_id,
        payload,
    }
}
