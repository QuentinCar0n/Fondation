//! What a chat of the list offers: swipe buttons, actions of a selection
//! (`W4ThreadSwipe`, `MobileBulkPlan`).

use crate::ffi_types::ThreadView;
use crate::logic::composer::send::is_run_working;
use crate::logic::ordering::{ThreadSortKey, order_pinned_threads};
use crate::logic::threads::chat_list::{can_snooze, project_of};

/// A button of a swiped chat.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChatSwipe {
    Settle,
    Unsettle,
    Pin,
    Unpin,
    CopyThread,
    MarkUnread,
    Snooze,
    Wake,
    Archive,
    Delete,
}

/// The buttons on each side, the one of a full swipe first.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatSwipes {
    /// Swipe to the right.
    pub leading: Vec<ChatSwipe>,
    /// Swipe to the left.
    pub trailing: Vec<ChatSwipe>,
}

fn chosen(stored: &str) -> Option<ChatSwipe> {
    Some(match stored {
        "settle" => ChatSwipe::Settle,
        "pin" => ChatSwipe::Pin,
        "copy-thread" => ChatSwipe::CopyThread,
        "mark-unread" => ChatSwipe::MarkUnread,
        "snooze" => ChatSwipe::Snooze,
        _ => return None,
    })
}

/// `full` and `secondary`: settings `fondation.mobile.threadSwipeFull` and `...Secondary`. The
/// second never repeats the first.
#[uniffi::export]
pub fn chat_swipes(
    thread: &ThreadView,
    advanced: bool,
    full: String,
    secondary: String,
    now_ms: i64,
) -> ChatSwipes {
    use ChatSwipe::*;
    let busy = is_run_working(thread.status.clone()) || thread.status == "awaiting_input";
    let archive = (!busy).then_some(Archive);
    let pin = if thread.pinned { Unpin } else { Pin };
    if !advanced {
        return ChatSwipes {
            leading: vec![pin],
            trailing: archive.into_iter().chain([Delete]).collect(),
        };
    }
    let snooze = if can_snooze(thread) { Snooze } else { Delete };
    if thread.settled_at_ms.is_some() {
        return ChatSwipes {
            leading: vec![Unsettle],
            trailing: archive.into_iter().chain([snooze]).collect(),
        };
    }
    if thread.snoozed_until_ms.is_some_and(|until| until > now_ms) {
        return ChatSwipes {
            leading: vec![Wake],
            trailing: vec![snooze],
        };
    }
    let full = chosen(&full).unwrap_or(Settle);
    let mut second = chosen(&secondary).unwrap_or(Snooze);
    if second == full {
        second = if full == Settle { Pin } else { Settle };
    }
    let button = |s| match s {
        Pin => pin,
        Snooze => snooze,
        other => other,
    };
    ChatSwipes {
        leading: vec![button(full)],
        trailing: archive.into_iter().chain([button(second)]).collect(),
    }
}

/// The threads of a selection each action applies to.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ChatBulkPlan {
    pub count: u32,
    pub settle: Vec<String>,
    pub unsettle: Vec<String>,
    pub snooze: Vec<String>,
    pub wake: Vec<String>,
    pub pin: Vec<String>,
    pub unpin: Vec<String>,
    pub mark_unread: Vec<String>,
    pub archive: Vec<String>,
    /// "Delete" and "Regenerate titles" take every thread.
    pub all: Vec<String>,
    /// The main button says "Un-settle".
    pub primary_is_unsettle: bool,
    /// The second button says "Wake".
    pub secondary_is_wake: bool,
}

#[uniffi::export]
pub fn chat_bulk_plan(threads: Vec<ThreadView>, now_ms: i64) -> ChatBulkPlan {
    let ids = |keep: &dyn Fn(&ThreadView) -> bool| -> Vec<String> {
        let kept = threads.iter().filter(|t| keep(t));
        kept.map(|t| t.id.clone()).collect()
    };
    let busy = |t: &ThreadView| is_run_working(t.status.clone()) || t.status == "awaiting_input";
    let mut plan = ChatBulkPlan {
        count: threads.len() as u32,
        settle: ids(&|t| t.settled_at_ms.is_none()),
        unsettle: ids(&|t| t.settled_at_ms.is_some()),
        snooze: ids(&|t| t.settled_at_ms.is_none() && can_snooze(t)),
        wake: ids(&|t| t.snoozed_until_ms.is_some_and(|until| until > now_ms)),
        pin: ids(&|t| !t.pinned),
        unpin: ids(&|t| t.pinned),
        mark_unread: ids(&|t| t.status == "completed"),
        archive: ids(&|t| !busy(t)),
        all: ids(&|_| true),
        ..Default::default()
    };
    plan.primary_is_unsettle = plan.settle.is_empty() && !plan.unsettle.is_empty();
    plan.secondary_is_wake = !threads.is_empty() && plan.wake.len() == threads.len();
    plan
}

/// `Settle (2)` when the action takes a part of the selection only.
#[uniffi::export]
pub fn chat_bulk_label(verb: String, takes: u32, count: u32) -> String {
    if takes > 0 && takes < count {
        format!("{verb} ({takes})")
    } else {
        verb
    }
}

/// "Move up" and "Move down" of a pinned chat: the whole new order for the machine. `None` at the
/// end of the list.
#[uniffi::export]
pub fn pinned_order_after_step(
    threads: Vec<ThreadView>,
    thread_id: String,
    up: bool,
) -> Option<Vec<String>> {
    let pinned = threads
        .iter()
        .filter(|t| t.pinned && !t.is_side_chat)
        .map(|t| ThreadSortKey {
            id: t.id.clone(),
            project_id: project_of(t).into(),
            updated_at_ms: t.updated_at_ms,
            pin_order: t.pin_order,
            active_order: t.active_order,
        })
        .collect();
    let mut order = order_pinned_threads(pinned);
    let at = order.iter().position(|id| *id == thread_id)?;
    let to = if up { at.checked_sub(1)? } else { at + 1 };
    if to >= order.len() {
        return None;
    }
    order.swap(at, to);
    Some(order)
}

/// The searches to keep, newest first, 10 at most.
#[uniffi::export]
pub fn search_history_with(history: Vec<String>, query: String) -> Vec<String> {
    let query = query.trim().to_string();
    if query.is_empty() {
        return history;
    }
    let older = history
        .into_iter()
        .filter(|q| *q != query)
        .collect::<Vec<_>>();
    std::iter::once(query).chain(older).take(10).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 1_798_020_672_000;

    fn thread(id: &str, status: &str) -> ThreadView {
        ThreadView {
            id: id.into(),
            status: status.into(),
            ..Default::default()
        }
    }

    #[test]
    fn swipes_follow_the_settings_and_the_thread() {
        use ChatSwipe::*;
        let s = |t: &ThreadView, adv, full: &str, second: &str| {
            let s = chat_swipes(t, adv, full.into(), second.into(), NOW);
            (s.leading, s.trailing)
        };
        let idle = thread("a", "idle");
        assert_eq!(
            s(&idle, true, "settle", "snooze"),
            (vec![Settle], vec![Archive, Snooze])
        );
        assert_eq!(
            s(&idle, true, "snooze", "snooze"),
            (vec![Snooze], vec![Archive, Settle])
        );
        assert_eq!(
            s(&idle, true, "settle", "settle"),
            (vec![Settle], vec![Archive, Pin])
        );
        assert_eq!(
            s(&idle, true, "?", "?"),
            (vec![Settle], vec![Archive, Snooze])
        );
        assert_eq!(
            s(&idle, false, "settle", "snooze"),
            (vec![Pin], vec![Archive, Delete])
        );
        let busy = ThreadView {
            pinned: true,
            queued_turns: 1,
            ..thread("b", "running")
        };
        assert_eq!(s(&busy, true, "pin", "snooze"), (vec![Unpin], vec![Delete]));
        assert_eq!(s(&busy, false, "", ""), (vec![Unpin], vec![Delete]));
        let settled = ThreadView {
            settled_at_ms: Some(1),
            ..idle.clone()
        };
        assert_eq!(
            s(&settled, true, "pin", "pin"),
            (vec![Unsettle], vec![Archive, Snooze])
        );
        let asleep = ThreadView {
            snoozed_until_ms: Some(NOW + 1),
            ..idle
        };
        assert_eq!(s(&asleep, true, "pin", "pin"), (vec![Wake], vec![Snooze]));
    }

    #[test]
    fn a_selection_knows_what_each_action_takes() {
        let settled = ThreadView {
            settled_at_ms: Some(1),
            ..thread("s", "completed")
        };
        let asks = ThreadView {
            pending_approvals: 1,
            pinned: true,
            ..thread("q", "awaiting_input")
        };
        let p = chat_bulk_plan(vec![settled.clone(), asks, thread("w", "running")], NOW);
        assert_eq!((p.count, p.settle.len(), p.unsettle.len()), (3, 2, 1));
        assert_eq!(p.snooze, ["w"], "not the one that waits for an approval");
        assert_eq!(
            (p.archive, p.mark_unread, p.unpin),
            (vec!["s".to_string()], vec!["s".into()], vec!["q".into()])
        );
        assert!(!p.primary_is_unsettle && !p.secondary_is_wake);
        assert!(chat_bulk_plan(vec![settled], NOW).primary_is_unsettle);
        assert_eq!(chat_bulk_label("Settle".into(), 2, 3), "Settle (2)");
        assert_eq!(chat_bulk_label("Settle".into(), 3, 3), "Settle");
    }

    #[test]
    fn pinned_chats_move_by_one() {
        let pin = |id: &str, rank| ThreadView {
            pinned: true,
            pin_order: Some(rank),
            ..thread(id, "idle")
        };
        let list = vec![pin("a", 1), pin("b", 2), thread("x", "idle")];
        let step = |id: &str, up| pinned_order_after_step(list.clone(), id.into(), up);
        assert_eq!(step("b", true).unwrap(), ["b", "a"]);
        assert_eq!(step("a", false).unwrap(), ["b", "a"]);
        assert_eq!(
            (step("a", true), step("b", false), step("x", true)),
            (None, None, None)
        );
    }

    #[test]
    fn searches_are_kept_once() {
        let kept = search_history_with(vec!["a".into(), "b".into()], " b ".into());
        assert_eq!(kept, ["b", "a"]);
        let many = (0..12).map(|i| i.to_string()).collect();
        assert_eq!(search_history_with(many, "new".into()).len(), 10);
        assert_eq!(search_history_with(kept, "  ".into()), ["b", "a"]);
    }
}
