//! Who a chat asks for when it needs a saved secret: the bot, the automation or the scheduled
//! task it works for. An "always" approval is bound to this answer, so a chat that works for one
//! of them never passes for its whole project, also when the answer cannot be found.

use std::sync::Arc;

use fondation_bots::guard::HOME_LINK_PREFIX;
use fondation_protocol::ThreadSummary;
use fondation_runtime::secrets::Requester;

use crate::memory_backup::central::audience;
use crate::{FondationRuntime, automations_glue, bots_glue, chat_family};

/// A chat works for somebody, and nobody can say for whom.
struct Unknown;

/// `None`: the chat stands for its project. A task that an agent delegated and a chat that it
/// started work for whoever that agent works for. A fork or a side chat that the user opened is a
/// chat of its own.
pub(super) fn requester(rt: &Arc<FondationRuntime>, thread_id: &str) -> Option<Requester> {
    let unknown = || Some(Requester::unknown(thread_id));
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return unknown();
    };
    let mut at = state.threads.get(thread_id)?;
    for _ in 0..64 {
        match works_for(rt, at) {
            Ok(None) => {}
            Ok(found) => return found,
            Err(Unknown) => return unknown(),
        }
        match chat_family::parent_of(rt, at) {
            Ok(None) => return None,
            Ok(Some(up)) => match state.threads.get(&up) {
                Some(up) => at = up,
                // Its chat was deleted, and what it worked for with it.
                None => return unknown(),
            },
            Err(_) => return unknown(),
        }
    }
    unknown()
}

fn works_for(rt: &Arc<FondationRuntime>, t: &ThreadSummary) -> Result<Option<Requester>, Unknown> {
    if let Some(bots) = rt.bots()
        && let Some(b) = bots.store.bot_by_home_thread(&t.id).map_err(|_| Unknown)?
    {
        return Ok(Some(named("bot", &b.id, b.name)));
    }
    let origin = t.link_origin.as_deref().unwrap_or("");
    if let Some(id) = origin
        .strip_prefix(HOME_LINK_PREFIX)
        .or_else(|| bots_glue::bot_of_origin(origin))
    {
        return Ok(Some(bot(rt, id)));
    }
    if let Some(id) = origin.strip_prefix("schedule:") {
        return Ok(Some(task(rt, id)));
    }
    if origin == "automation" {
        return automation(rt, &t.id).map(Some);
    }
    // A scheduled task can also write in a chat of the user: the turn is the task's.
    let sender = audience::current_messages(rt, &t.id)
        .into_iter()
        .find_map(|(sender, _)| sender?.task_id);
    Ok(sender.map(|id| task(rt, &id)))
}

fn named(kind: &str, id: &str, name: String) -> Requester {
    Requester {
        key: format!("{kind}:{id}"),
        title: match (kind, name.trim()) {
            ("automation", "") => "an automation".into(),
            ("schedule", "") => "a scheduled task".into(),
            ("schedule", name) => format!("the scheduled task {name}"),
            (_, "") => format!("a {kind}"),
            (_, name) => format!("the {kind} {name}"),
        },
    }
}

fn bot(rt: &FondationRuntime, id: &str) -> Requester {
    let name = rt
        .bots()
        .and_then(|b| b.store.get_bot(id).ok().flatten())
        .map(|b| b.name);
    named("bot", id, name.unwrap_or_default())
}

/// A task that a bot made is the bot's.
fn task(rt: &FondationRuntime, id: &str) -> Requester {
    if let Some(of) = bots_glue::bot_of_task(id) {
        return bot(rt, of);
    }
    let title = rt
        .store
        .list_scheduled_tasks()
        .ok()
        .and_then(|l| l.into_iter().find(|t| t.id == id).map(|t| t.title));
    named("schedule", id, title.unwrap_or_default())
}

fn automation(rt: &FondationRuntime, thread_id: &str) -> Result<Requester, Unknown> {
    let store = &automations_glue::runtime(rt).ok_or(Unknown)?.store;
    let id = store
        .automation_of_thread(thread_id)
        .ok()
        .flatten()
        .ok_or(Unknown)?;
    let name = store.get(&id).ok().flatten().map(|a| a.name);
    Ok(named("automation", &id, name.unwrap_or_default()))
}

#[cfg(test)]
#[path = "secret_requester_tests.rs"]
mod tests;
