//! The bot team's daemon side (bots P4): the shared team room thread and the team notices.
//!
//! - [`RuntimeTeamHost`] is the `TeamHost` of `fondation_bots::team::TeamService`: it creates
//!   the "Team room" thread in the built-in "No project" project, posts each member's report
//!   there as a message from that bot, and posts notices (chain halts) as system notices.
//! - [`room_write_refusal`]: the room is read-only for the human. `dispatch` refuses a
//!   `SendTurn`, `QueueTurn`, `ApprovePlan` or `TriggerCompaction` on the room thread or an
//!   earlier one (`bots.room.retired`); `/api/dispatch` and the goal route answer 409
//!   `room_read_only` ([`room_read_only_response`]) before any state changes. The apps show an
//!   explanation bar instead of the composer.

use std::sync::{Arc, Weak};

use axum::Json;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use fondation_bots::Bot;
use fondation_bots::error_codes as codes;
use fondation_bots::team::{ROOM_KEY, RoomSettings, TeamHost, retired_room_threads};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, QueuedSender, RuntimeMode, TurnItem,
    TurnItemKind,
};
use parking_lot::Mutex;

use crate::no_project::{NO_PROJECT_ID, default_root, ensure_no_project};
use crate::{FondationRuntime, managed_policy, now_ms};

/// Run id of the bots' posts in the room.
pub const ROOM_RUN_ID: &str = "bot_room";
/// Answer of a `SendTurn` or `QueueTurn` on the room thread.
pub const ROOM_READ_ONLY: &str =
    "The team room is read-only: bots post their reports here. Write to a bot in its own thread.";

const DAEMON_GONE: &str = "The daemon is shutting down";

/// `TeamHost` over the daemon. Holds the runtime weakly: the runtime owns the bots runtime,
/// which owns the team service and this host.
pub struct RuntimeTeamHost {
    pub rt: Weak<FondationRuntime>,
    /// Held from reading the next ordinal to the commit of each post: two members finishing
    /// at once would otherwise take the same ordinal, and the second post would be lost.
    posting: Mutex<()>,
}

impl RuntimeTeamHost {
    pub fn new(rt: &Arc<FondationRuntime>) -> Self {
        Self {
            rt: Arc::downgrade(rt),
            posting: Mutex::new(()),
        }
    }

    /// [`post_item`], one post at a time.
    fn post(
        &self,
        rt: &Arc<FondationRuntime>,
        thread_id: &str,
        run_id: String,
        kind: TurnItemKind,
    ) -> Result<(), String> {
        let _one = self.posting.lock();
        post_item(rt, thread_id, run_id, kind)
    }

    fn rt(&self) -> Result<Arc<FondationRuntime>, String> {
        self.rt.upgrade().ok_or_else(|| DAEMON_GONE.to_string())
    }
}

/// Upserts `kind` as a new item at the end of `thread_id`, under `run_id`.
fn post_item(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    run_id: String,
    kind: TurnItemKind,
) -> Result<(), String> {
    let now = now_ms();
    let item = TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        thread_id: thread_id.to_string(),
        run_id,
        ordinal: rt.next_ordinal(thread_id),
        created_at_ms: now,
        updated_at_ms: now,
        kind,
    };
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("bot_room_item_{}", item.id),
        command: OrchestrationCommand::ProviderItemUpserted { item },
    })
    .map(|_| ())
}

#[async_trait::async_trait]
impl TeamHost for RuntimeTeamHost {
    /// A thread of the "No project" project (created first if needed), on that project's
    /// default provider, in Supervised mode and without a worktree.
    async fn create_room_thread(&self, title: &str) -> Result<String, String> {
        let rt = self.rt()?;
        ensure_no_project(rt.core(), &default_root())?;
        let state = rt
            .store
            .load_orchestrator_state()
            .map_err(|e| e.to_string())?;
        let provider = state
            .projects
            .get(NO_PROJECT_ID)
            .map(|p| p.default_provider_instance_id.clone())
            .ok_or_else(|| "the No project project is missing".to_string())?;
        let thread_id = format!("thr_{}", uuid::Uuid::now_v7().simple());
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("bot_room_thread_{thread_id}"),
            command: OrchestrationCommand::CreateThread {
                thread_id: thread_id.clone(),
                project_id: NO_PROJECT_ID.into(),
                title: title.to_string(),
                provider_instance_id: provider,
                model_id: None,
                runtime_mode: managed_policy::clamp_runtime_mode(RuntimeMode::Supervised),
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        })?;
        Ok(thread_id)
    }

    /// Present and not archived. Unknown (daemon going away, state unreadable) is not gone:
    /// only a thread known to be gone turns the room off.
    async fn thread_exists(&self, thread_id: &str) -> bool {
        let Ok(rt) = self.rt() else { return true };
        match rt.store.load_orchestrator_state() {
            Ok(state) => state
                .threads
                .get(thread_id)
                .is_some_and(|t| t.archived_at_ms.is_none()),
            Err(e) => {
                // Unreadable is not gone: keep the room, the post fails and is logged.
                tracing::warn!(error = %e, "bots_room_state_read_failed");
                true
            }
        }
    }

    /// A message from `author`: the bot's name and home thread are its sender.
    async fn post_to_room(&self, thread_id: &str, author: &Bot, text: &str) -> Result<(), String> {
        let rt = self.rt()?;
        self.post(
            &rt,
            thread_id,
            ROOM_RUN_ID.to_string(),
            TurnItemKind::UserMessage {
                text: text.to_string(),
                attachments: vec![],
                is_steer: false,
                sender: Some(QueuedSender {
                    attribution: "agent".into(),
                    label: Some(author.name.clone()),
                    thread_id: Some(author.home_thread_id.clone()),
                    task_id: None,
                }),
            },
        )
    }

    async fn post_notice(&self, thread_id: &str, level: &str, message: &str) -> Result<(), String> {
        let rt = self.rt()?;
        let run_id = if room_thread_id(&rt).as_deref() == Some(thread_id) {
            ROOM_RUN_ID.to_string()
        } else {
            crate::bots_glue::report_run_id(&rt, thread_id)
        };
        self.post(
            &rt,
            thread_id,
            run_id,
            TurnItemKind::SystemNotice {
                level: level.to_string(),
                message: message.to_string(),
            },
        )
    }
}

/// The stored room thread (`bots.room.threadId`), on or off.
fn room_thread_id(rt: &FondationRuntime) -> Option<String> {
    let v = rt.store.get_kv(ROOM_KEY).ok().flatten()?;
    serde_json::from_value::<RoomSettings>(v).ok()?.thread_id
}

/// Whether `thread_id` is the team room thread (on or off) or an earlier one.
pub fn is_room_thread(rt: &FondationRuntime, thread_id: &str) -> bool {
    room_thread_id(rt).as_deref() == Some(thread_id)
        || retired_room_threads(&rt.store)
            .iter()
            .any(|id| id == thread_id)
}

/// Refusal of what the human could add to the team room: a message, a queued message (a
/// `/goal` command included), a plan answer or a compaction.
pub fn room_write_refusal(rt: &FondationRuntime, cmd: &OrchestrationCommand) -> Option<String> {
    let thread_id = match cmd {
        OrchestrationCommand::SendTurn { thread_id, .. }
        | OrchestrationCommand::QueueTurn { thread_id, .. }
        | OrchestrationCommand::ApprovePlan { thread_id, .. }
        | OrchestrationCommand::TriggerCompaction { thread_id, .. } => thread_id,
        _ => return None,
    };
    if !is_room_thread(rt, thread_id) {
        return None;
    }
    tracing::info!("bots_room_write_refused");
    Some(ROOM_READ_ONLY.to_string())
}

/// The HTTP answer of a room refusal: 409 `{"error", "code": "room_read_only"}`.
pub fn room_read_only_response() -> Response {
    (
        StatusCode::CONFLICT,
        Json(codes::body(codes::ROOM_READ_ONLY, ROOM_READ_ONLY)),
    )
        .into_response()
}

/// `/api/dispatch`: the room refusal as [`room_read_only_response`], checked before any
/// other handling (a `/goal` command would otherwise store its goal first).
pub fn room_dispatch_refusal(
    rt: &FondationRuntime,
    cmd: &OrchestrationCommand,
) -> Option<Response> {
    room_write_refusal(rt, cmd).map(|_| room_read_only_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Review M1: a host whose runtime is gone does not call the room gone (the team would
    /// turn the room off for good); its post fails instead.
    #[tokio::test]
    async fn gone_runtime_is_not_a_gone_room() {
        let host = RuntimeTeamHost {
            rt: Weak::new(),
            posting: Mutex::new(()),
        };
        assert!(host.thread_exists("thr_room").await);
        assert!(
            host.post_notice("thr_room", "bot_chain_halted", "x")
                .await
                .is_err()
        );
    }
}
