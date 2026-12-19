//! "Merge back to source" (T3 `thread.merge_back`, iOS Git controls menu item with the subtitle
//! "Bring this thread's latest turn into its source").
//!
//! T3 offers it on a fork (`lineage.relationshipToParent == "fork"`) once its latest run has
//! finished and no newer run is active. The command is a context transfer, not a git merge: the
//! fork's latest turn (prompt and answer) goes to the source thread, whose next turn receives it,
//! and the client then opens the source thread. Fondation does the same with a fork thread
//! (`link_origin == "fork"`, `parent_thread_id` = source):
//!
//! - `GET /api/threads/{id}/merge-back`: `{ available, target_thread_id, target_title, run_id,
//!   reason }`.
//! - `POST /api/threads/{id}/merge-back` `{ run_id? }`: writes a notice in the source thread
//!   ("Merged back from <fork>") and keeps the turn text under `merge_back_context:<source>`;
//!   the source's next turn gets it in front of its prompt (`take_context`). A run merges once.
//!
//! Nothing touches git or the files: the worktree and branches stay as they are.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::get;
use axum::{Json, Router};
use fondation_protocol::{
    CommandEnvelope, OrchestrationCommand, ThreadSummary, TurnItem, TurnItemKind,
};
use fondation_store::FondationStore;
use serde::{Deserialize, Serialize};

use crate::{FondationRuntime, now_ms, timeline};

type ApiError = (StatusCode, String);

/// Longest turn text carried to the source thread.
pub const MERGE_BACK_MAX_CHARS: usize = 16_000;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct MergeBackInfo {
    pub available: bool,
    pub target_thread_id: Option<String>,
    pub target_title: Option<String>,
    pub run_id: Option<String>,
    /// Why it is not offered (for logs and tests; the client simply hides the item).
    pub reason: Option<String>,
}

impl MergeBackInfo {
    fn no(reason: &str) -> Self {
        Self {
            available: false,
            target_thread_id: None,
            target_title: None,
            run_id: None,
            reason: Some(reason.into()),
        }
    }
}

pub fn context_key(target_thread_id: &str) -> String {
    format!("merge_back_context:{target_thread_id}")
}

fn done_key(source_thread_id: &str, run_id: &str) -> String {
    format!("merge_back_done:{source_thread_id}:{run_id}")
}

/// Latest run made in the fork itself (absent from the source's timeline) that has an answer.
pub fn latest_fork_run(fork_items: &[TurnItem], source_items: &[TurnItem]) -> Option<String> {
    let inherited: std::collections::HashSet<&str> =
        source_items.iter().map(|i| i.run_id.as_str()).collect();
    fork_items
        .iter()
        .rev()
        .filter(|i| !inherited.contains(i.run_id.as_str()))
        .find(|i| matches!(&i.kind, TurnItemKind::AssistantMessage { text, streaming: false } if !text.trim().is_empty()))
        .map(|i| i.run_id.clone())
}

/// Prompt and answer of one run, as handed to the source thread.
pub fn run_transcript(items: &[TurnItem], run_id: &str) -> Option<String> {
    let mut lines: Vec<String> = Vec::new();
    for i in items.iter().filter(|i| i.run_id == run_id) {
        match &i.kind {
            TurnItemKind::UserMessage { text, .. } if !text.trim().is_empty() => {
                lines.push(format!("User: {}", text.trim()))
            }
            TurnItemKind::AssistantMessage { text, .. } if !text.trim().is_empty() => {
                lines.push(format!("Assistant: {}", text.trim()))
            }
            _ => {}
        }
    }
    if lines.is_empty() {
        return None;
    }
    let mut body = lines.join("\n\n");
    if body.chars().count() > MERGE_BACK_MAX_CHARS {
        body = format!(
            "{}\n[…]",
            body.chars().take(MERGE_BACK_MAX_CHARS).collect::<String>()
        );
    }
    Some(body)
}

fn threads(
    rt: &FondationRuntime,
) -> Result<Arc<fondation_orchestrator::OrchestratorState>, ApiError> {
    rt.store
        .load_orchestrator_state()
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

pub fn info(rt: &FondationRuntime, thread_id: &str) -> Result<MergeBackInfo, ApiError> {
    let state = threads(rt)?;
    let fork = state.threads.get(thread_id).ok_or((
        StatusCode::NOT_FOUND,
        format!("thread {thread_id} not found"),
    ))?;
    Ok(info_for(rt, &state, fork))
}

fn info_for(
    rt: &FondationRuntime,
    state: &fondation_orchestrator::OrchestratorState,
    fork: &ThreadSummary,
) -> MergeBackInfo {
    if fork.link_origin.as_deref() != Some("fork") {
        return MergeBackInfo::no("not a fork");
    }
    let Some(target) = fork
        .parent_thread_id
        .as_deref()
        .and_then(|p| state.threads.get(p))
    else {
        return MergeBackInfo::no("source thread missing");
    };
    if crate::thread_goals::thread_busy(fork) {
        return MergeBackInfo::no("fork is working");
    }
    let (Ok(fork_items), Ok(source_items)) = (
        timeline::load_all_items(&rt.store, &fork.id),
        timeline::load_all_items(&rt.store, &target.id),
    ) else {
        return MergeBackInfo::no("timeline unavailable");
    };
    let Some(run_id) = latest_fork_run(&fork_items, &source_items) else {
        return MergeBackInfo::no("no finished turn in the fork");
    };
    if rt
        .store
        .get_kv(&done_key(&fork.id, &run_id))
        .ok()
        .flatten()
        .is_some()
    {
        return MergeBackInfo::no("latest turn already merged back");
    }
    MergeBackInfo {
        available: true,
        target_thread_id: Some(target.id.clone()),
        target_title: Some(target.title.clone()),
        run_id: Some(run_id),
        reason: None,
    }
}

#[derive(Debug, Default, Deserialize)]
pub struct MergeBackBody {
    #[serde(default)]
    pub run_id: Option<String>,
}

#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct MergeBackResult {
    pub target_thread_id: String,
    pub run_id: String,
}

pub fn merge_back(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    body: MergeBackBody,
) -> Result<MergeBackResult, ApiError> {
    let state = threads(rt)?;
    let fork = state.threads.get(thread_id).cloned().ok_or((
        StatusCode::NOT_FOUND,
        format!("thread {thread_id} not found"),
    ))?;
    let i = info_for(rt, &state, &fork);
    if !i.available {
        return Err((
            StatusCode::CONFLICT,
            format!("Couldn't merge back: {}", i.reason.unwrap_or_default()),
        ));
    }
    let (target_id, run_id) = (
        i.target_thread_id.unwrap_or_default(),
        i.run_id.unwrap_or_default(),
    );
    if body.run_id.as_deref().is_some_and(|r| r != run_id) {
        return Err((
            StatusCode::CONFLICT,
            "Couldn't merge back: the fork has a newer turn".into(),
        ));
    }
    let fork_items = timeline::load_all_items(&rt.store, &fork.id)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
    let transcript = run_transcript(&fork_items, &run_id).ok_or((
        StatusCode::CONFLICT,
        "Couldn't merge back: the turn has no text".to_string(),
    ))?;

    // Context for the source's next turn (several merges stack in order).
    let mut pending: Vec<String> = rt
        .store
        .get_kv(&context_key(&target_id))
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default();
    pending.push(format!(
        "Merged back from the fork \"{}\" (its latest turn):\n\n{transcript}",
        fork.title
    ));
    let now = now_ms();
    rt.store
        .put_kv(&context_key(&target_id), &serde_json::json!(pending), now)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    rt.store
        .put_kv(
            &done_key(&fork.id, &run_id),
            &serde_json::json!(target_id),
            now,
        )
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;

    let ordinal = *state.next_ordinal.get(&target_id).unwrap_or(&1);
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("merge_back_{}_{run_id}", fork.id),
        command: OrchestrationCommand::ProviderItemUpserted {
            item: TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: target_id.clone(),
                run_id: "merge_back".into(),
                ordinal,
                created_at_ms: now,
                updated_at_ms: now,
                kind: TurnItemKind::SystemNotice {
                    level: "info".into(),
                    message: format!(
                        "Merged back from {}. Its latest turn goes with the next message.",
                        fork.title
                    ),
                },
            },
        },
    })
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
    Ok(MergeBackResult {
        target_thread_id: target_id,
        run_id,
    })
}

/// Puts the pending merged-back turns in front of `context` and clears them (one delivery).
pub fn take_context(
    store: &FondationStore,
    thread_id: &str,
    context: Option<String>,
) -> Option<String> {
    let key = context_key(thread_id);
    // Nothing merged back: the caller's context (replay, provider handoff) goes through as is.
    let Some(pending) = store
        .get_kv(&key)
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value::<Vec<String>>(v).ok())
    else {
        return context;
    };
    let _ = store.delete_kv(&key);
    if pending.is_empty() {
        return context;
    }
    let merged = pending.join("\n\n---\n\n");
    Some(match context {
        Some(c) => format!("{merged}\n\n---\n\n{c}"),
        None => format!("{merged}\n\n---\nNew message:"),
    })
}

async fn api_get(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<MergeBackInfo>, ApiError> {
    info(&rt, &thread_id).map(Json)
}

async fn api_post(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
    body: Option<Json<MergeBackBody>>,
) -> Result<Json<MergeBackResult>, ApiError> {
    merge_back(&rt, &thread_id, body.map(|b| b.0).unwrap_or_default()).map(Json)
}

pub fn thread_merge_back_router() -> Router<Arc<FondationRuntime>> {
    Router::new().route(
        "/api/threads/{thread_id}/merge-back",
        get(api_get).post(api_post),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use std::path::Path;

    fn runtime(dir: &Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    fn cmd(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
        rt.dispatch(CommandEnvelope {
            idempotency_key: key.into(),
            command,
        })
        .unwrap();
    }

    fn msg(rt: &Arc<FondationRuntime>, tid: &str, run: &str, ordinal: u64, kind: TurnItemKind) {
        cmd(
            rt,
            &format!("it_{tid}_{ordinal}"),
            OrchestrationCommand::ProviderItemUpserted {
                item: TurnItem {
                    id: format!("itm_{tid}_{ordinal}"),
                    thread_id: tid.into(),
                    run_id: run.into(),
                    ordinal,
                    created_at_ms: ordinal as i64,
                    updated_at_ms: ordinal as i64,
                    kind,
                },
            },
        );
    }

    fn user(text: &str) -> TurnItemKind {
        TurnItemKind::UserMessage {
            text: text.into(),
            attachments: vec![],
            is_steer: false,
            sender: None,
        }
    }

    fn assistant(text: &str) -> TurnItemKind {
        TurnItemKind::AssistantMessage {
            text: text.into(),
            streaming: false,
        }
    }

    /// Source thread with one turn, fork of it with one turn of its own.
    fn seed(rt: &Arc<FondationRuntime>, dir: &Path) {
        cmd(
            rt,
            "cp",
            OrchestrationCommand::CreateProject {
                project_id: "prj".into(),
                name: "p".into(),
                root_path: dir.to_string_lossy().into(),
            },
        );
        cmd(
            rt,
            "ct",
            OrchestrationCommand::CreateThread {
                thread_id: "thr_src".into(),
                project_id: "prj".into(),
                title: "Source".into(),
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
        );
        msg(rt, "thr_src", "run_a", 2, user("Plan the API"));
        msg(rt, "thr_src", "run_a", 3, assistant("Here is a plan."));
        cmd(
            rt,
            "fork",
            OrchestrationCommand::ForkThread {
                new_thread_id: "thr_fork".into(),
                source_thread_id: "thr_src".into(),
                up_to_ordinal: None,
                title: Some("Try GraphQL".into()),
            },
        );
    }

    #[tokio::test]
    async fn fork_turn_merges_into_source_once() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt, dir.path());

        // Only inherited turns so far: nothing to merge.
        let i = info(&rt, "thr_fork").unwrap();
        assert!(!i.available, "{i:?}");
        assert!(
            !info(&rt, "thr_src").unwrap().available,
            "a source thread is not a fork"
        );

        msg(&rt, "thr_fork", "run_f", 20, user("Use GraphQL instead"));
        msg(
            &rt,
            "thr_fork",
            "run_f",
            21,
            assistant("Switched to a GraphQL schema."),
        );
        let i = info(&rt, "thr_fork").unwrap();
        assert!(i.available, "{i:?}");
        assert_eq!(i.target_thread_id.as_deref(), Some("thr_src"));
        assert_eq!(i.target_title.as_deref(), Some("Source"));
        assert_eq!(i.run_id.as_deref(), Some("run_f"));

        // A stale run id is refused.
        let stale = merge_back(
            &rt,
            "thr_fork",
            MergeBackBody {
                run_id: Some("run_old".into()),
            },
        )
        .unwrap_err();
        assert_eq!(stale.0, StatusCode::CONFLICT);

        let r = merge_back(
            &rt,
            "thr_fork",
            MergeBackBody {
                run_id: Some("run_f".into()),
            },
        )
        .unwrap();
        assert_eq!(
            r,
            MergeBackResult {
                target_thread_id: "thr_src".into(),
                run_id: "run_f".into()
            }
        );

        // Notice in the source thread.
        let items = timeline::load_all_items(&rt.store, "thr_src").unwrap();
        assert!(items.iter().any(|i| matches!(&i.kind, TurnItemKind::SystemNotice { message, .. } if message.starts_with("Merged back from Try GraphQL"))));
        // Merged once.
        assert!(!info(&rt, "thr_fork").unwrap().available);
        assert_eq!(
            merge_back(&rt, "thr_fork", MergeBackBody::default())
                .unwrap_err()
                .0,
            StatusCode::CONFLICT
        );

        // The source's next turn receives the fork's turn, then the context is consumed.
        let ctx = take_context(&rt.store, "thr_src", None).unwrap();
        assert!(
            ctx.contains("User: Use GraphQL instead")
                && ctx.contains("Assistant: Switched to a GraphQL schema."),
            "{ctx}"
        );
        assert!(!ctx.contains("Plan the API"), "only the fork's own turn");
        assert_eq!(
            take_context(&rt.store, "thr_src", Some("replay".into())).as_deref(),
            Some("replay"),
            "delivered once, the caller's context still goes through"
        );
        assert_eq!(take_context(&rt.store, "thr_src", None), None);
    }

    #[test]
    fn take_context_keeps_existing_replay_after_merged_turns() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(&dir.path().join("db")).unwrap();
        assert_eq!(
            take_context(&store, "t", Some("ctx".into())).as_deref(),
            Some("ctx")
        );
        store
            .put_kv(&context_key("t"), &serde_json::json!(["A", "B"]), 1)
            .unwrap();
        assert_eq!(
            take_context(&store, "t", Some("ctx".into())).unwrap(),
            "A\n\n---\n\nB\n\n---\n\nctx"
        );
    }

    #[test]
    fn transcript_is_bounded() {
        let long = "x".repeat(MERGE_BACK_MAX_CHARS + 50);
        let items = vec![TurnItem {
            id: "i".into(),
            thread_id: "t".into(),
            run_id: "r".into(),
            ordinal: 1,
            created_at_ms: 0,
            updated_at_ms: 0,
            kind: TurnItemKind::AssistantMessage {
                text: long,
                streaming: false,
            },
        }];
        let t = run_transcript(&items, "r").unwrap();
        assert!(t.ends_with("[…]") && t.chars().count() <= MERGE_BACK_MAX_CHARS + 4);
        assert_eq!(run_transcript(&items, "other"), None);
    }

    #[tokio::test]
    async fn routes() {
        use axum::body::Body;
        use axum::http::Request;
        use tower::ServiceExt;
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt, dir.path());
        msg(&rt, "thr_fork", "run_f", 20, user("Go"));
        msg(&rt, "thr_fork", "run_f", 21, assistant("Done."));
        let app = thread_merge_back_router().with_state(Arc::clone(&rt));
        let get = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/threads/thr_fork/merge-back")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(get.status(), StatusCode::OK);
        let post = Request::builder()
            .method("POST")
            .uri("/api/threads/thr_fork/merge-back")
            .header("content-type", "application/json")
            .body(Body::from(r#"{"run_id":"run_f"}"#))
            .unwrap();
        assert_eq!(
            app.clone().oneshot(post).await.unwrap().status(),
            StatusCode::OK
        );
        let missing = Request::builder()
            .uri("/api/threads/thr_x/merge-back")
            .body(Body::empty())
            .unwrap();
        assert_eq!(
            app.oneshot(missing).await.unwrap().status(),
            StatusCode::NOT_FOUND
        );
    }
}
