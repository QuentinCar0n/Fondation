//! [threads-A] ChildThreadApprovals (apps/mobile ChildThreadApprovals.tsx, client-runtime
//! `childThreadApprovalsAtom`): approvals waiting in the thread's descendants, answered from the
//! parent ("Approval from <title>"). For the main chat (#28) every other chat counts as one.

use std::collections::HashSet;
use std::sync::Arc;

use axum::body::Bytes;
use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_orchestrator::OrchestratorState;
use fondation_protocol::main_chat::MAIN_CHAT_ID;
use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, OrchestrationCommand, TurnItem, TurnItemKind,
};
use serde::{Deserialize, Serialize};

use crate::CoreRuntime;

#[derive(Debug, Serialize)]
pub struct ChildApproval {
    pub thread_id: String,
    pub title: String,
    pub item: TurnItem,
}

/// Open approval requests of every descendant of `thread_id`, oldest first.
pub fn child_approvals(state: &OrchestratorState, thread_id: &str) -> Vec<ChildApproval> {
    child_requests_where(state, thread_id, |kind| {
        matches!(kind, TurnItemKind::ApprovalRequest { decision: None, .. })
    })
}

/// #12: every open request of the descendants (approvals, questions, secrets, feedback), so a
/// coordinator chat shows its sub-agents' questions too, answered in place.
pub fn child_requests(state: &OrchestratorState, thread_id: &str) -> Vec<ChildApproval> {
    child_requests_where(state, thread_id, |kind| {
        matches!(
            kind,
            TurnItemKind::ApprovalRequest { decision: None, .. }
                | TurnItemKind::UserInputRequest { answer: None, .. }
                | TurnItemKind::SecretRequest {
                    answered: false,
                    ..
                }
                | TurnItemKind::FeedbackRequest { response: None, .. }
        )
    })
}

/// Every descendant of `thread_id`, without it.
fn descendants(state: &OrchestratorState, thread_id: &str) -> HashSet<String> {
    let mut family: HashSet<String> = HashSet::from([thread_id.to_string()]);
    // Children before grandchildren: grow until no new descendant appears (depth capped at 64).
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
    family
}

fn child_requests_where(
    state: &OrchestratorState,
    thread_id: &str,
    keep: impl Fn(&TurnItemKind) -> bool,
) -> Vec<ChildApproval> {
    let family = if thread_id == MAIN_CHAT_ID {
        // The main chat (#28) answers for every chat, whoever started it.
        let mut all: HashSet<String> = state.threads.keys().cloned().collect();
        all.remove(MAIN_CHAT_ID);
        all
    } else {
        descendants(state, thread_id)
    };
    let mut out: Vec<ChildApproval> = state
        .open_requests
        .values()
        .filter(|item| family.contains(&item.thread_id))
        .filter(|item| keep(&item.kind))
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
    State(rt): State<Arc<CoreRuntime>>,
    Path(thread_id): Path<String>,
) -> Result<Json<Vec<ChildApproval>>, (StatusCode, String)> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(child_approvals(&state, &thread_id)))
}

async fn api_child_requests(
    State(rt): State<Arc<CoreRuntime>>,
    Path(thread_id): Path<String>,
) -> Result<Json<Vec<ChildApproval>>, (StatusCode, String)> {
    let state = rt
        .store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    Ok(Json(child_requests(&state, &thread_id)))
}

#[derive(Deserialize)]
struct Decision {
    /// "accept" | "acceptForSession" | "acceptAlways" (secret cards) | "decline".
    decision: String,
}

/// Answer from the parent. `FONDATION_TEST_CHILD_APPROVAL_FAIL=1` (test hook) fails without a
/// message, so the client shows "Failed to submit approval decision."
async fn api_respond(
    State(rt): State<Arc<CoreRuntime>>,
    Path((thread_id, request_id)): Path<(String, String)>,
    Json(body): Json<Decision>,
) -> Result<StatusCode, (StatusCode, Bytes)> {
    if std::env::var("FONDATION_TEST_CHILD_APPROVAL_FAIL").is_ok_and(|v| v == "1") {
        return Err((StatusCode::INTERNAL_SERVER_ERROR, Bytes::new()));
    }
    let decision = match body.decision.as_str() {
        "accept" => ApprovalDecision::ApproveOnce,
        "acceptForSession" => ApprovalDecision::ApproveSession,
        "acceptAlways" => ApprovalDecision::ApproveAlways,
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

pub fn child_approvals_router() -> Router<Arc<CoreRuntime>> {
    Router::new()
        .route(
            "/api/threads/{thread_id}/child-approvals",
            get(api_child_approvals),
        )
        .route(
            "/api/threads/{thread_id}/child-approvals/{request_id}",
            post(api_respond),
        )
        .route(
            "/api/threads/{thread_id}/child-requests",
            get(api_child_requests),
        )
        .route(
            "/api/threads/{thread_id}/child-requests/{request_id}",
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

    /// #12: a coordinator chat lists its sub-agents' questions with their approvals.
    #[test]
    fn child_requests_add_the_questions_of_descendants() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(&dir.path().join("db")).unwrap();
        let question = OrchestrationCommand::ProviderRequestOpened {
            thread_id: "kid".into(),
            run_id: "run_kid".into(),
            item: TurnItem {
                id: "itm_q1".into(),
                thread_id: "kid".into(),
                run_id: "run_kid".into(),
                ordinal: 6,
                created_at_ms: 11,
                updated_at_ms: 11,
                kind: serde_json::from_value(serde_json::json!({
                    "type": "user_input_request", "request_id": "q1",
                    "prompt": "Which database?", "options": ["sqlite", "postgres"], "answer": null
                }))
                .unwrap(),
            },
        };
        let cmds = vec![
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "F".into(),
                root_path: "/tmp/f".into(),
            },
            create("par", None),
            create("kid", Some("par")),
            start("kid"),
            approval("kid", "apr_kid"),
            question,
        ];
        for (i, cmd) in cmds.into_iter().enumerate() {
            let st = store.load_orchestrator_state().unwrap();
            let d = fondation_orchestrator::decide(&st, cmd, 1).unwrap();
            store.commit_decision(&format!("k{i}"), &d, 1).unwrap();
        }
        let st = store.load_orchestrator_state().unwrap();
        assert_eq!(child_approvals(&st, "par").len(), 1, "approvals only");
        let all: Vec<String> = child_requests(&st, "par")
            .into_iter()
            .map(|c| c.item.id)
            .collect();
        assert_eq!(all, vec!["itm_apr_kid".to_string(), "itm_q1".into()]);
    }

    /// #28: the main chat lists the requests of chats it did not start, never its own.
    #[test]
    fn the_main_chat_lists_the_requests_of_every_chat() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(&dir.path().join("db")).unwrap();
        let cmds = vec![
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "F".into(),
                root_path: "/tmp/f".into(),
            },
            create(MAIN_CHAT_ID, None),
            create("a", None),
            create("b", None),
            create("b_kid", Some("b")),
            start("a"),
            start("b_kid"),
            start(MAIN_CHAT_ID),
            approval("a", "apr_a"),
            approval("b_kid", "apr_b_kid"),
            approval(MAIN_CHAT_ID, "apr_own"),
        ];
        for (i, cmd) in cmds.into_iter().enumerate() {
            let st = store.load_orchestrator_state().unwrap();
            let d = fondation_orchestrator::decide(&st, cmd, 1).unwrap();
            store.commit_decision(&format!("k{i}"), &d, 1).unwrap();
        }
        let st = store.load_orchestrator_state().unwrap();
        let ids: Vec<String> = child_requests(&st, MAIN_CHAT_ID)
            .into_iter()
            .map(|c| c.thread_id)
            .collect();
        assert_eq!(ids, vec!["a".to_string(), "b_kid".into()]);
        assert_eq!(child_approvals(&st, "b").len(), 1, "other chats unchanged");
    }
}
