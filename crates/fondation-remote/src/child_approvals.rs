//! [threads-A] T3 ChildThreadApprovals (apps/mobile ChildThreadApprovals.tsx, client-runtime
//! `childThreadApprovalsAtom`): approvals waiting in the thread's descendants, answered from the
//! parent ("Approval from <title>").

use std::collections::HashSet;
use std::sync::Arc;

use axum::body::Bytes;
use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_orchestrator::OrchestratorState;
use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, OrchestrationCommand, TurnItem, TurnItemKind,
};
use serde::{Deserialize, Serialize};

use crate::FondationRuntime;

#[derive(Debug, Serialize)]
pub struct ChildApproval {
    pub thread_id: String,
    pub title: String,
    pub item: TurnItem,
}

/// Open approval requests of every descendant of `thread_id`, oldest first.
pub fn child_approvals(state: &OrchestratorState, thread_id: &str) -> Vec<ChildApproval> {
    let mut family: HashSet<String> = HashSet::from([thread_id.to_string()]);
    // Children before grandchildren: grow until no new descendant appears (depth capped like T3's 64).
    for _ in 0..64 {
        let before = family.len();
        for t in state.threads.values() {
            if t.parent_thread_id
                .as_ref()
                .is_some_and(|p| family.contains(p))
            {
                family.insert(t.id.clone());
            }
        }
        if family.len() == before {
            break;
        }
    }
    family.remove(thread_id);
    let mut out: Vec<ChildApproval> = state
        .open_requests
        .values()
        .filter(|item| family.contains(&item.thread_id))
        .filter(|item| {
            matches!(
                &item.kind,
                TurnItemKind::ApprovalRequest { decision: None, .. }
            )
        })
        .filter_map(|item| {
            let t = state.threads.get(&item.thread_id)?;
            Some(ChildApproval {
                thread_id: t.id.clone(),
                title: t.title.clone(),
                item: item.clone(),
            })
        })
        .collect();
    out.sort_by_key(|c| (c.item.created_at_ms, c.item.id.clone()));
    out
}

async fn api_child_approvals(
    State(rt): State<Arc<FondationRuntime>>,
    Path(thread_id): Path<String>,
) -> Result<Json<Vec<ChildApproval>>, (StatusCode, String)> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(child_approvals(&state, &thread_id)))
}

#[derive(Deserialize)]
struct Decision {
    /// "accept" | "acceptForSession" | "decline" (T3 ProviderApprovalDecision).
    decision: String,
}

/// Answer from the parent. `FONDATION_TEST_CHILD_APPROVAL_FAIL=1` (test hook) fails without a
/// message, so the client shows T3's "Failed to submit approval decision."
async fn api_respond(
    State(rt): State<Arc<FondationRuntime>>,
    Path((thread_id, request_id)): Path<(String, String)>,
    Json(body): Json<Decision>,
) -> Result<StatusCode, (StatusCode, Bytes)> {
    if std::env::var("FONDATION_TEST_CHILD_APPROVAL_FAIL").is_ok_and(|v| v == "1") {
        return Err((StatusCode::INTERNAL_SERVER_ERROR, Bytes::new()));
    }
    let decision = match body.decision.as_str() {
        "accept" => ApprovalDecision::ApproveOnce,
        "acceptForSession" => ApprovalDecision::ApproveSession,
        "decline" => ApprovalDecision::Deny { feedback: None },
        _ => {
            return Err((
                StatusCode::BAD_REQUEST,
                Bytes::from_static(b"Unknown approval decision."),
            ));
        }
    };
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("child_apr_{request_id}"),
        command: OrchestrationCommand::RespondApproval {
            thread_id,
            request_id,
            decision,
        },
    })
    .map(|_| StatusCode::NO_CONTENT)
    .map_err(|e| (StatusCode::BAD_REQUEST, Bytes::from(e)))
}

pub fn child_approvals_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route(
            "/api/threads/{thread_id}/child-approvals",
            get(api_child_approvals),
        )
        .route(
            "/api/threads/{thread_id}/child-approvals/{request_id}",
            post(api_respond),
        )
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_store::FondationStore;

    fn create(id: &str, parent: Option<&str>) -> OrchestrationCommand {
        OrchestrationCommand::CreateThread {
            thread_id: id.into(),
            project_id: "p1".into(),
            title: format!("Thread {id}"),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: parent.map(Into::into),
            link_origin: None,
            is_side_chat: false,
        }
    }

    fn approval(thread: &str, req: &str) -> OrchestrationCommand {
        OrchestrationCommand::ProviderRequestOpened {
            thread_id: thread.into(),
            run_id: format!("run_{thread}"),
            item: TurnItem {
                id: format!("itm_{req}"),
                thread_id: thread.into(),
                run_id: format!("run_{thread}"),
                ordinal: 5,
                created_at_ms: 10,
                updated_at_ms: 10,
                kind: TurnItemKind::ApprovalRequest {
                    request_id: req.into(),
                    title: "Run tests".into(),
                    command: Some("cargo test".into()),
                    hook_digest: None,
                    subagent_name: None,
                    decision: None,
                    preview_path: None,
                    preview_target: None,
                },
            },
        }
    }

    /// A turn on `thread`: a request card opens only in a live run.
    fn start(thread: &str) -> OrchestrationCommand {
        OrchestrationCommand::SendTurn {
            thread_id: thread.into(),
            run_id: format!("run_{thread}"),
            text: "go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
            model_options: None,
            sender: None,
        }
    }

    #[test]
    fn lists_open_approvals_of_descendants_only() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(&dir.path().join("db")).unwrap();
        let cmds = vec![
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "F".into(),
                root_path: "/tmp/f".into(),
            },
            create("par", None),
            create("kid", Some("par")),
            create("grand", Some("kid")),
            create("other", None),
            start("kid"),
            start("grand"),
            start("other"),
            start("par"),
            approval("kid", "apr_kid"),
            approval("grand", "apr_grand"),
            approval("other", "apr_other"),
            approval("par", "apr_par"),
        ];
        for (i, cmd) in cmds.into_iter().enumerate() {
            let st = store.load_orchestrator_state().unwrap();
            let d = fondation_orchestrator::decide(&st, cmd, 1).unwrap();
            store.commit_decision(&format!("k{i}"), &d, 1).unwrap();
        }
        let st = store.load_orchestrator_state().unwrap();
        let mut got: Vec<(String, String)> = child_approvals(&st, "par")
            .into_iter()
            .map(|c| (c.thread_id, c.title))
            .collect();
        got.sort();
        assert_eq!(
            got,
            vec![
                ("grand".into(), "Thread grand".into()),
                ("kid".into(), "Thread kid".into())
            ]
        );
        assert_eq!(child_approvals(&st, "kid").len(), 1);
        assert!(child_approvals(&st, "other").is_empty());
    }
}
