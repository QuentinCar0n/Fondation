//! Scopes granted to the HTTP connection (T3 `useEnvironmentScope`, `AuthScope`).
//!
//! T3 hides or disables actions a paired connection may not take: "This connection cannot respond to
//! approvals." (orchestration:operate), "This connection cannot submit answers.", "This connection
//! cannot change source control." (source-control:write), "This connection cannot read host files."
//! (filesystem:read). A scoped pairing (`/api/pair/scoped`) mints a ticket with those scopes, but no transport redeems
//! it yet (the QUIC listener that was meant to is gone); the local HTTP listener has no per-client token, so its grant is set for the whole
//! listener by `FONDATION_CONNECTION_SCOPES` (groups of the "Create link" checklist, as
//! `settings_extras::scopes_for`, or exact scope names such as `orchestration:read`). Unset means all.
//!
//! - `GET /api/connection/scopes`: `{ "scopes": ["orchestration:read", ...] }`.
//! - `refusal(command)`: 403 for a dispatched command the grant does not cover, on
//!   `/api/dispatch` and on the WebSocket `Dispatch` frame alike. The `Welcome` frame announces
//!   the same grant.

use std::sync::Arc;

use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use fondation_protocol::{AuthScope, OrchestrationCommand};
use serde_json::{Value, json};

use crate::FondationRuntime;

fn parse(raw: &str) -> Vec<AuthScope> {
    let mut out = crate::settings_extras::scopes_for(raw);
    for name in raw.split(',').map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(s) = AuthScope::ALL.iter().find(|s| s.as_str() == name)
            && !out.contains(s)
        {
            out.push(*s);
        }
    }
    out
}

/// Scopes of the HTTP listener.
pub fn granted() -> Vec<AuthScope> {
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

/// The scope a dispatched command needs, when it is not plain reading.
fn needed(command: &OrchestrationCommand) -> Option<(AuthScope, &'static str)> {
    match command {
        OrchestrationCommand::RespondApproval { .. } => Some((
            AuthScope::OrchestrationOperate,
            "This connection cannot respond to approvals.",
        )),
        OrchestrationCommand::RespondUserInput { .. }
        | OrchestrationCommand::DismissUserInput { .. } => Some((
            AuthScope::OrchestrationOperate,
            "This connection cannot submit answers.",
        )),
        _ => None,
    }
}

pub fn refusal(command: &OrchestrationCommand) -> Option<(StatusCode, String)> {
    let (scope, message) = needed(command)?;
    (!has(scope)).then(|| (StatusCode::FORBIDDEN, message.to_string()))
}

async fn api_scopes() -> Json<Value> {
    let scopes: Vec<&str> = granted().iter().map(|s| s.as_str()).collect();
    Json(json!({ "scopes": scopes }))
}

pub fn connection_scopes_router() -> Router<Arc<FondationRuntime>> {
    Router::new().route("/api/connection/scopes", get(api_scopes))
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
        assert!(needed(&cmd).is_none());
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
