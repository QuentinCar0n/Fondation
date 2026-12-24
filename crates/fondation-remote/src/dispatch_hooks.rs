//! The assembly's part of the core dispatch (`fondation_runtime::dispatch`, plan task 1.7c):
//! - [`RemoteDispatch`], the executor: the restart refusal and the notes taken before the
//!   decision, the replay marks after the commit, then the turn effects, the merged-thread
//!   settle, the rows of an ended run and the thread title;
//! - the command interceptors, in the order the dispatch ran them before the move: the team
//!   room's read-only refusal first, then the bot inbox (`bots_glue::intercept`).

use std::sync::{Arc, Weak};

use fondation_ext_api::{Hooks, MessageInterceptor};
use fondation_orchestrator::{Decision, OrchestratorState};
use fondation_protocol::{CommandEnvelope, CommandReceipt, OrchestrationCommand, OutboxEffect};
use fondation_runtime::{DispatchExecutor, DispatchNotes};
use fondation_store::ForkCopy;
use tracing::error;

use crate::{
    FondationRuntime, artifacts, auto_settle, boot_recovery, bots_glue, bots_native,
    bots_team_host, extension_status, follow_up_api, now_ms, restart_resume, thread_titles,
    timeline,
};

/// Registers the executor and the interceptors of `rt`, once, from `FondationRuntime::new`.
pub(crate) fn install(rt: &Arc<FondationRuntime>, hooks: &mut Hooks) {
    rt.core().set_dispatch_executor(Arc::new(RemoteDispatch {
        rt: Arc::downgrade(rt),
    }));
    hooks.add_interceptor(Arc::new(RoomReadOnly {
        rt: Arc::downgrade(rt),
    }));
    hooks.add_interceptor(Arc::new(BotInbox {
        rt: Arc::downgrade(rt),
    }));
}

/// The team room is read-only for the human: bots post their reports there.
struct RoomReadOnly {
    rt: Weak<FondationRuntime>,
}

impl MessageInterceptor for RoomReadOnly {
    fn intercept_command(
        &self,
        envelope: &CommandEnvelope,
        _internal: bool,
    ) -> Option<Result<CommandReceipt, String>> {
        let rt = self.rt.upgrade()?;
        bots_team_host::room_write_refusal(&rt, &envelope.command).map(Err)
    }
}

/// A message typed in a bot home thread goes to the bot inbox (bots_glue.rs).
struct BotInbox {
    rt: Weak<FondationRuntime>,
}

impl MessageInterceptor for BotInbox {
    fn intercept_command(
        &self,
        envelope: &CommandEnvelope,
        internal: bool,
    ) -> Option<Result<CommandReceipt, String>> {
        let rt = self.rt.upgrade()?;
        bots_glue::intercept(&rt, envelope, internal)
    }
}

/// What `dispatch` does about the thread title once a command is committed
/// (`thread_titles.rs`): ask a model after the first message, name the chat after its files when
/// that message has no text, or remember a manual rename.
enum TitleHook {
    None,
    FirstMessage(String, String),
    /// Thread, its title before the message, its new title.
    FirstFiles(String, String, String),
    UserRenamed(String),
}

impl TitleHook {
    fn of(state: &OrchestratorState, envelope: &CommandEnvelope) -> Self {
        match &envelope.command {
            OrchestrationCommand::SendTurn {
                thread_id,
                text,
                attachments,
                ..
            }
            | OrchestrationCommand::QueueTurn {
                thread_id,
                text,
                attachments,
                ..
            } => {
                let Some(title) = state
                    .threads
                    .get(thread_id)
                    // The main chat (#28) and the chat of a bot keep their name.
                    .filter(|t| t.id != fondation_protocol::main_chat::MAIN_CHAT_ID)
                    .filter(|t| !fondation_bots::guard::is_bot_home_thread(t))
                    .map(|t| &t.title)
                    .filter(|t| is_first_message(state, thread_id, t, text))
                else {
                    return TitleHook::None;
                };
                if !text.trim().is_empty() {
                    return TitleHook::FirstMessage(thread_id.clone(), text.clone());
                }
                match thread_titles::files_title(attachments) {
                    Some(name) => TitleHook::FirstFiles(thread_id.clone(), title.clone(), name),
                    None => TitleHook::None,
                }
            }
            // A subagent starts titled "[role] <start of its prompt>" (orchestrator): the model
            // writes a short title from that prompt, as for a chat's first message (#17). One that
            // was given a title keeps it (#12).
            OrchestrationCommand::DelegateSubagent {
                child_thread_id,
                prompt,
                title: None,
                ..
            } if !prompt.trim().is_empty() => {
                TitleHook::FirstMessage(child_thread_id.clone(), prompt.clone())
            }
            OrchestrationCommand::UpdateThread {
                thread_id,
                title: Some(_),
                ..
            } if !envelope
                .idempotency_key
                .starts_with(thread_titles::AUTO_KEY_PREFIX)
                && !envelope
                    .idempotency_key
                    .starts_with(thread_titles::REGEN_KEY_PREFIX) =>
            {
                TitleHook::UserRenamed(thread_id.clone())
            }
            _ => TitleHook::None,
        }
    }
}

/// The thread has no message yet and still has a placeholder title: generic, or derived from this
/// very message by the app that created it. A thread that already ran keeps its title unless it
/// is still the generic one.
fn is_first_message(state: &OrchestratorState, thread_id: &str, title: &str, text: &str) -> bool {
    if thread_titles::is_generic_title(title) {
        return true;
    }
    // Its creation is its first row (ordinal 1): a chat just created already has a next ordinal.
    let fresh = state.next_ordinal.get(thread_id).is_none_or(|n| *n <= 2)
        && state
            .thread_runs
            .get(thread_id)
            .is_none_or(|r| r.is_empty());
    fresh && thread_titles::is_seed_title(title, text)
}

/// Taken from the command before it is decided, used once its effects may run.
struct Notes {
    title_hook: TitleHook,
    /// A merged thread that was still working settles as soon as its turn ends.
    turn_ended: bool,
    /// A run ended by Stop or a failure: its open rows close (boot_recovery.rs).
    closes_run: Option<String>,
    /// The thread whose turn ended, whatever the way: an artifact it announced and never
    /// finished says so (artifacts/).
    ended_thread: Option<String>,
    /// Thread and run of a turn that starts to run: it reads what was sent for it meanwhile (#11).
    running: Option<(String, String)>,
}

struct RemoteDispatch {
    rt: Weak<FondationRuntime>,
}

impl DispatchExecutor for RemoteDispatch {
    fn begin(
        &self,
        state: &OrchestratorState,
        envelope: &CommandEnvelope,
    ) -> Result<DispatchNotes, String> {
        let notes = Notes {
            title_hook: TitleHook::of(state, envelope),
            turn_ended: matches!(
                envelope.command,
                OrchestrationCommand::CheckpointCaptured { .. }
                    | OrchestrationCommand::ProviderTurnFailed { .. }
            ),
            closes_run: match &envelope.command {
                OrchestrationCommand::CancelRun { thread_id, .. }
                | OrchestrationCommand::ProviderTurnFailed { thread_id, .. } => {
                    Some(thread_id.clone())
                }
                _ => None,
            },
            ended_thread: match &envelope.command {
                OrchestrationCommand::ProviderTurnCompleted { thread_id, .. }
                | OrchestrationCommand::CancelRun { thread_id, .. }
                | OrchestrationCommand::ProviderTurnFailed { thread_id, .. } => {
                    Some(thread_id.clone())
                }
                _ => None,
            },
            running: match &envelope.command {
                OrchestrationCommand::ProviderTurnStarted { thread_id, run_id } => {
                    Some((thread_id.clone(), run_id.clone()))
                }
                _ => None,
            },
        };
        // A restart in progress: no new turn while draining, nothing at all once frozen,
        // so the turns it interrupts stay in flight for the next boot to resume.
        if let Some(rt) = self.rt.upgrade()
            && let Some(reason) = restart_resume::refusal(&rt.lifecycle, &envelope.command)
        {
            return Err(reason.to_string());
        }
        // #12: an agent that cannot reach the sub-agent tools cannot coordinate.
        if let Some(rt) = self.rt.upgrade()
            && let Some(reason) = crate::coordinator::mode_refusal(&rt, state, &envelope.command)
        {
            return Err(reason);
        }
        if let Some(rt) = self.rt.upgrade()
            && let Some(reason) = thread_titles::auto_title_refusal(&rt, state, envelope)
        {
            return Err(reason);
        }
        Ok(Box::new(notes))
    }

    fn committed(&self, decision: &Decision, fork: Option<&ForkCopy>) {
        let Some(rt) = self.rt.upgrade() else {
            return;
        };
        if let Some(f) = fork {
            // Session neuve sur le fork : son premier tour reçoit la conversation copiée.
            timeline::mark_context_replay(&rt.store, &f.target_thread_id);
        }
        // Provider switch: the fresh session on the new provider gets the conversation so
        // far (the old provider's native session cannot carry over).
        for ev in &decision.events {
            if let fondation_protocol::DomainEvent::ContextHandoffCreated {
                thread_id,
                summary,
                ..
            } = ev
            {
                timeline::mark_handoff_replay(&rt.store, thread_id, summary);
            }
            if let fondation_protocol::DomainEvent::ThreadDeleted { thread_id } = ev {
                extension_status::forget(thread_id);
            }
            follow_up_api::on_event(&rt, ev);
        }
    }

    fn after(&self, effects: Vec<OutboxEffect>, notes: DispatchNotes) {
        let Some(rt) = self.rt.upgrade() else {
            return;
        };
        let Ok(notes) = notes.downcast::<Notes>() else {
            error!("dispatch_notes_of_another_executor");
            return;
        };
        // B6: a worktree asked for by this decision is marked before any effect starts, so the
        // turn of the same decision waits for it.
        for eff in &effects {
            if let OutboxEffect::EnsureWorktree { thread_id, .. } = eff {
                rt.worktree_gates.open(thread_id);
            }
        }
        for eff in effects {
            let rt = Arc::clone(&rt);
            // B5: a turn effect that panics must not leave its run "working". A native bot turn
            // is closed by its run host (bots_native.rs), which cancels a lost job itself.
            let turn = match &eff {
                OutboxEffect::StartProviderTurn {
                    thread_id,
                    run_id,
                    provider_instance_id,
                    ..
                } if provider_instance_id != bots_native::NATIVE_INSTANCE_ID => {
                    Some((thread_id.clone(), run_id.clone()))
                }
                _ => None,
            };
            tokio::spawn(async move {
                let inner = tokio::spawn({
                    let rt = Arc::clone(&rt);
                    async move { rt.execute_effect(eff).await }
                });
                if let Err(e) = inner.await
                    && let Some((thread_id, run_id)) = turn
                {
                    error!(thread_id = %thread_id, run_id = %run_id, error = %e, "provider_turn_effect_panicked");
                    rt.end_orphaned_run(&thread_id, &run_id, "the turn effect panicked")
                        .await;
                }
            });
        }

        if let Some((thread_id, run_id)) = &notes.running {
            crate::coordinator::context_read(&rt.store, thread_id);
            follow_up_api::deliver_held(&rt, thread_id, run_id);
        }
        if notes.turn_ended {
            auto_settle::settle_merged_due(&rt, now_ms());
        }
        if let Some(thread_id) = &notes.closes_run {
            boot_recovery::close_rows_of_ended_run(&rt, thread_id);
        }
        if let Some(thread_id) = &notes.ended_thread {
            artifacts::settle_thread(&rt, thread_id);
            thread_titles::spawn_title_after_reply(&rt, thread_id);
        }
        match notes.title_hook {
            TitleHook::FirstMessage(id, text) => thread_titles::spawn_auto_title(&rt, id, text),
            TitleHook::FirstFiles(id, seed, title) => {
                thread_titles::title_from_files(&rt, &id, &seed, title);
            }
            TitleHook::UserRenamed(id) => thread_titles::mark_user_renamed(&rt, &id),
            TitleHook::None => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_new_chat_titled_by_its_first_message_gets_a_model_title() {
        let mut state = OrchestratorState::default();
        let msg = "Montre le plan /todo";
        // The apps create the chat at the first message, titled with it (#22).
        assert!(is_first_message(&state, "t1", "Montre le plan /todo", msg));
        assert!(is_first_message(&state, "t1", "New thread", msg));
        // A title the user chose is kept.
        assert!(!is_first_message(
            &state,
            "t1",
            "#12 Background agents",
            msg
        ));
        // The row of its creation is not a message.
        state.next_ordinal.insert("t1".into(), 2);
        assert!(is_first_message(&state, "t1", "Montre le plan", msg));
        // Once the thread has messages, only the generic title is replaced.
        state.next_ordinal.insert("t1".into(), 4);
        assert!(!is_first_message(&state, "t1", "Montre le plan", msg));
        assert!(is_first_message(&state, "t1", "New thread", msg));
        state.thread_runs.insert("t2".into(), vec!["r1".into()]);
        assert!(!is_first_message(&state, "t2", "Montre le plan", msg));
    }

    #[test]
    fn a_new_subagent_gets_a_model_title_from_its_prompt() {
        let state = OrchestratorState::default();
        let envelope = |prompt: &str, title: Option<&str>| CommandEnvelope {
            idempotency_key: "k1".into(),
            command: OrchestrationCommand::DelegateSubagent {
                title: title.map(Into::into),
                parent_thread_id: "t1".into(),
                child_thread_id: "t1_sub".into(),
                role: "Explore".into(),
                prompt: prompt.into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                use_worktree: false,
            },
        };
        match TitleHook::of(&state, &envelope("Map the reconnect flow", None)) {
            TitleHook::FirstMessage(id, text) => {
                assert_eq!(id, "t1_sub");
                assert_eq!(text, "Map the reconnect flow");
            }
            _ => panic!("a subagent with a prompt asks the model for a title"),
        }
        assert!(matches!(
            TitleHook::of(&state, &envelope("  ", None)),
            TitleHook::None
        ));
        // The coordinator named it: its card keeps that name (#12).
        assert!(matches!(
            TitleHook::of(&state, &envelope("Map it", Some("Check the links"))),
            TitleHook::None
        ));
    }
}
