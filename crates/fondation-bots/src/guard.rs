//! Bot rules on client commands, run before the orchestrator decides (moved out of
//! `fondation-orchestrator` so the core knows nothing of bots).
//!
//! Two guards, registered as hooks by the assembly:
//! - [`BotProjectReservation`]: a `prj_bot_` project and a `bot:` home thread are made by the
//!   bots runtime only (`dispatch_bot_runtime` skips this guard);
//! - [`BotHomeGuard`]: a bot's home thread is never settled, archived, moved or deleted by a
//!   client.
//!
//! Refusals keep the same [`OrchestratorError`] variants, so the wire strings clients show stay
//! byte-identical.

use std::sync::Arc;

use fondation_ext_api::{CommandGuard, GuardDecision, Hooks, Namespaces};
use fondation_orchestrator::{OrchestratorError, OrchestratorState};
use fondation_protocol::{OrchestrationCommand, ThreadSummary};

/// Link origin prefix of a bot's home thread (`bot:<id>`).
pub const HOME_LINK_PREFIX: &str = "bot:";
/// Project id prefix of a bot's project (`prj_bot_<id>`).
pub const PROJECT_PREFIX: &str = "prj_bot_";

/// A bot's home thread: `link_origin` `bot:<id>`, the only mark the bot sets on it. Forks and
/// subagent threads also live in `prj_bot_<id>` but carry `fork` / `delegate`: they are ordinary
/// threads. A home thread is never settled or archived by a client: deleting the bot is the only
/// path that archives it (`ArchiveBotHomeThread`).
pub fn is_bot_home_thread(thread: &ThreadSummary) -> bool {
    thread
        .link_origin
        .as_deref()
        .is_some_and(|o| o.starts_with(HOME_LINK_PREFIX))
}

/// Project of a bot (`prj_bot_<id>`): it holds the bot's home thread, and its folder is the bot's.
pub fn is_bot_project(project_id: &str) -> bool {
    project_id.starts_with(PROJECT_PREFIX)
}

/// The one guard of a bot's home thread, run before the orchestrator decides any command. A
/// client command that would remove the home thread, re-home it or change where it runs is
/// refused:
/// - `SettleThread { settled: true }`, `ArchiveThread { archived: true }`: `BotHomeThread`;
/// - `DeleteThread` while not archived, `DeleteProject` of a project holding one that is not
///   archived: `BotHomeThreadDelete` (a deleted bot leaves it archived, so it can go then);
/// - `UpdateThread` to another project, `WorktreeBound`, `UpdateProject` with a new folder of a
///   `prj_bot_` project: `BotHomeThreadMove`;
/// - `ArchiveThread { archived: false }` of an archived home thread (its bot was deleted):
///   `DeletedBotHomeThread`;
/// - for any thread, `UpdateThread` into a `prj_bot_` project: `MoveIntoBotProject`;
/// - `AutoSettleThread` of a home thread: `AutoSettleRejected("bot home thread")`, however long
///   the bot stays idle.
///
/// Everything else stays allowed: rename, pin, snooze, model, effort, runtime mode (clamped per
/// turn by the bot), fork, unsettle, unarchive. Bot deletion archives with `ArchiveBotHomeThread`,
/// which no client can send.
pub fn guard_bot_home_thread(
    state: &OrchestratorState,
    cmd: &OrchestrationCommand,
) -> Result<(), OrchestratorError> {
    let home = |thread_id: &str| {
        state
            .threads
            .get(thread_id)
            .filter(|t| is_bot_home_thread(t))
    };
    match cmd {
        OrchestrationCommand::SettleThread {
            thread_id,
            settled: true,
        }
        | OrchestrationCommand::ArchiveThread {
            thread_id,
            archived: true,
        } if home(thread_id).is_some() => Err(OrchestratorError::BotHomeThread),
        OrchestrationCommand::ArchiveThread {
            thread_id,
            archived: false,
        } if home(thread_id).is_some_and(|t| t.archived_at_ms.is_some()) => {
            Err(OrchestratorError::DeletedBotHomeThread)
        }
        OrchestrationCommand::AutoSettleThread { thread_id, .. } if home(thread_id).is_some() => {
            Err(OrchestratorError::AutoSettleRejected("bot home thread"))
        }
        OrchestrationCommand::DeleteThread { thread_id }
            if home(thread_id).is_some_and(|t| t.archived_at_ms.is_none()) =>
        {
            Err(OrchestratorError::BotHomeThreadDelete)
        }
        OrchestrationCommand::DeleteProject { project_id }
            if state.threads.values().any(|t| {
                &t.project_id == project_id && is_bot_home_thread(t) && t.archived_at_ms.is_none()
            }) =>
        {
            Err(OrchestratorError::BotHomeThreadDelete)
        }
        OrchestrationCommand::UpdateThread {
            thread_id,
            project_id: Some(to),
            ..
        } if home(thread_id).is_some_and(|t| &t.project_id != to) => {
            Err(OrchestratorError::BotHomeThreadMove)
        }
        OrchestrationCommand::UpdateThread {
            thread_id,
            project_id: Some(to),
            ..
        } if is_bot_project(to)
            && state
                .threads
                .get(thread_id)
                .is_some_and(|t| &t.project_id != to) =>
        {
            Err(OrchestratorError::MoveIntoBotProject)
        }
        OrchestrationCommand::WorktreeBound { thread_id, .. } if home(thread_id).is_some() => {
            Err(OrchestratorError::BotHomeThreadMove)
        }
        OrchestrationCommand::UpdateProject {
            project_id,
            root_path: Some(root),
            ..
        } if is_bot_project(project_id)
            && !root.trim().is_empty()
            && state
                .projects
                .get(project_id)
                .is_some_and(|p| &p.root_path != root) =>
        {
            Err(OrchestratorError::BotHomeThreadMove)
        }
        _ => Ok(()),
    }
}

/// A `prj_bot_` project and a `bot:` home thread are made by the bots runtime only. Refused to
/// clients (`BotProjectReserved`):
/// - `CreateProject` of a `prj_bot_` id;
/// - `CreateThread` with a `bot:` link, anywhere;
/// - `CreateThread` in a `prj_bot_` project without a parent thread of that same project that is
///   not archived.
///
/// A child of a thread already in the bot's project stays allowed: a side chat, or a thread the
/// provider creates during a bot turn (`created_by_tool`, workflow members). Like forks and
/// subagents, it is an ordinary thread that can be archived and deleted.
pub fn guard_bot_project_reserved(
    state: &OrchestratorState,
    cmd: &OrchestrationCommand,
) -> Result<(), OrchestratorError> {
    let reserved = match cmd {
        OrchestrationCommand::CreateProject { project_id, .. } => is_bot_project(project_id),
        OrchestrationCommand::CreateThread {
            project_id,
            link_origin,
            parent_thread_id,
            ..
        } => {
            let bot_link = link_origin
                .as_deref()
                .is_some_and(|o| o.starts_with(HOME_LINK_PREFIX));
            // A live parent only: once the bot is deleted its threads are archived, and nothing
            // new attaches to them (R7-m1).
            let child_of_project = parent_thread_id
                .as_deref()
                .and_then(|p| state.threads.get(p))
                .is_some_and(|parent| {
                    &parent.project_id == project_id && parent.archived_at_ms.is_none()
                });
            bot_link || (is_bot_project(project_id) && !child_of_project)
        }
        _ => false,
    };
    if reserved {
        return Err(OrchestratorError::BotProjectReserved);
    }
    Ok(())
}

fn decision(r: Result<(), OrchestratorError>) -> GuardDecision {
    match r {
        Ok(()) => GuardDecision::Allow,
        Err(e) => GuardDecision::Deny(e.to_string()),
    }
}

/// [`guard_bot_project_reserved`] as a hook. The bots runtime's own commands skip it.
pub struct BotProjectReservation;

impl CommandGuard for BotProjectReservation {
    fn guard(&self, state: &OrchestratorState, cmd: &OrchestrationCommand) -> GuardDecision {
        decision(guard_bot_project_reserved(state, cmd))
    }

    fn applies_to_internal(&self) -> bool {
        false
    }
}

/// [`guard_bot_home_thread`] as a hook. Applies to every caller, the bots runtime included.
pub struct BotHomeGuard;

impl CommandGuard for BotHomeGuard {
    fn guard(&self, state: &OrchestratorState, cmd: &OrchestrationCommand) -> GuardDecision {
        decision(guard_bot_home_thread(state, cmd))
    }
}

/// Bot projects are reserved: the core never picks one as a default project.
pub struct BotNamespaces;

impl Namespaces for BotNamespaces {
    fn reserved_project_prefixes(&self) -> &[&'static str] {
        &[PROJECT_PREFIX]
    }
}

/// Registers the bot guards and namespaces, in the order `decide` ran them before the move:
/// the project reservation first, then the home-thread guard.
pub fn install(hooks: &mut Hooks) {
    hooks.add_guard(Arc::new(BotProjectReservation));
    hooks.add_guard(Arc::new(BotHomeGuard));
    hooks.add_namespaces(Arc::new(BotNamespaces));
}

#[cfg(test)]
mod tests;
