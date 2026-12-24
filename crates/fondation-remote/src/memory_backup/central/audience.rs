//! Who a turn answers (#15). The person's own memories, and the right to write new ones, belong
//! to their own messages: a guest of a shared chat, or somebody who writes to a bot from a
//! channel, gets an agent that knows the project only.

use std::sync::Arc;

use fondation_memory::Scope;
use fondation_protocol::{QueuedSender, TurnItem, TurnItemKind};

use crate::FondationRuntime;

/// Why a memory tool does not answer in such a turn.
pub const REFUSED: &str = "This message is not from the user: their memories and other chats stay closed, and nothing is saved.";

/// Senders who may not be the person. The daemon cannot tell which allowed person of a channel
/// is the owner, so all of them count.
fn is_outsider(s: &QueuedSender) -> bool {
    s.attribution == "guest"
        || (s.attribution == "agent"
            && s.thread_id.is_none()
            && matches!(s.label.as_deref(), Some("telegram" | "imessage")))
}

/// Whether these items, newest first, end in a turn that answers an outsider. The daemon's own
/// messages (a retry, a turn resumed after a restart) speak for the message before them.
fn answers_outsider(newest_first: impl Iterator<Item = TurnItem>) -> bool {
    let mut run: Option<String> = None;
    for item in newest_first {
        if run.as_ref().is_some_and(|r| *r != item.run_id) {
            return false;
        }
        let TurnItemKind::UserMessage { sender, .. } = &item.kind else {
            continue;
        };
        match sender {
            Some(s) if is_outsider(s) => return true,
            Some(s) if s.attribution == "app" => {}
            _ => run = Some(item.run_id.clone()),
        }
    }
    false
}

/// The thread's current turn answers somebody else than the person.
pub fn is_outside_turn(rt: &Arc<FondationRuntime>, thread_id: &str) -> bool {
    let mut before = None;
    let pages = std::iter::from_fn(|| {
        let page = rt.store.get_thread_page(thread_id, before, 40).ok()?;
        let mut items = page.items;
        items.sort_by_key(|i| std::cmp::Reverse(i.ordinal));
        before = Some(items.last()?.ordinal);
        Some(items)
    });
    answers_outsider(pages.flatten())
}

/// The scopes such a turn reads: everything but the person's own.
pub fn without_personal(scopes: Vec<String>) -> Vec<String> {
    let user = Scope::User.key();
    scopes.into_iter().filter(|s| *s != user).collect()
}
