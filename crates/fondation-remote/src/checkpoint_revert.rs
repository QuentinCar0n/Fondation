//! Checkpoint revert (T3 "Revert to this checkpoint").
//!
//! `RollbackCheckpoint` emits the `RestoreCheckpoint` effect. This module runs it:
//! 1. the working tree goes back to the checkpoint snapshot (`GitService::restore_checkpoint`:
//!    files created since are removed, the git index, HEAD and the branch stay untouched);
//! 2. `CheckpointRestored` cuts the timeline after the checkpoint item, sets the thread's diff
//!    counters to the restored working tree and drops the provider session;
//! 3. the thread is marked for context replay, so the next turn starts a fresh provider session
//!    that only knows the turns kept, and the agent no longer remembers the reverted ones.
//!
//! A failed file restore stops there: the timeline is only cut when the files match it.
//!
//! The apps call `POST /api/threads/{thread_id}/checkpoints/{checkpoint_id}/revert`, which runs
//! the same steps and answers once they are done, so the reloaded thread already shows the
//! result. The `rollback_checkpoint` dispatch command (edit from here, MCP) runs them through the
//! effect, in the background.

use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::routing::post;
use axum::{Json, Router};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand, RunState, TurnItemKind};
use serde::Serialize;
use tracing::warn;

use crate::{FondationRuntime, now_ms, timeline};

pub fn checkpoint_revert_router() -> Router<Arc<FondationRuntime>> {
    Router::new().route(
        "/api/threads/{thread_id}/checkpoints/{checkpoint_id}/revert",
        post(api_revert),
    )
}

/// Result of a revert.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct RevertOutcome {
    /// Ordinal of the checkpoint item the timeline now ends with (`None`: not in the timeline).
    pub checkpoint_ordinal: Option<u64>,
    /// First removed ordinal, `None` when nothing followed the checkpoint.
    pub truncated_from: Option<u64>,
    /// Diff counters of the restored working tree.
    pub added: u32,
    pub removed: u32,
}

/// Why a revert must wait, or `None` when the thread is at rest.
fn busy_reason(state: &RunState) -> Option<&'static str> {
    match state {
        RunState::Starting { .. } => Some("starting"),
        RunState::Running { .. } => Some("running"),
        RunState::AwaitingInput { .. } => Some("awaiting_input"),
        RunState::Compacting { .. } => Some("compacting"),
        RunState::AwaitingCheckpoint { .. } => Some("awaiting_checkpoint"),
        _ => None,
    }
}

async fn api_revert(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, checkpoint_id)): AxumPath<(String, String)>,
) -> Result<Json<RevertOutcome>, (StatusCode, String)> {
    rt.revert_to_checkpoint(&thread_id, &checkpoint_id)
        .await
        .map(Json)
}

/// Ordinal of the checkpoint item `checkpoint_id` in the thread's timeline, and the last ordinal
/// of that timeline. Pages backwards from the newest item, so a recent checkpoint costs one read.
pub fn checkpoint_position(
    rt: &FondationRuntime,
    thread_id: &str,
    checkpoint_id: &str,
) -> Option<(u64, u64)> {
    let mut before: Option<u64> = None;
    let mut last: Option<u64> = None;
    loop {
        let page = rt.store.get_thread_page(thread_id, before, 200).ok()?;
        if last.is_none() {
            last = page.items.last().map(|i| i.ordinal);
        }
        if let Some(found) = page.items.iter().find_map(|i| match &i.kind {
            TurnItemKind::Checkpoint {
                checkpoint_id: id, ..
            } if id == checkpoint_id => Some(i.ordinal),
            _ => None,
        }) {
            return Some((found, last.unwrap_or(found)));
        }
        let earliest = page.items.first().map(|i| i.ordinal)?;
        if !page.has_earlier || earliest <= 1 {
            return None;
        }
        before = Some(earliest);
    }
}

impl FondationRuntime {
    /// Reverts `thread_id` to `checkpoint_id` (see the module comment).
    pub(crate) async fn revert_to_checkpoint(
        self: &Arc<Self>,
        thread_id: &str,
        checkpoint_id: &str,
    ) -> Result<RevertOutcome, (StatusCode, String)> {
        let page = self
            .store
            .get_thread_page(thread_id, None, 1)
            .map_err(|e| (StatusCode::NOT_FOUND, e.to_string()))?;
        if let Some(busy) = busy_reason(&page.thread.run_state) {
            return Err((
                StatusCode::CONFLICT,
                format!("thread is busy (state={busy}); stop the turn before reverting"),
            ));
        }
        // Only a checkpoint of this thread: another thread's snapshot must never land here.
        let git_ref = self
            .store
            .list_checkpoints(thread_id)
            .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
            .into_iter()
            .find_map(|(id, git_ref, ..)| (id == checkpoint_id).then_some(git_ref))
            .ok_or_else(|| (StatusCode::NOT_FOUND, "checkpoint not found".to_string()))?;
        let cwd = self.resolve_thread_cwd(thread_id);
        // A `none` checkpoint (no git, or capture disabled) has no files to restore: the
        // conversation still goes back to it.
        let (added, removed) = match (git_ref.as_str(), cwd) {
            ("none", _) | (_, None) => (0, 0),
            (_, Some(cwd)) => {
                let git = Arc::clone(&self.git);
                let r = git_ref.clone();
                tokio::task::spawn_blocking(move || {
                    git.restore_checkpoint(&cwd, &r)
                        .map(|()| git.workspace_numstat(&cwd))
                })
                .await
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
                .map_err(|e| {
                    warn!(thread_id = %thread_id, checkpoint_id = %checkpoint_id, error = %e, "checkpoint_revert_restore_failed");
                    (StatusCode::CONFLICT, format!("could not restore the files: {e}"))
                })?
            }
        };
        let position = checkpoint_position(self, thread_id, checkpoint_id);
        let truncated_from = position.and_then(|(cp, last)| (last > cp).then_some(cp + 1));
        self.dispatch(CommandEnvelope {
            idempotency_key: format!("cp_restored_{thread_id}_{checkpoint_id}_{}", now_ms()),
            command: OrchestrationCommand::CheckpointRestored {
                thread_id: thread_id.to_string(),
                checkpoint_id: checkpoint_id.to_string(),
                truncate_from: truncated_from,
                added,
                removed,
            },
        })
        .map_err(|e| {
            warn!(thread_id = %thread_id, checkpoint_id = %checkpoint_id, error = %e, "checkpoint_revert_commit_failed");
            (StatusCode::CONFLICT, e)
        })?;
        timeline::mark_context_replay(&self.store, thread_id);
        Ok(RevertOutcome {
            checkpoint_ordinal: position.map(|(cp, _)| cp),
            truncated_from,
            added,
            removed,
        })
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;
    use crate::git_scope::test_support::{fixture, git, thread, turn};

    /// Pilot bug 5: reverting to the first checkpoint of a two-turn thread restores the files
    /// without staging them, cuts the timeline after that checkpoint, resets the counters and the
    /// provider session, and marks the thread for context replay.
    #[tokio::test]
    async fn revert_restores_files_timeline_counters_and_session() {
        let f = fixture();
        let rt = Arc::clone(&f.rt);
        thread(&rt, "thr_revert01", false).await;
        let calc = f.root.join("calc.py");

        // Turn 1 edits calc.py and adds a new untracked file.
        std::fs::write(
            &calc,
            "def add(a, b):\n    return a + b\n\n\ndef mul(a, b):\n    return a * b\n",
        )
        .unwrap();
        std::fs::write(f.root.join("NOTES.md"), "turn one\n").unwrap();
        turn(&rt, "thr_revert01", "run_one").await;
        // Turn 2 adds more.
        std::fs::write(&calc, "def add(a, b):\n    return a + b\n\n\ndef mul(a, b):\n    return a * b\n\n\ndef sub(a, b):\n    return a - b\n").unwrap();
        std::fs::write(f.root.join("later.py"), "x = 1\n").unwrap();
        turn(&rt, "thr_revert01", "run_two").await;
        crate::git_scope::test_support::commit(
            &rt,
            "sess",
            OrchestrationCommand::ProviderSessionBound {
                thread_id: "thr_revert01".into(),
                session_id: "sess_x".into(),
            },
        );

        assert_eq!(rt.store.list_checkpoints("thr_revert01").unwrap().len(), 2);
        let before = rt.store.get_thread_page("thr_revert01", None, 200).unwrap();
        // The first checkpoint counts the new untracked file (bug 6).
        let (cp1, added1) = before
            .items
            .iter()
            .find_map(|i| match &i.kind {
                TurnItemKind::Checkpoint {
                    checkpoint_id,
                    added,
                    ..
                } if i.run_id == "run_one" => Some((checkpoint_id.clone(), *added)),
                _ => None,
            })
            .unwrap();
        assert_eq!(added1, 5);
        let (cp1_ord, last) = checkpoint_position(&rt, "thr_revert01", &cp1).unwrap();
        assert!(last > cp1_ord);
        assert_eq!(before.thread.diff_added, 10);

        rt.dispatch(CommandEnvelope {
            idempotency_key: "rb".into(),
            command: OrchestrationCommand::RollbackCheckpoint {
                thread_id: "thr_revert01".into(),
                checkpoint_id: cp1.clone(),
                provider_can_rollback: true,
            },
        })
        .unwrap();
        // The effect runs on a spawned task.
        let mut page = before.clone();
        for _ in 0..100 {
            page = rt.store.get_thread_page("thr_revert01", None, 200).unwrap();
            if page.items.last().map(|i| i.ordinal) == Some(cp1_ord) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(page.items.last().map(|i| i.ordinal), Some(cp1_ord));
        assert!(page.items.len() < before.items.len());
        assert_eq!((page.thread.diff_added, page.thread.diff_removed), (5, 0));
        assert_eq!(page.thread.provider_session_id, None);
        assert_eq!(rt.store.list_checkpoints("thr_revert01").unwrap().len(), 1);
        assert_eq!(
            rt.store
                .get_kv(&timeline::context_replay_key("thr_revert01"))
                .unwrap(),
            Some(serde_json::json!(true))
        );

        // Files: turn 1 state, later.py gone, nothing staged.
        assert!(!std::fs::read_to_string(&calc).unwrap().contains("sub"));
        assert!(std::fs::read_to_string(&calc).unwrap().contains("mul"));
        assert_eq!(
            std::fs::read_to_string(f.root.join("NOTES.md")).unwrap(),
            "turn one\n"
        );
        assert!(!f.root.join("later.py").exists());
        assert_eq!(git(&f.root, &["diff", "--cached", "--name-only"]), "");
        assert_eq!(
            git(&f.root, &["status", "--porcelain"]),
            " M calc.py\n?? NOTES.md\n"
        );

        // The route answers once done; reverting again to the same checkpoint keeps it last.
        let Json(again) = api_revert(
            State(Arc::clone(&rt)),
            AxumPath(("thr_revert01".to_string(), cp1.clone())),
        )
        .await
        .unwrap();
        assert_eq!(again.checkpoint_ordinal, Some(cp1_ord));
        assert_eq!(again.truncated_from, None);
        assert_eq!((again.added, again.removed), (5, 0));
        // Unknown checkpoint, or one of another thread: refused, files untouched.
        thread(&rt, "thr_other001", false).await;
        let err = api_revert(
            State(Arc::clone(&rt)),
            AxumPath(("thr_other001".to_string(), cp1.clone())),
        )
        .await
        .err()
        .unwrap();
        assert_eq!(err.0, StatusCode::NOT_FOUND);
        assert!(f.root.join("NOTES.md").exists());
    }
}
