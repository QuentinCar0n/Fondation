//! Scopes granted to the HTTP connection (T3 `useEnvironmentScope`, `AuthScope`).
//!
//! T3 hides or disables actions a paired connection may not take: "This connection cannot respond to
//! approvals." (orchestration:operate), "This connection cannot submit answers.", "This connection
//! cannot change source control." (source-control:write), "This connection cannot read host files."
//! (filesystem:read). A scoped pairing (`/api/pair/scoped`) mints a ticket with those scopes; the
//! device redeems it for a client token (`local_guard::client_pairing`), and every request that
//! carries that token is granted the client's scopes. Other requests (loopback without a bearer,
//! the API token, the tunnel) get the listener's grant, `FONDATION_CONNECTION_SCOPES` (groups of
//! the "Create link" checklist, as `settings_extras::scopes_for`, or exact scope names such as
//! `orchestration:read`). Unset means all.
//!
//! - `GET /api/connection/scopes`: `{ "scopes": ["orchestration:read", ...] }`, the caller's grant.
//! - `refusal(command)`: 403 for a dispatched command the grant does not cover, on
//!   `/api/dispatch` and on the WebSocket `Dispatch` frame alike. Every command changes state, so
//!   every one needs `orchestration:operate`. The `Welcome` frame announces the same grant.
//! - `gate_frame(payload)`: the WebSocket terminal frames need the terminal scopes.

use std::sync::Arc;

use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use fondation_protocol::{AuthScope, FramePayload, OrchestrationCommand};
use serde_json::{Value, json};

use crate::CoreRuntime;

fn parse(raw: &str) -> Vec<AuthScope> {
    let mut out = scopes_for(raw);
    for name in raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(s) = AuthScope::ALL.iter().find(|s| s.as_str() == name)
            && !out.contains(s)
        {
            out.push(*s);
        }
    }
    out
}

/// Scopes of the request in progress: the paired client's, else the HTTP listener's.
pub fn granted() -> Vec<AuthScope> {
    if let Some(client) = crate::server::local_guard::current_client() {
        return client.scopes.clone();
    }
    granted_from(std::env::var("FONDATION_CONNECTION_SCOPES").ok().as_deref())
}

/// The grant for a `FONDATION_CONNECTION_SCOPES` value: unset or blank means all scopes.
fn granted_from(raw: Option<&str>) -> Vec<AuthScope> {
    match raw {
        Some(raw) if !raw.trim().is_empty() => parse(raw),
        _ => AuthScope::ALL.to_vec(),
    }
}

pub fn has(scope: AuthScope) -> bool {
    granted().contains(&scope)
}

/// What a dispatched command needs. Every command changes state.
fn needed(command: &OrchestrationCommand) -> Option<(AuthScope, &'static str)> {
    use OrchestrationCommand as C;
    Some(match command {
        C::RespondApproval { .. } => (
            AuthScope::OrchestrationOperate,
            "This connection cannot respond to approvals.",
        ),
        C::RespondUserInput { .. } | C::DismissUserInput { .. } => (
            AuthScope::OrchestrationOperate,
            "This connection cannot submit answers.",
        ),
        C::SendTurn { .. }
        | C::QueueTurn { .. }
        | C::SteerRun { .. }
        | C::ContinueWithAccount { .. } => (
            AuthScope::OrchestrationOperate,
            "This connection cannot send messages.",
        ),
        _ => (
            AuthScope::OrchestrationOperate,
            "This connection can only read threads.",
        ),
    })
}

/// Commands only the daemon itself sends (provider and checkpoint events). A paired client never
/// may, whatever its scopes.
fn daemon_only(command: &OrchestrationCommand) -> bool {
    use OrchestrationCommand as C;
    matches!(
        command,
        C::CompactionCompleted { .. }
            | C::CompactionFailed { .. }
            | C::CheckpointRestored { .. }
            | C::WorktreeRelocated { .. }
            | C::WorktreeBound { .. }
            | C::ProviderSessionBound { .. }
            | C::ProviderTurnStarted { .. }
            | C::ProviderSteerDelivered { .. }
            | C::SteerUndelivered { .. }
            | C::ProviderItemUpserted { .. }
            | C::ProviderRequestOpened { .. }
            | C::ProviderTurnCompleted { .. }
            | C::ProviderUsageLimited { .. }
            | C::ProviderTurnFailed { .. }
            | C::CheckpointCaptured { .. }
    )
}

pub fn refusal(command: &OrchestrationCommand) -> Option<(StatusCode, String)> {
    if daemon_only(command) && crate::server::local_guard::current_client().is_some() {
        return Some((
            StatusCode::FORBIDDEN,
            "This connection cannot send this command.".into(),
        ));
    }
    let (scope, message) = needed(command)?;
    (!has(scope)).then(|| (StatusCode::FORBIDDEN, message.to_string()))
}

/// A WebSocket request frame the grant does not cover becomes the error frame to answer with
/// (`wire_frames` echoes it); any other frame is returned as it is.
pub fn gate_frame(payload: FramePayload) -> FramePayload {
    let need = match &payload {
        FramePayload::TerminalOpen { .. }
        | FramePayload::TerminalInput { .. }
        | FramePayload::TerminalResize { .. }
        | FramePayload::TerminalClose { .. } => Some((
            AuthScope::TerminalOperate,
            "This connection cannot use terminals.",
        )),
        FramePayload::GetTerminalSnapshot { .. } | FramePayload::SubscribeCommandOutput { .. } => {
            Some((
                AuthScope::TerminalRead,
                "This connection cannot read terminals.",
            ))
        }
        _ => None,
    };
    match need {
        Some((scope, message)) if !has(scope) => FramePayload::Error {
            code: "forbidden".into(),
            message: message.into(),
        },
        _ => payload,
    }
}

async fn api_scopes() -> Json<Value> {
    let scopes: Vec<&str> = granted().iter().map(|s| s.as_str()).collect();
    Json(json!({ "scopes": scopes }))
}

pub fn connection_scopes_router() -> Router<Arc<CoreRuntime>> {
    Router::new().route("/api/connection/scopes", get(api_scopes))
}

/// Scopes behind T3's "Create link" permission checklist.
pub fn scopes_for(names: &str) -> Vec<AuthScope> {
    let mut out = Vec::new();
    for n in names.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        let add: &[AuthScope] = match n {
            "read-only" => &[
                AuthScope::OrchestrationRead,
                AuthScope::DiagnosticsRead,
                AuthScope::AccessRead,
                AuthScope::FilesystemRead,
                AuthScope::TerminalRead,
            ],
            "threads" => &[
                AuthScope::OrchestrationRead,
                AuthScope::OrchestrationOperate,
                AuthScope::ReviewWrite,
            ],
            "terminals" => &[AuthScope::TerminalRead, AuthScope::TerminalOperate],
            "files" => &[AuthScope::FilesystemRead, AuthScope::FilesystemWrite],
            "source-control" => &[AuthScope::SourceControlWrite],
            "settings" => &[
                AuthScope::SettingsWrite,
                AuthScope::ProvidersManage,
                AuthScope::EnvironmentMaintain,
            ],
            "preview" => &[AuthScope::PreviewOperate],
            "access" => &[AuthScope::AccessRead, AuthScope::AccessWrite],
            "all" => AuthScope::ALL,
            _ => &[],
        };
        for s in add {
            if !out.contains(s) {
                out.push(*s);
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn groups_and_exact_names_parse() {
        let s = parse("read-only");
        assert!(s.contains(&AuthScope::OrchestrationRead));
        assert!(!s.contains(&AuthScope::OrchestrationOperate));
        let s = parse("orchestration:read,source-control:write");
        assert_eq!(
            s,
            vec![AuthScope::OrchestrationRead, AuthScope::SourceControlWrite]
        );
        assert!(parse("nonsense").is_empty());
        assert_eq!(granted_from(None), AuthScope::ALL.to_vec());
        assert_eq!(granted_from(Some("  ")), AuthScope::ALL.to_vec());
        assert!(!granted_from(Some("read-only")).contains(&AuthScope::OrchestrationOperate));
    }

    #[test]
    fn approvals_need_operate() {
        let cmd = OrchestrationCommand::CancelRun {
            thread_id: "t".into(),
            reason: "x".into(),
        };
        assert_eq!(
            needed(&cmd).map(|n| n.0),
            Some(AuthScope::OrchestrationOperate)
        );
        let cmd = OrchestrationCommand::RespondUserInput {
            thread_id: "t".into(),
            request_id: "r".into(),
            answer: "a".into(),
            attachments: vec![],
            answers: Default::default(),
        };
        assert_eq!(
            needed(&cmd).map(|n| n.0),
            Some(AuthScope::OrchestrationOperate)
        );
    }
}
