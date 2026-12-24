//! Messages a person sends to a bot while it works (#11). They wait in the inbox of the bot, not in
//! the turn queue: the queue routes show, count, edit and remove them from here, and their files
//! wait in a KV row until the turn of the bot starts.

use fondation_bots::{Bot, BotEngine};
use fondation_bots::{InboxOrigin, InboxSource, InboxState, NewInboxEntry, PushOutcome};
use fondation_protocol::{AssetRef, QueuedTurn};

use crate::{FondationRuntime, now_ms};

/// Answer to files sent to a bot whose engine reads text only.
const NO_FILES: &str = "This bot can't read files. Send the text alone.";

fn files_key(run_id: &str) -> String {
    format!("bot_files/{run_id}")
}

fn files(rt: &FondationRuntime, run_id: &str) -> Vec<AssetRef> {
    rt.store
        .get_kv(&files_key(run_id))
        .ok()
        .flatten()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default()
}

/// Puts message `run_id` in the inbox of `bot`, once. `true`: the bot has something new to do.
pub(crate) fn push(
    rt: &FondationRuntime,
    bot: &Bot,
    run_id: &str,
    text: &str,
    attachments: &[AssetRef],
) -> Result<bool, String> {
    let bots = rt.bots().ok_or(crate::bots_glue::BOTS_NOT_READY)?;
    if !attachments.is_empty() {
        if matches!(bot.engine, BotEngine::Native { .. }) {
            return Err(NO_FILES.into());
        }
        // Before the entry: the bot may take it at once.
        rt.store
            .put_kv(
                &files_key(run_id),
                &serde_json::json!(attachments),
                now_ms(),
            )
            .map_err(|e| e.to_string())?;
    }
    let pushed = bots
        .store
        .push_inbox(
            NewInboxEntry {
                bot_id: bot.id.clone(),
                source: InboxSource::App,
                source_ref: Some(run_id.into()),
                coalesce_key: None,
                body: text.into(),
                origin: InboxOrigin::Local,
            },
            now_ms(),
        )
        .map_err(|e| e.to_string())?;
    match pushed {
        PushOutcome::Duplicate(e) => {
            if e.state != InboxState::Pending {
                let _ = rt.store.delete_kv(&files_key(run_id));
            }
            Ok(false)
        }
        _ => {
            publish(rt, &bot.home_thread_id);
            Ok(true)
        }
    }
}

/// The bot of home thread `thread_id`, if it is one.
fn bot_of(rt: &FondationRuntime, thread_id: &str) -> Option<Bot> {
    rt.bots()?.store.bot_by_home_thread(thread_id).ok()?
}

/// The messages of the person that wait for the bot of `thread_id`, next one first.
pub(crate) fn waiting(rt: &FondationRuntime, thread_id: &str) -> Vec<QueuedTurn> {
    let Some(bot) = bot_of(rt, thread_id) else {
        return vec![];
    };
    let pending = rt
        .bots()
        .and_then(|b| b.store.pending(&bot.id).ok())
        .unwrap_or_default();
    pending
        .into_iter()
        .filter(|e| e.source == InboxSource::App)
        .map(|e| {
            let run_id = e.source_ref.unwrap_or(e.id);
            QueuedTurn {
                attachments: files(rt, &run_id),
                run_id,
                text: e.body,
                queued_at_ms: e.created_at,
                sender: None,
                choices: Default::default(),
            }
        })
        .collect()
}

/// Counts the waiting messages again and tells the apps.
fn publish(rt: &FondationRuntime, thread_id: &str) {
    let n = waiting(rt, thread_id).len() as u32;
    if rt.store.set_waiting_elsewhere(thread_id, n) {
        rt.publish_queue_change(thread_id);
    }
}

/// Counts what each bot has waiting, when the daemon starts.
pub(crate) fn count_all(rt: &FondationRuntime) {
    let bots = rt.bots().and_then(|b| b.store.list_bots().ok());
    for bot in bots.unwrap_or_default() {
        publish(rt, &bot.home_thread_id);
    }
}

/// Removes waiting message `run_id`. `false`: the bot has taken it, or it was never there.
pub(crate) fn remove(rt: &FondationRuntime, thread_id: &str, run_id: &str) -> bool {
    let removed = bot_of(rt, thread_id).is_some_and(|bot| {
        rt.bots()
            .is_some_and(|b| b.store.remove_waiting(&bot.id, run_id).unwrap_or(false))
    });
    if removed {
        let _ = rt.store.delete_kv(&files_key(run_id));
        publish(rt, thread_id);
    }
    removed
}

/// Changes waiting message `run_id`. `keep`: the blake3 hashes of the files it keeps.
pub(crate) fn edit(
    rt: &FondationRuntime,
    thread_id: &str,
    run_id: &str,
    text: &str,
    keep: Option<&[String]>,
) -> bool {
    let edited = bot_of(rt, thread_id).is_some_and(|bot| {
        rt.bots()
            .is_some_and(|b| b.store.edit_waiting(&bot.id, run_id, text).unwrap_or(false))
    });
    if edited && let Some(keep) = keep {
        let mut left = files(rt, run_id);
        left.retain(|a| keep.contains(&a.hash_blake3));
        let _ = rt
            .store
            .put_kv(&files_key(run_id), &serde_json::json!(left), now_ms());
    }
    edited
}

/// The bot starts the turn of message `run_id`: its files, once.
pub(crate) fn take_files(rt: &FondationRuntime, thread_id: &str, run_id: &str) -> Vec<AssetRef> {
    publish(rt, thread_id);
    let files = files(rt, run_id);
    if !files.is_empty() {
        let _ = rt.store.delete_kv(&files_key(run_id));
    }
    files
}

#[cfg(test)]
#[path = "bot_queue_tests.rs"]
mod tests;
