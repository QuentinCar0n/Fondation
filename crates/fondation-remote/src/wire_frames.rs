//! One request frame of the binary WebSocket (`WireFrame`), answered with one response frame.
//! Frames the socket loop in `lib.rs` does not handle itself land here.

use std::sync::Arc;

use fondation_protocol::{
    FramePayload, OrchestrationCommand, PROTOCOL_VERSION, WireFrame, negotiate_protocol,
};

use crate::{
    FondationRuntime, bots_team_host, connection_scopes, thread_handoff, workspace_folder,
};

/// What `api_dispatch` refuses before `dispatch`, for the `Dispatch` frame: a socket client gets
/// no more than the HTTP route gives (connection scopes, the read-only team room, project
/// folder moves, threads handed off to another environment).
fn dispatch_refusal(rt: &FondationRuntime, cmd: &OrchestrationCommand) -> Option<String> {
    if let Some((_, message)) = connection_scopes::refusal(cmd) {
        return Some(message);
    }
    if let Some(message) = bots_team_host::room_write_refusal(rt, cmd) {
        return Some(message);
    }
    workspace_folder::move_refusal(rt, cmd)
        .or_else(|| thread_handoff::send_refusal(rt, cmd))
        .map(|(_, message)| message)
}

pub(crate) async fn handle_single_frame(rt: &Arc<FondationRuntime>, frame: WireFrame) -> WireFrame {
    let req_id = frame.request_id;
    // The answer to a `Hello` carries the negotiated version; every other answer, ours.
    let mut protocol_version = PROTOCOL_VERSION;
    let payload = match frame.payload {
        FramePayload::Hello {
            protocol_version: client,
            ..
        } => match negotiate_protocol(client) {
            Ok(v) => {
                protocol_version = v;
                FramePayload::Welcome {
                    environment: rt.descriptor(),
                    // The grant the HTTP routes and the `Dispatch` frame enforce: the paired
                    // client's scopes (kept from the upgrade request, `local_guard::keep_auth`),
                    // else the listener's (`FONDATION_CONNECTION_SCOPES`, see `connection_scopes`).
                    granted_scopes: connection_scopes::granted(),
                }
            }
            Err((code, message)) => FramePayload::Error {
                code: code.into(),
                message,
            },
        },
        FramePayload::Ping { nonce } => FramePayload::Pong { nonce },
        FramePayload::GetShell => match crate::store_reads::shell(rt.core()).await {
            Ok(snapshot) => FramePayload::Shell { snapshot },
            Err(message) => FramePayload::Error {
                code: "store".into(),
                message,
            },
        },
        FramePayload::Dispatch { envelope } => match dispatch_refusal(rt, &envelope.command) {
            Some(message) => FramePayload::Error {
                code: "forbidden".into(),
                message,
            },
            None => match rt.dispatch(envelope) {
                Ok(receipt) => FramePayload::Receipt { receipt },
                Err(e) => FramePayload::Error {
                    code: "dispatch".into(),
                    message: e,
                },
            },
        },
        FramePayload::GetThreadPage {
            thread_id,
            before_ordinal,
            limit,
        } => match crate::store_reads::thread_page(rt.core(), thread_id, before_ordinal, limit)
            .await
        {
            Ok(page) => FramePayload::ThreadPage { page },
            Err(message) => FramePayload::Error {
                code: "not_found".into(),
                message,
            },
        },
        // REL1: a thread without a folder on disk has an empty diff, never the diff of the
        // daemon's own directory.
        FramePayload::GetDiff { thread_id } => match rt.existing_thread_dir(&thread_id) {
            None => FramePayload::Diff { files: vec![] },
            Some(cwd) => {
                let git = Arc::clone(&rt.git);
                match tokio::task::spawn_blocking(move || git.workspace_diff(&cwd)).await {
                    Ok(Ok(files)) => FramePayload::Diff { files },
                    _ => FramePayload::Diff { files: vec![] },
                }
            }
        },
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
        // A frame `connection_scopes::gate_frame` refused: its answer.
        FramePayload::Error { code, message } => FramePayload::Error { code, message },
        FramePayload::Unknown => {
            tracing::debug!("wire_frame_unknown");
            FramePayload::Error {
                code: "unsupported_frame".into(),
                message: concat!(
                    "This request needs a newer Fondation on the ",
                    fondation_platform::host_word!(),
                    "."
                )
                .into(),
            }
        }
        _ => FramePayload::Pong { nonce: 0 },
    };
    WireFrame {
        protocol_version,
        request_id: req_id,
        payload,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{CommandEnvelope, MIN_PROTOCOL_VERSION, OrchestrationCommand};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;

    fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(dir).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    async fn answer(rt: &Arc<FondationRuntime>, payload: FramePayload) -> WireFrame {
        let frame = WireFrame {
            protocol_version: PROTOCOL_VERSION,
            request_id: Some(1),
            payload,
        };
        handle_single_frame(rt, frame).await
    }

    fn hello(version: u16) -> FramePayload {
        FramePayload::Hello {
            client_name: "test".into(),
            protocol_version: version,
            resume_seq: None,
        }
    }

    fn error_code(frame: &WireFrame) -> &str {
        match &frame.payload {
            FramePayload::Error { code, .. } => code,
            other => panic!("expected an error frame, got {other:?}"),
        }
    }

    #[tokio::test]
    async fn hello_negotiates_the_protocol_version() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());

        let ok = answer(&rt, hello(MIN_PROTOCOL_VERSION)).await;
        match &ok.payload {
            FramePayload::Welcome { granted_scopes, .. } => {
                assert_eq!(granted_scopes, &connection_scopes::granted())
            }
            other => panic!("expected a welcome, got {other:?}"),
        }
        assert_eq!(ok.protocol_version, MIN_PROTOCOL_VERSION);

        let newer = answer(&rt, hello(PROTOCOL_VERSION + 1)).await;
        assert_eq!(error_code(&newer), "protocol_too_new");

        if MIN_PROTOCOL_VERSION > 0 {
            let older = answer(&rt, hello(MIN_PROTOCOL_VERSION - 1)).await;
            assert_eq!(error_code(&older), "protocol_too_old");
        }
    }

    #[tokio::test]
    async fn unknown_frames_and_commands_get_a_typed_refusal() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());

        let frame = answer(&rt, FramePayload::Unknown).await;
        assert_eq!(error_code(&frame), "unsupported_frame");

        let cmd = answer(
            &rt,
            FramePayload::Dispatch {
                envelope: CommandEnvelope {
                    idempotency_key: "k1".into(),
                    command: OrchestrationCommand::Unsupported,
                },
            },
        )
        .await;
        match &cmd.payload {
            FramePayload::Error { message, .. } => {
                assert!(message.contains("unsupported_command"), "{message}")
            }
            other => panic!("expected an error frame, got {other:?}"),
        }
    }
}
