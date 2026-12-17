//! The bot team's daemon side (bots P4): the shared team room thread and the team notices.
//!
//! - [`RuntimeTeamHost`] is the `TeamHost` of `fondation_bots::team::TeamService`: it creates
//!   the "Team room" thread in the built-in "No project" project, posts each member's report
//!   there as a message from that bot, and posts notices (chain halts) as system notices.
//! - [`room_write_refusal`]: the room is read-only for the human. `dispatch` refuses a
//!   `SendTurn` or `QueueTurn` on the room thread; the apps show an explanation bar instead of
//!   the composer.

use std::sync::{Arc, Weak};

use fondation_bots::Bot;
use fondation_bots::team::{ROOM_KEY, RoomSettings, TeamHost};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, QueuedSender, RuntimeMode, TurnItem,
    TurnItemKind,
};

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
}

impl RuntimeTeamHost {
    pub fn new(rt: &Arc<FondationRuntime>) -> Self {
        Self {
            rt: Arc::downgrade(rt),
        }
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
        ensure_no_project(&rt, &default_root())?;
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

    /// Present and not archived.
    async fn thread_exists(&self, thread_id: &str) -> bool {
        let Ok(rt) = self.rt() else { return false };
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
        post_item(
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
        post_item(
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

/// Refusal of a message or queued message the user writes in the team room thread.
pub fn room_write_refusal(rt: &FondationRuntime, cmd: &OrchestrationCommand) -> Option<String> {
    let thread_id = match cmd {
        OrchestrationCommand::SendTurn { thread_id, .. }
        | OrchestrationCommand::QueueTurn { thread_id, .. } => thread_id,
        _ => return None,
    };
    if room_thread_id(rt).as_deref() != Some(thread_id.as_str()) {
        return None;
    }
    tracing::info!("bots_room_write_refused");
    Some(ROOM_READ_ONLY.to_string())
}
