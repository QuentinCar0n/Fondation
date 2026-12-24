//! The sheet "Arrange threads" of the phones and tablets (`MobileThreadAArrange.swift`): its four
//! sections, and what a move from one to another does.

use super::chat_list::sort_key;
use crate::ffi_types::ThreadView;
use crate::logic::ordering::{
    ThreadSortKey, order_active_threads, order_after_move, order_pinned_threads,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ArrangeSection {
    Pinned,
    Active,
    Snoozed,
    Settled,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ArrangeSections {
    pub pinned: Vec<ThreadView>,
    pub active: Vec<ThreadView>,
    pub snoozed: Vec<ThreadView>,
    /// The ones known here; `settled_count` counts all of them.
    pub settled: Vec<ThreadView>,
    pub settled_count: u64,
}

fn keys_of(threads: &[ThreadView]) -> Vec<ThreadSortKey> {
    threads.iter().map(sort_key).collect()
}

fn pick(order: Vec<String>, mut threads: Vec<ThreadView>) -> Vec<ThreadView> {
    threads.sort_by_key(|t| order.iter().position(|id| *id == t.id));
    threads
}

/// `threads`: the ones of the shell. `settled`: the settled ones read so far, pages one after
/// the other.
#[uniffi::export]
pub fn arrange_sections(
    threads: Vec<ThreadView>,
    settled: Vec<ThreadView>,
    settled_count: u64,
    now_ms: i64,
) -> ArrangeSections {
    let asleep = |t: &ThreadView| t.snoozed_until_ms.is_some_and(|at| at > now_ms);
    let (mut snoozed, awake): (Vec<_>, Vec<_>) = threads
        .into_iter()
        .filter(|t| !t.is_side_chat)
        .partition(asleep);
    snoozed.sort_by_key(|t| t.snoozed_until_ms);
    let (pinned, active): (Vec<_>, Vec<_>) = awake.into_iter().partition(|t| t.pinned);
    let mut known: Vec<ThreadView> = Vec::new();
    for t in settled {
        if known.iter().all(|k| k.id != t.id) {
            known.push(t);
        }
    }
    ArrangeSections {
        pinned: pick(order_pinned_threads(keys_of(&pinned)), pinned),
        active: pick(order_active_threads(keys_of(&active)), active),
        snoozed,
        settled_count: settled_count.max(known.len() as u64),
        settled: known,
    }
}

/// A command of a move, in order.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ArrangeStep {
    Settle,
    Unsettle,
    Wake,
    Pin,
    Unpin,
    /// The whole new order of the pinned threads.
    Order {
        ids: Vec<String>,
    },
}

/// What a drop does.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ArrangeMove {
    /// "Pin", "Settle"..., under the title while it is dragged.
    pub label: String,
    pub steps: Vec<ArrangeStep>,
}

/// `before`: the pinned thread it is dropped in front of, none at the end. `None`: this drop is
/// not possible or changes nothing.
#[uniffi::export]
pub fn arrange_move(
    thread_id: String,
    from: ArrangeSection,
    to: ArrangeSection,
    before: Option<String>,
    pinned: Vec<String>,
) -> Option<ArrangeMove> {
    use ArrangeSection as S;
    use ArrangeStep as T;
    let made = |label: &str, steps: Vec<T>| {
        Some(ArrangeMove {
            label: label.into(),
            steps,
        })
    };
    match (from, to) {
        (_, S::Snoozed) | (S::Active, S::Active) | (S::Settled, S::Settled) => None,
        (_, S::Settled) => made("Settle", vec![T::Settle]),
        (S::Pinned, S::Pinned) => {
            let ids = order_after_move(thread_id, before, pinned.clone());
            if ids == pinned {
                return None;
            }
            made("Reorder", vec![T::Order { ids }])
        }
        (_, S::Pinned) => {
            let ids = order_after_move(thread_id, before, pinned);
            let first = match from {
                S::Settled => vec![T::Unsettle],
                S::Snoozed => vec![T::Wake],
                _ => vec![],
            };
            let rest = [T::Pin, T::Order { ids }];
            made("Pin", first.into_iter().chain(rest).collect())
        }
        (S::Pinned, S::Active) => made("Unpin", vec![T::Unpin]),
        (S::Settled, S::Active) => made("Unsettle", vec![T::Unsettle]),
        (S::Snoozed, S::Active) => made("Unsnooze", vec![T::Wake]),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn thread(id: &str, at: i64) -> ThreadView {
        ThreadView {
            id: id.into(),
            updated_at_ms: at,
            ..Default::default()
        }
    }

    #[test]
    fn each_thread_is_in_one_section() {
        let mut p1 = thread("p1", 1);
        (p1.pinned, p1.pin_order) = (true, Some(1));
        let mut p2 = thread("p2", 2);
        p2.pinned = true;
        let mut z = thread("z", 9);
        (z.pinned, z.snoozed_until_ms) = (true, Some(200));
        let mut woke = thread("woke", 3);
        woke.snoozed_until_ms = Some(50);
        let mut side = thread("side", 9);
        side.is_side_chat = true;
        let s = arrange_sections(
            vec![p1, p2, z, woke, side, thread("a", 5)],
            vec![thread("s", 1), thread("s", 1)],
            7,
            100,
        );
        let ids = |l: &[ThreadView]| l.iter().map(|t| t.id.clone()).collect::<Vec<_>>();
        assert_eq!(ids(&s.pinned), ["p2", "p1"], "never moved first");
        assert_eq!(ids(&s.active), ["a", "woke"]);
        assert_eq!(
            (ids(&s.snoozed), ids(&s.settled)),
            (vec!["z".into()], vec!["s".into()])
        );
        assert_eq!(s.settled_count, 7);
    }

    #[test]
    fn a_drop_says_what_it_does() {
        use ArrangeSection as S;
        use ArrangeStep as T;
        let go = |from, to, before: Option<&str>| {
            arrange_move(
                "b".into(),
                from,
                to,
                before.map(Into::into),
                vec!["a".into(), "b".into(), "c".into()],
            )
        };
        let label = |m: Option<ArrangeMove>| m.map(|m| m.label).unwrap_or_default();
        assert_eq!(go(S::Active, S::Snoozed, None), None);
        assert_eq!(go(S::Active, S::Active, None), None);
        assert_eq!(go(S::Settled, S::Settled, None), None);
        assert_eq!(go(S::Pinned, S::Pinned, Some("c")), None, "the same place");
        let moved = go(S::Pinned, S::Pinned, Some("a")).unwrap();
        let ids = vec!["b".into(), "a".into(), "c".into()];
        assert_eq!(
            (moved.label.as_str(), moved.steps),
            ("Reorder", vec![T::Order { ids }])
        );
        let pin = arrange_move("n".into(), S::Settled, S::Pinned, None, vec!["a".into()]).unwrap();
        let ids = vec!["a".into(), "n".into()];
        assert_eq!(pin.steps, [T::Unsettle, T::Pin, T::Order { ids }]);
        assert_eq!(label(go(S::Pinned, S::Active, None)), "Unpin");
        assert_eq!(label(go(S::Settled, S::Active, None)), "Unsettle");
        assert_eq!(label(go(S::Snoozed, S::Active, None)), "Unsnooze");
        assert_eq!(label(go(S::Pinned, S::Settled, None)), "Settle");
    }
}
