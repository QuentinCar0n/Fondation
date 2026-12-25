//! Bulk thread actions of the thread list selection bar (`ThreadListSelectionBar.tsx`,
//! `useThreadListActions.ts` `archiveThreads` / `regenerateThreadTitles`).
//!
//! - Archive: the app keeps archived threads apart from the active list and the "Settled" shelf.
//!   Archiving dispatches `ArchiveThread`, which sets `ThreadSummary.archived_at_ms` (the shell,
//!   the settled shelf and `settled_count` leave the thread out; search still finds it). Every
//!   client hears the `thread.upserted` event and updates live. A working thread is refused
//!   ("This thread is working. Interrupt it first, then try again."). Un-archiving clears the
//!   date and the thread returns to the list it left (active or settled).
//! - Regenerate titles: the title generation model writes a new title from the first user
//!   message and the first reply (`thread_titles.rs`, the user's signed-in CLI). When generation
//!   is off, the title is derived from the first user message (first line, collapsed spaces, at
//!   most 60 characters cut on a word). When it fails, the chat keeps its title and the failure
//!   is in the answer.
//!
//! Routes:
//! - `POST /api/threads/archive` `{ thread_ids, archived }` -> `{ done: [id], failures: [{ thread_id, message }] }`.
//! - `POST /api/threads/archive-settled` `{ project_id? }` -> `{ done, failures }`: archives every
//!   settled thread (of one project when given), "Archive settled". Bot home threads are
//!   skipped here and refused by `archive` (`BOT_HOME_REFUSAL`): only deleting the bot archives
//!   them.
//! - `GET /api/threads/archived?project_id=&q=` -> `{ thread_ids: [id], threads: [ThreadSummary] }`,
//!   newest archived first; `q` filters on the title (case ignored).
//! - `POST /api/threads/regenerate-titles` `{ thread_ids }` -> `{ done: [{ thread_id, title }], failures }`.

use std::sync::Arc;

use axum::extract::{Query, State};
use axum::http::StatusCode;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_protocol::{
    AuthScope, CommandEnvelope, OrchestrationCommand, RunState, ThreadSummary, TurnItemKind,
};
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::{FondationRuntime, connection_scopes, thread_titles};

type ApiError = (StatusCode, String);

pub const WORKING_REFUSAL: &str = "This thread is working. Interrupt it first, then try again.";
pub const SCOPE_REFUSAL: &str = "This connection cannot change threads.";
/// A bot's home thread is archived only by deleting the bot (orchestrator `BotHomeThread`).
pub const BOT_HOME_REFUSAL: &str =
    "A bot's home thread cannot be settled or archived. Delete the bot instead.";
pub const NO_MESSAGE_REFUSAL: &str = "This thread has no message to name it from yet.";
/// The model did not answer, or no Claude or Codex account can write titles.
pub const GENERATION_REFUSAL: &str = "The title could not be generated. The chat keeps its title.";
const TITLE_MAX: usize = 60;

#[derive(Debug, Deserialize)]
pub struct ArchiveBody {
    pub thread_ids: Vec<String>,
    #[serde(default = "yes")]
    pub archived: bool,
}

fn yes() -> bool {
    true
}

#[derive(Debug, Default, Deserialize)]
pub struct ArchiveSettledBody {
    #[serde(default)]
    pub project_id: Option<String>,
}

#[derive(Debug, Default, Deserialize)]
pub struct ArchivedQuery {
    #[serde(default)]
    pub project_id: Option<String>,
    #[serde(default)]
    pub q: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct TitlesBody {
    pub thread_ids: Vec<String>,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct Failure {
    pub thread_id: String,
    pub message: String,
}

#[derive(Debug, Serialize, PartialEq, Eq)]
pub struct Renamed {
    pub thread_id: String,
    pub title: String,
}

fn is_working(state: &RunState) -> bool {
    matches!(
        state,
        RunState::Starting { .. }
            | RunState::Running { .. }
            | RunState::AwaitingInput { .. }
            | RunState::Compacting { .. }
            | RunState::AwaitingCheckpoint { .. }
    )
}

fn threads(
    rt: &FondationRuntime,
) -> Result<std::collections::HashMap<String, ThreadSummary>, ApiError> {
    rt.store
        .load_orchestrator_state()
        .map(|s| s.threads.clone())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

/// `sanitizeThreadTitle`-like: first meaningful line of the first user message.
pub fn derive_title(text: &str) -> Option<String> {
    let line = text
        .lines()
        .map(|l| l.trim().trim_start_matches('#').trim())
        .find(|l| !l.is_empty())?;
    let collapsed = line.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.chars().count() <= TITLE_MAX {
        return Some(collapsed);
    }
    let cut: String = collapsed.chars().take(TITLE_MAX).collect();
    let head = match cut.rfind(' ') {
        Some(i) if i > TITLE_MAX / 2 => cut[..i].to_string(),
        _ => cut,
    };
    Some(format!(
        "{}…",
        head.trim_end_matches([',', '.', ';', ':', ' '])
    ))
}

pub(crate) fn first_assistant_reply(rt: &FondationRuntime, thread_id: &str) -> Option<String> {
    let page = rt.store.get_thread_page(thread_id, Some(201), 200).ok()?;
    page.items.into_iter().find_map(|it| match it.kind {
        TurnItemKind::AssistantMessage { text, .. } if !text.trim().is_empty() => Some(text),
        _ => None,
    })
}

fn first_user_message(rt: &FondationRuntime, thread_id: &str) -> Option<String> {
    let page = rt.store.get_thread_page(thread_id, Some(201), 200).ok()?;
    page.items.into_iter().find_map(|it| match it.kind {
        TurnItemKind::UserMessage { text, .. } if !text.trim().is_empty() => Some(text),
        _ => None,
    })
}

/// Files of the first user message that has some.
pub(crate) fn first_files(
    rt: &FondationRuntime,
    thread_id: &str,
) -> Option<Vec<fondation_protocol::AssetRef>> {
    let page = rt.store.get_thread_page(thread_id, Some(201), 200).ok()?;
    page.items.into_iter().find_map(|it| match it.kind {
        TurnItemKind::UserMessage { attachments, .. } if !attachments.is_empty() => {
            Some(attachments)
        }
        _ => None,
    })
}

pub fn archive(
    rt: &Arc<FondationRuntime>,
    body: ArchiveBody,
) -> Result<(Vec<String>, Vec<Failure>), ApiError> {
    let all = threads(rt)?;
    let mut done = Vec::new();
    let mut failures = Vec::new();
    for id in body.thread_ids {
        let fail = |message: &str| Failure {
            thread_id: id.clone(),
            message: message.into(),
        };
        if !connection_scopes::has(AuthScope::OrchestrationOperate) {
            failures.push(fail(SCOPE_REFUSAL));
            continue;
        }
        let Some(t) = all.get(&id) else {
            failures.push(fail("This thread no longer exists."));
            continue;
        };
        if body.archived && is_working(&t.run_state) {
            failures.push(fail(WORKING_REFUSAL));
            continue;
        }
        if body.archived && fondation_bots::guard::is_bot_home_thread(t) {
            failures.push(fail(BOT_HOME_REFUSAL));
            continue;
        }
        if t.archived_at_ms.is_some() != body.archived
            && let Err(e) = rt.dispatch(CommandEnvelope {
                idempotency_key: format!("archive_{}_{}", id, uuid::Uuid::now_v7().simple()),
                command: OrchestrationCommand::ArchiveThread {
                    thread_id: id.clone(),
                    archived: body.archived,
                },
            })
        {
            failures.push(fail(&e));
            continue;
        }
        done.push(id);
    }
    Ok((done, failures))
}

/// One pass at daemon start: un-settles the bot home threads settled before the orchestrator
/// refused it (auto-settle, bulk or manual settle). Returns how many it un-settled.
pub fn unsettle_bot_home_threads(rt: &Arc<FondationRuntime>) -> usize {
    let Ok(all) = threads(rt) else {
        return 0;
    };
    let mut ids: Vec<String> = all
        .into_values()
        .filter(|t| t.settled_at_ms.is_some() && fondation_bots::guard::is_bot_home_thread(t))
        .map(|t| t.id)
        .collect();
    ids.sort();
    let mut done = 0;
    for id in ids {
        match rt.dispatch(CommandEnvelope {
            idempotency_key: format!("bot_home_unsettle_{}_{}", id, uuid::Uuid::now_v7().simple()),
            command: OrchestrationCommand::SettleThread {
                thread_id: id.clone(),
                settled: false,
            },
        }) {
            Ok(_) => done += 1,
            Err(error) => tracing::warn!(thread_id = %id, %error, "bot_home_unsettle_failed"),
        }
    }
    if done > 0 {
        tracing::info!(count = done, "bot_home_threads_unsettled");
    }
    done
}

/// "Archive settled": every settled, not yet archived, top-level thread (of one project).
pub fn archive_settled(
    rt: &Arc<FondationRuntime>,
    project_id: Option<&str>,
) -> Result<(Vec<String>, Vec<Failure>), ApiError> {
    let mut ids: Vec<String> = threads(rt)?
        .into_values()
        .filter(|t| t.settled_at_ms.is_some() && t.archived_at_ms.is_none() && !t.is_side_chat)
        .filter(|t| !fondation_bots::guard::is_bot_home_thread(t))
        .filter(|t| project_id.is_none_or(|p| p == t.project_id))
        .map(|t| t.id)
        .collect();
    ids.sort();
    archive(
        rt,
        ArchiveBody {
            thread_ids: ids,
            archived: true,
        },
    )
}

pub fn archived_threads(
    rt: &FondationRuntime,
    q: &ArchivedQuery,
) -> Result<Vec<ThreadSummary>, ApiError> {
    rt.store
        .get_archived_threads(q.project_id.as_deref(), q.q.as_deref())
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))
}

#[cfg(test)]
pub fn archived_ids(rt: &FondationRuntime) -> Result<Vec<String>, ApiError> {
    Ok(archived_threads(rt, &ArchivedQuery::default())?
        .into_iter()
        .map(|t| t.id)
        .collect())
}

pub async fn regenerate_titles(
    rt: &Arc<FondationRuntime>,
    ids: Vec<String>,
) -> Result<(Vec<Renamed>, Vec<Failure>), ApiError> {
    regenerate_titles_with(rt, ids, &thread_titles::spawn_runner()).await
}

/// "Regenerate title": the title generation model writes the title (`thread_titles.rs`); when it
/// is off, the title is derived from the first user message. A chat with files and no text is
/// named from their names and the first reply. All threads run at once.
pub async fn regenerate_titles_with(
    rt: &Arc<FondationRuntime>,
    ids: Vec<String>,
    runner: &thread_titles::Runner,
) -> Result<(Vec<Renamed>, Vec<Failure>), ApiError> {
    let all = threads(rt)?;
    let allowed = connection_scopes::has(AuthScope::OrchestrationOperate);
    let jobs = ids.into_iter().map(|id| {
        let all = &all;
        async move {
            let fail = |message: &str| Failure {
                thread_id: id.clone(),
                message: message.into(),
            };
            if !allowed {
                return Err(fail(SCOPE_REFUSAL));
            }
            let Some(thread) = all.get(&id) else {
                return Err(fail("This thread no longer exists."));
            };
            let reply = first_assistant_reply(rt, &id);
            let (first, plain) = match (first_user_message(rt, &id), first_files(rt, &id)) {
                (Some(text), _) => {
                    let plain = derive_title(&text);
                    (text, plain)
                }
                (None, Some(files)) if reply.is_some() => (
                    thread_titles::file_names(&files),
                    thread_titles::files_title(&files),
                ),
                _ => return Err(fail(NO_MESSAGE_REFUSAL)),
            };
            let generated = thread_titles::regenerate_one(
                rt,
                runner,
                &thread.provider_instance_id,
                &first,
                reply.as_deref(),
                &id,
            )
            .await
            .map_err(|_| fail(GENERATION_REFUSAL))?;
            let Some(title) = generated.or(plain) else {
                return Err(fail(NO_MESSAGE_REFUSAL));
            };
            if thread.title != title {
                thread_titles::apply_regenerated(rt, &id, &title).map_err(|e| fail(&e))?;
            } else {
                thread_titles::clear_user_renamed(rt, &id);
            }
            Ok(Renamed {
                thread_id: id,
                title,
            })
        }
    });
    let mut done = Vec::new();
    let mut failures = Vec::new();
    for r in futures_util::future::join_all(jobs).await {
        match r {
            Ok(d) => done.push(d),
            Err(f) => failures.push(f),
        }
    }
    Ok((done, failures))
}

async fn api_archive(
    State(rt): State<Arc<FondationRuntime>>,
    Json(body): Json<ArchiveBody>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (done, failures) = archive(&rt, body)?;
    Ok(Json(json!({ "done": done, "failures": failures })))
}

async fn api_archive_settled(
    State(rt): State<Arc<FondationRuntime>>,
    body: Option<Json<ArchiveSettledBody>>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let body = body.map(|Json(b)| b).unwrap_or_default();
    let (done, failures) = archive_settled(&rt, body.project_id.as_deref())?;
    Ok(Json(json!({ "done": done, "failures": failures })))
}

async fn api_archived(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<ArchivedQuery>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let threads = archived_threads(&rt, &q)?;
    let ids: Vec<&str> = threads.iter().map(|t| t.id.as_str()).collect();
    Ok(Json(json!({ "thread_ids": ids, "threads": threads })))
}

async fn api_regenerate(
    State(rt): State<Arc<FondationRuntime>>,
    Json(body): Json<TitlesBody>,
) -> Result<Json<serde_json::Value>, ApiError> {
    let (done, failures) = regenerate_titles(&rt, body.thread_ids).await?;
    Ok(Json(json!({ "done": done, "failures": failures })))
}

pub fn thread_bulk_router() -> Router<Arc<FondationRuntime>> {
    Router::new()
        .route("/api/threads/archive", post(api_archive))
        .route("/api/threads/archive-settled", post(api_archive_settled))
        .route("/api/threads/archived", get(api_archived))
        .route("/api/threads/regenerate-titles", post(api_regenerate))
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use std::path::Path;

    fn runtime(dir: &Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    fn thread(rt: &Arc<FondationRuntime>, dir: &Path, tid: &str) {
        // A bot's project and home thread are made by the bots runtime only.
        let dispatch = |env| {
            if tid.starts_with("bot_") {
                rt.dispatch_bot_runtime(env)
            } else {
                rt.dispatch(env)
            }
        };
        dispatch(CommandEnvelope {
            idempotency_key: format!("cp_{tid}"),
            command: OrchestrationCommand::CreateProject {
                project_id: format!("prj_{tid}"),
                name: "p".into(),
                root_path: dir.to_string_lossy().into(),
            },
        })
        .unwrap();
        dispatch(CommandEnvelope {
            idempotency_key: format!("ct_{tid}"),
            command: OrchestrationCommand::CreateThread {
                thread_id: tid.into(),
                project_id: format!("prj_{tid}"),
                title: "New thread".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                // `bot_<x>` is a bot's home thread (`prj_bot_<x>`, link `bot:bot_<x>`).
                link_origin: tid.starts_with("bot_").then(|| format!("bot:{tid}")),
                is_side_chat: false,
            },
        })
        .unwrap();
    }

    #[test]
    fn derives_titles_from_the_first_line() {
        assert_eq!(
            derive_title("\n\n# Fix the login   bug\nmore"),
            Some("Fix the login bug".into())
        );
        assert_eq!(derive_title("   "), None);
        let long = "Refactor the settings page so that every section loads lazily and the search keeps working";
        let t = derive_title(long).unwrap();
        assert!(t.ends_with('…'));
        assert!(t.chars().count() <= TITLE_MAX + 1);
        assert!(long.starts_with(t.trim_end_matches('…')));
    }

    fn settle(rt: &Arc<FondationRuntime>, tid: &str) {
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("settle_{tid}"),
            command: OrchestrationCommand::SettleThread {
                thread_id: tid.into(),
                settled: true,
            },
        })
        .unwrap();
    }

    /// A thread settled the way it could be before the orchestrator guard (straight to the store).
    fn settle_unguarded(rt: &Arc<FondationRuntime>, tid: &str) {
        let mut t = rt.store.load_orchestrator_state().unwrap().threads[tid].clone();
        t.settled_at_ms = Some(1_000);
        let d = fondation_orchestrator::Decision {
            events: vec![fondation_protocol::DomainEvent::ThreadUpserted(t)],
            effects: vec![],
            affected_thread_id: Some(tid.into()),
        };
        rt.store
            .commit_decision(&format!("legacy_settle_{tid}"), &d, 1_000)
            .unwrap();
    }

    fn shell_ids(rt: &Arc<FondationRuntime>) -> Vec<String> {
        rt.store
            .get_shell_snapshot(rt.descriptor())
            .unwrap()
            .active_threads
            .into_iter()
            .map(|t| t.id)
            .collect()
    }

    #[test]
    fn archive_hides_the_thread_and_unarchive_restores_it() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, dir.path(), "t1");
        assert_eq!(shell_ids(&rt), vec!["t1".to_string()]);
        let (done, failures) = archive(
            &rt,
            ArchiveBody {
                thread_ids: vec!["t1".into(), "nope".into()],
                archived: true,
            },
        )
        .unwrap();
        assert_eq!(done, vec!["t1".to_string()]);
        assert_eq!(failures.len(), 1);
        let st = rt.store.load_orchestrator_state().unwrap();
        assert!(st.threads["t1"].archived_at_ms.is_some());
        // Archiving does not settle: the thread only leaves the lists.
        assert!(st.threads["t1"].settled_at_ms.is_none());
        assert!(shell_ids(&rt).is_empty());
        assert_eq!(archived_ids(&rt).unwrap(), vec!["t1".to_string()]);
        let found = archived_threads(
            &rt,
            &ArchivedQuery {
                project_id: None,
                q: Some("NEW".into()),
            },
        )
        .unwrap();
        assert_eq!(found.len(), 1);
        let none = archived_threads(
            &rt,
            &ArchivedQuery {
                project_id: None,
                q: Some("zzz".into()),
            },
        )
        .unwrap();
        assert!(none.is_empty());
        archive(
            &rt,
            ArchiveBody {
                thread_ids: vec!["t1".into()],
                archived: false,
            },
        )
        .unwrap();
        let st = rt.store.load_orchestrator_state().unwrap();
        assert!(st.threads["t1"].archived_at_ms.is_none());
        assert!(archived_ids(&rt).unwrap().is_empty());
        assert_eq!(shell_ids(&rt), vec!["t1".to_string()]);
    }

    #[tokio::test]
    async fn archive_refuses_a_working_thread() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, dir.path(), "t3");
        rt.dispatch(CommandEnvelope {
            idempotency_key: "turn_t3".into(),
            command: OrchestrationCommand::QueueTurn {
                choices: Default::default(),
                thread_id: "t3".into(),
                run_id: "run_t3".into(),
                text: "work".into(),
                attachments: vec![],
                sender: None,
            },
        })
        .unwrap();
        let st = rt.store.load_orchestrator_state().unwrap();
        assert!(
            is_working(&st.threads["t3"].run_state),
            "{:?}",
            st.threads["t3"].run_state
        );
        let (done, failures) = archive(
            &rt,
            ArchiveBody {
                thread_ids: vec!["t3".into()],
                archived: true,
            },
        )
        .unwrap();
        assert!(done.is_empty());
        assert_eq!(failures[0].message, WORKING_REFUSAL);
    }

    /// A bot's home thread (here its `prj_bot_` project) is never bulk-archived: "Archive
    /// settled" skips it, and the selection archive refuses it. Deleting the bot archives it.
    #[test]
    fn bulk_archive_skips_bot_home_threads() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, dir.path(), "a");
        thread(&rt, dir.path(), "bot_x");
        settle(&rt, "a");
        settle_unguarded(&rt, "bot_x");
        let (done, failures) = archive_settled(&rt, None).unwrap();
        assert_eq!(done, vec!["a".to_string()]);
        assert!(failures.is_empty(), "{failures:?}");
        let (done, failures) = archive(
            &rt,
            ArchiveBody {
                thread_ids: vec!["bot_x".into()],
                archived: true,
            },
        )
        .unwrap();
        assert!(done.is_empty());
        assert_eq!(failures[0].message, BOT_HOME_REFUSAL);
        assert_eq!(archived_ids(&rt).unwrap(), vec!["a".to_string()]);
    }

    /// `/api/dispatch` and MCP `fondation_thread_organize` reach the orchestrator guard; no client can
    /// send the archive that bot deletion uses.
    #[test]
    fn settle_and_archive_of_a_bot_home_thread_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, dir.path(), "bot_x");
        for command in [
            OrchestrationCommand::SettleThread {
                thread_id: "bot_x".into(),
                settled: true,
            },
            OrchestrationCommand::ArchiveThread {
                thread_id: "bot_x".into(),
                archived: true,
            },
        ] {
            let e = rt
                .dispatch(CommandEnvelope {
                    idempotency_key: uuid::Uuid::now_v7().simple().to_string(),
                    command,
                })
                .unwrap_err();
            assert!(e.contains(BOT_HOME_REFUSAL), "{e}");
        }
        let t = &rt.store.load_orchestrator_state().unwrap().threads["bot_x"];
        assert!(t.settled_at_ms.is_none() && t.archived_at_ms.is_none());
        // The internal command cannot come off the wire: it decodes as `Unsupported`, which
        // the daemon refuses.
        let v = json!({"type": "archive_bot_home_thread", "thread_id": "bot_x"});
        assert_eq!(
            serde_json::from_value::<OrchestrationCommand>(v).unwrap(),
            OrchestrationCommand::Unsupported
        );
        let v = json!({
            "idempotency_key": "k",
            "command": {"type": "archive_bot_home_thread", "thread_id": "bot_x"},
        });
        let envelope = serde_json::from_value::<CommandEnvelope>(v).unwrap();
        let e = rt.dispatch(envelope).unwrap_err();
        assert!(e.contains("unsupported_command"), "{e}");
        let t = &rt.store.load_orchestrator_state().unwrap().threads["bot_x"];
        assert!(t.archived_at_ms.is_none());
    }

    #[test]
    fn start_pass_unsettles_bot_home_threads_settled_before_the_guard() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, dir.path(), "a");
        thread(&rt, dir.path(), "bot_x");
        settle(&rt, "a");
        settle_unguarded(&rt, "bot_x");
        assert_eq!(unsettle_bot_home_threads(&rt), 1);
        let s = rt.store.load_orchestrator_state().unwrap();
        assert!(s.threads["bot_x"].settled_at_ms.is_none());
        assert!(
            s.threads["a"].settled_at_ms.is_some(),
            "other threads stay settled"
        );
        assert_eq!(
            unsettle_bot_home_threads(&rt),
            0,
            "a second start has nothing to do"
        );
    }

    #[test]
    fn archive_settled_takes_only_settled_threads_of_the_project() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, dir.path(), "a");
        thread(&rt, dir.path(), "b");
        thread(&rt, dir.path(), "c");
        settle(&rt, "a");
        settle(&rt, "b");
        let (done, failures) = archive_settled(&rt, Some("prj_a")).unwrap();
        assert_eq!(done, vec!["a".to_string()]);
        assert!(failures.is_empty());
        let (done, _) = archive_settled(&rt, None).unwrap();
        assert_eq!(done, vec!["b".to_string()]);
        assert_eq!(archived_ids(&rt).unwrap().len(), 2);
        // Settled shelf and settled count leave archived threads out; `only` lists them.
        assert!(rt.store.get_settled_threads_page(50, 0).unwrap().is_empty());
        assert_eq!(
            rt.store
                .get_shell_snapshot(rt.descriptor())
                .unwrap()
                .settled_count,
            0
        );
        let only = rt
            .store
            .get_settled_threads_page_filtered(
                50,
                0,
                fondation_store::thread_archive::ArchivedFilter::Only,
            )
            .unwrap();
        assert_eq!(only.len(), 2);
        assert_eq!(shell_ids(&rt), vec!["c".to_string()]);
    }

    #[tokio::test]
    async fn regenerate_titles_reads_the_first_user_message() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        thread(&rt, dir.path(), "t2");
        let (_, failures) = regenerate_titles(&rt, vec!["t2".into()]).await.unwrap();
        assert_eq!(failures[0].message, NO_MESSAGE_REFUSAL);
        rt.dispatch(CommandEnvelope {
            idempotency_key: "turn_t2".into(),
            command: OrchestrationCommand::QueueTurn {
                choices: Default::default(),
                thread_id: "t2".into(),
                run_id: "run_t2".into(),
                text: "Add dark mode to the onboarding\nwith details".into(),
                attachments: vec![],
                sender: None,
            },
        })
        .unwrap();
        // No account can write titles: nothing is replaced.
        let (_, failures) = regenerate_titles(&rt, vec!["t2".into()]).await.unwrap();
        assert_eq!(failures[0].message, GENERATION_REFUSAL);
        // Generation is off: the first line is the title.
        rt.store
            .put_kv(thread_titles::SETTING_KEY, &json!({ "off": true }), 1)
            .unwrap();
        let (done, failures) = regenerate_titles(&rt, vec!["t2".into()]).await.unwrap();
        assert!(failures.is_empty(), "{failures:?}");
        assert_eq!(done[0].title, "Add dark mode to the onboarding");
        let st = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(st.threads["t2"].title, "Add dark mode to the onboarding");
    }

    fn claude_instance(rt: &Arc<FondationRuntime>) {
        rt.store
            .upsert_provider_config(
                &fondation_protocol::ProviderInstanceConfig {
                    instance_id: "claude".into(),
                    label: "Claude".into(),
                    driver_kind: "claude".into(),
                    binary_path: Some("/bin/fake-claude".into()),
                    args: vec![],
                    default_model: None,
                    enabled: true,
                    appearance: Default::default(),
                },
                1,
            )
            .unwrap();
    }

    /// Fake CLI: records the commands and answers like `claude -p --output-format json`.
    fn fake_runner(
        answer: Result<&'static str, &'static str>,
    ) -> (
        thread_titles::Runner,
        Arc<parking_lot::Mutex<Vec<thread_titles::GenCommand>>>,
    ) {
        let seen = Arc::new(parking_lot::Mutex::new(Vec::new()));
        let seen2 = Arc::clone(&seen);
        let runner: thread_titles::Runner = Arc::new(move |cmd| {
            seen2.lock().push(cmd);
            Box::pin(async move {
                answer
                    .map(|t| {
                        json!({ "type": "result", "is_error": false, "result": t }).to_string()
                    })
                    .map_err(str::to_string)
            })
        });
        (runner, seen)
    }

    fn queue(rt: &Arc<FondationRuntime>, tid: &str, text: &str) {
        queue_files(rt, tid, text, &[]);
    }

    fn queue_files(rt: &Arc<FondationRuntime>, tid: &str, text: &str, files: &[&str]) {
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("turn_{tid}"),
            command: OrchestrationCommand::QueueTurn {
                choices: Default::default(),
                thread_id: tid.into(),
                run_id: format!("run_{tid}"),
                text: text.into(),
                attachments: files
                    .iter()
                    .map(|f| fondation_protocol::AssetRef {
                        hash_blake3: "0".repeat(64),
                        filename: (*f).into(),
                        mime: "image/jpeg".into(),
                        size_bytes: 3,
                    })
                    .collect(),
                sender: None,
            },
        })
        .unwrap();
    }

    fn title_of(rt: &Arc<FondationRuntime>, tid: &str) -> String {
        rt.store.load_orchestrator_state().unwrap().threads[tid]
            .title
            .clone()
    }

    #[tokio::test]
    async fn regenerate_uses_the_model_and_a_failure_keeps_the_title() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        claude_instance(&rt);
        thread(&rt, dir.path(), "t3");
        queue(
            &rt,
            "t3",
            "can you commit everything and push the branch please",
        );
        let (runner, seen) = fake_runner(Ok("\"Commit and push the branch.\""));
        let (done, failures) = regenerate_titles_with(&rt, vec!["t3".into()], &runner)
            .await
            .unwrap();
        assert!(failures.is_empty(), "{failures:?}");
        assert_eq!(done[0].title, "Commit and push the branch");
        assert_eq!(title_of(&rt, "t3"), "Commit and push the branch");
        let cmd = seen.lock()[0].clone();
        assert_eq!(cmd.program, "/bin/fake-claude");
        assert!(cmd.stdin.contains("can you commit everything"));
        // The model fails: the title stays, typed or written, and the app hears about it.
        let (runner, _) = fake_runner(Err("Not logged in"));
        let (done, failures) = regenerate_titles_with(&rt, vec!["t3".into()], &runner)
            .await
            .unwrap();
        assert!(done.is_empty(), "{done:?}");
        assert_eq!(failures[0].message, GENERATION_REFUSAL);
        assert_eq!(title_of(&rt, "t3"), "Commit and push the branch");
    }

    /// A chat of photos: the model names it from their names and the first reply.
    #[tokio::test]
    async fn regenerate_names_a_photo_chat_from_the_reply() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        claude_instance(&rt);
        thread(&rt, dir.path(), "t6");
        queue_files(&rt, "t6", "", &["Photo1.jpg"]);
        let (runner, seen) = fake_runner(Ok("Oak tree disease"));
        // No reply yet: a file name says nothing.
        let (_, failures) = regenerate_titles_with(&rt, vec!["t6".into()], &runner)
            .await
            .unwrap();
        assert_eq!(failures[0].message, NO_MESSAGE_REFUSAL);
        assert!(seen.lock().is_empty());
        rt.dispatch(CommandEnvelope {
            idempotency_key: "reply_t6".into(),
            command: OrchestrationCommand::ProviderItemUpserted {
                item: fondation_protocol::TurnItem {
                    id: "itm_reply".into(),
                    thread_id: "t6".into(),
                    run_id: "run_t6".into(),
                    ordinal: 0,
                    created_at_ms: 1,
                    updated_at_ms: 1,
                    kind: TurnItemKind::AssistantMessage {
                        text: "This oak has mildew.".into(),
                        streaming: false,
                    },
                },
            },
        })
        .unwrap();
        let (done, failures) = regenerate_titles_with(&rt, vec!["t6".into()], &runner)
            .await
            .unwrap();
        assert!(failures.is_empty(), "{failures:?}");
        assert_eq!(done[0].title, "Oak tree disease");
        let prompt = seen.lock()[0].stdin.clone();
        assert!(
            prompt.contains("Photo1.jpg") && prompt.contains("mildew"),
            "{prompt}"
        );
    }

    #[tokio::test]
    async fn auto_title_never_replaces_a_manual_rename() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        claude_instance(&rt);
        thread(&rt, dir.path(), "t4");
        queue(&rt, "t4", "Is that working");
        let first = title_of(&rt, "t4");
        assert_eq!(first, "Is that working");
        let (runner, _) = fake_runner(Ok("Connection check"));
        let got = thread_titles::auto_title(
            Arc::clone(&rt),
            runner.clone(),
            "t4".into(),
            "Is that working".into(),
        )
        .await;
        assert_eq!(got.as_deref(), Some("Connection check"));
        assert_eq!(title_of(&rt, "t4"), "Connection check");
        assert!(!thread_titles::is_user_renamed(&rt, "t4"));

        // The user renames the thread: the automatic title leaves it alone.
        rt.dispatch(CommandEnvelope {
            idempotency_key: "rename_t4".into(),
            command: OrchestrationCommand::UpdateThread {
                thread_id: "t4".into(),
                title: Some("My own name".into()),
                provider_instance_id: None,
                model_id: None,
                runtime_mode: None,
                interaction_mode: None,
                pinned: None,
                group_name: None,
                project_id: None,
            },
        })
        .unwrap();
        assert!(thread_titles::is_user_renamed(&rt, "t4"));
        let (runner, seen) = fake_runner(Ok("Other title"));
        let got = thread_titles::auto_title(Arc::clone(&rt), runner, "t4".into(), "x".into()).await;
        assert_eq!(got, None);
        assert!(seen.lock().is_empty());
        assert_eq!(title_of(&rt, "t4"), "My own name");
    }

    #[tokio::test]
    async fn off_setting_keeps_the_first_message_title() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        claude_instance(&rt);
        rt.store
            .put_kv(thread_titles::SETTING_KEY, &json!({ "off": true }), 1)
            .unwrap();
        thread(&rt, dir.path(), "t5");
        queue(&rt, "t5", "test");
        let (runner, seen) = fake_runner(Ok("Never used"));
        let got =
            thread_titles::auto_title(Arc::clone(&rt), runner, "t5".into(), "test".into()).await;
        assert_eq!(got, None);
        assert!(seen.lock().is_empty());
        assert_eq!(title_of(&rt, "t5"), "test");
    }
}
