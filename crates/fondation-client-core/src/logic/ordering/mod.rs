//! ORDERING: the order of the thread list and of the project folders (`ThreadListOrder.swift`).
//! Manual ranks live on the machine (`reorder_threads`), so a drag moves the row on every device.
//!
//! The functions take what decides the order and answer ids: the app keeps its own rows.

use crate::logic::swift;
use std::collections::{HashMap, HashSet};

/// Built-in hidden project of the chats that belong to none.
pub const NO_PROJECT_ID: &str = "prj_no_project";

/// What decides the place of a thread.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadSortKey {
    pub id: String,
    pub project_id: String,
    pub updated_at_ms: i64,
    /// Manual rank in the Pinned section.
    pub pin_order: Option<i64>,
    /// Manual rank in the Active section.
    pub active_order: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProjectSortKey {
    pub id: String,
    pub name: String,
    pub updated_at_ms: i64,
}

/// One project folder of the list and its threads.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadGroup {
    pub project_id: String,
    pub thread_ids: Vec<String>,
    /// Latest activity in the group: the time shown on the project row.
    pub last_activity_ms: i64,
}

/// The two-level list: standalone chats first, then one group per project that has threads.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct OrganizedThreads {
    pub chats: Vec<String>,
    pub projects: Vec<ThreadGroup>,
}

fn by_recent<'a>(threads: impl IntoIterator<Item = &'a ThreadSortKey>) -> Vec<&'a ThreadSortKey> {
    let mut out: Vec<_> = threads.into_iter().collect();
    out.sort_by(|a, b| {
        b.updated_at_ms
            .cmp(&a.updated_at_ms)
            .then_with(|| a.id.cmp(&b.id))
    });
    out
}

fn ids(threads: &[&ThreadSortKey]) -> Vec<String> {
    threads.iter().map(|t| t.id.clone()).collect()
}

fn pinned(threads: &[ThreadSortKey]) -> Vec<&ThreadSortKey> {
    let (mut ranked, mut out): (Vec<_>, Vec<_>) = by_recent(threads)
        .into_iter()
        .partition(|t| t.pin_order.is_some());
    ranked.sort_by_key(|t| t.pin_order);
    out.append(&mut ranked);
    out
}

fn active<'a>(threads: impl IntoIterator<Item = &'a ThreadSortKey>) -> Vec<&'a ThreadSortKey> {
    let recent = by_recent(threads);
    let mut placed: Vec<_> = recent
        .iter()
        .copied()
        .filter(|t| t.active_order.is_some())
        .collect();
    if placed.is_empty() {
        return recent;
    }
    placed.sort_by_key(|t| t.active_order);
    // Threads come from the most recent one: once a place is found, the next one is never
    // before it, so the search goes on from there.
    let mut from = 0;
    for t in recent.into_iter().filter(|t| t.active_order.is_none()) {
        while from < placed.len() && placed[from].updated_at_ms >= t.updated_at_ms {
            from += 1;
        }
        placed.insert(from, t);
    }
    placed
}

/// Pinned section: threads never moved first (newest first), then the manual rank.
#[uniffi::export]
pub fn order_pinned_threads(threads: Vec<ThreadSortKey>) -> Vec<String> {
    ids(&pinned(&threads))
}

/// Active section: the manual rank; a thread never moved goes just before the first ranked one
/// that is less recent, so new activity still rises to the top.
#[uniffi::export]
pub fn order_active_threads(threads: Vec<ThreadSortKey>) -> Vec<String> {
    ids(&active(&threads))
}

/// Projects by their latest thread (active or settled), then by name. The ones without a thread
/// are last.
#[uniffi::export]
pub fn order_projects_by_activity(
    projects: Vec<ProjectSortKey>,
    threads: Vec<ThreadSortKey>,
) -> Vec<String> {
    let mut latest: HashMap<&str, i64> = HashMap::new();
    for t in &threads {
        let at = latest.entry(&t.project_id).or_insert(i64::MIN);
        *at = (*at).max(t.updated_at_ms);
    }
    let at = |p: &ProjectSortKey| latest.get(p.id.as_str()).copied().unwrap_or(i64::MIN);
    let mut out: Vec<&ProjectSortKey> = projects.iter().collect();
    out.sort_by(|a, b| {
        at(b)
            .cmp(&at(a))
            .then_with(|| swift::composed(&a.name).cmp(&swift::composed(&b.name)))
            .then_with(|| a.id.cmp(&b.id))
    });
    out.into_iter().map(|p| p.id.clone()).collect()
}

/// Splits the threads between standalone chats (no project, or one the shell does not list) and
/// project groups. `projects` gives the order of the folders.
#[uniffi::export]
pub fn organize_threads(
    threads: Vec<ThreadSortKey>,
    projects: Vec<ProjectSortKey>,
) -> OrganizedThreads {
    let known: HashSet<&str> = projects
        .iter()
        .map(|p| p.id.as_str())
        .filter(|id| *id != NO_PROJECT_ID)
        .collect();
    let mut chats = Vec::new();
    let mut by_project: HashMap<&str, Vec<&ThreadSortKey>> = HashMap::new();
    for t in &threads {
        if known.contains(t.project_id.as_str()) {
            by_project.entry(&t.project_id).or_default().push(t);
        } else {
            chats.push(t);
        }
    }
    OrganizedThreads {
        chats: ids(&active(chats)),
        projects: projects
            .iter()
            .filter_map(|p| {
                let threads = active(by_project.remove(p.id.as_str())?);
                Some(ThreadGroup {
                    project_id: p.id.clone(),
                    last_activity_ms: threads
                        .iter()
                        .map(|t| t.updated_at_ms)
                        .max()
                        .unwrap_or(p.updated_at_ms),
                    thread_ids: ids(&threads),
                })
            })
            .collect(),
    }
}

/// The order after `id` is dropped just before `before` (`None`, or an id that is not there: at
/// the end).
#[uniffi::export]
pub fn order_after_move(id: String, before: Option<String>, current: Vec<String>) -> Vec<String> {
    let mut order: Vec<String> = current.into_iter().filter(|x| *x != id).collect();
    let at = before
        .and_then(|b| order.iter().position(|x| *x == b))
        .unwrap_or(order.len());
    order.insert(at, id);
    order
}

#[cfg(test)]
mod tests {
    use super::*;

    fn thread(id: &str, project: &str, updated: i64) -> ThreadSortKey {
        ThreadSortKey {
            id: id.into(),
            project_id: project.into(),
            updated_at_ms: updated,
            pin_order: None,
            active_order: None,
        }
    }
    fn ranked(id: &str, updated: i64, rank: i64) -> ThreadSortKey {
        ThreadSortKey {
            pin_order: Some(rank),
            active_order: Some(rank),
            ..thread(id, "p1", updated)
        }
    }
    fn project(id: &str, name: &str) -> ProjectSortKey {
        ProjectSortKey {
            id: id.into(),
            name: name.into(),
            updated_at_ms: 0,
        }
    }

    #[test]
    fn pinned_puts_new_pins_first_then_the_manual_rank() {
        let ts = vec![ranked("a", 1, 1), ranked("b", 2, 0), thread("c", "p1", 3)];
        assert_eq!(order_pinned_threads(ts), ["c", "b", "a"]);
    }

    #[test]
    fn active_keeps_the_manual_rank_and_slots_new_activity_by_recency() {
        let ts = vec![
            ranked("old", 1, 0),
            ranked("mid", 5, 1),
            thread("new", "p1", 9),
            thread("between", "p1", 3),
        ];
        assert_eq!(order_active_threads(ts), ["new", "between", "old", "mid"]);
        let ts = vec![
            thread("x", "p1", 1),
            thread("y", "p1", 2),
            thread("a", "p1", 1),
        ];
        assert_eq!(order_active_threads(ts), ["y", "a", "x"]);
    }

    /// The Swift loop, word for word, against the one pass above.
    #[test]
    fn one_pass_gives_the_order_of_the_swift_loop() {
        for seed in 0..200u64 {
            let mut x = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1;
            let mut next = |n: u64| {
                x ^= x << 13;
                x ^= x >> 7;
                x ^= x << 17;
                x % n
            };
            let ts: Vec<ThreadSortKey> = (0..12)
                .map(|i| ThreadSortKey {
                    active_order: (next(2) == 0).then(|| next(6) as i64),
                    ..thread(&format!("t{i}"), "p1", next(8) as i64)
                })
                .collect();
            let recent = by_recent(&ts);
            let mut placed: Vec<_> = recent
                .iter()
                .copied()
                .filter(|t| t.active_order.is_some())
                .collect();
            placed.sort_by_key(|t| t.active_order);
            if !placed.is_empty() {
                for t in recent.iter().copied().filter(|t| t.active_order.is_none()) {
                    let at = placed
                        .iter()
                        .position(|p| p.updated_at_ms < t.updated_at_ms)
                        .unwrap_or(placed.len());
                    placed.insert(at, t);
                }
                assert_eq!(ids(&active(&ts)), ids(&placed), "seed {seed}");
            }
        }
    }

    #[test]
    fn organize_splits_standalone_chats_from_project_groups() {
        let projects = vec![
            project("p2", "Beta"),
            project(NO_PROJECT_ID, "No project"),
            project("p1", "Alpha"),
        ];
        let ts = vec![
            thread("loose", NO_PROJECT_ID, 5),
            thread("orphan", "gone", 7),
            thread("a1", "p1", 3),
            thread("a2", "p1", 9),
        ];
        let o = organize_threads(ts, projects);
        assert_eq!(o.chats, ["orphan", "loose"]);
        assert_eq!(
            o.projects,
            [ThreadGroup {
                project_id: "p1".into(),
                thread_ids: vec!["a2".into(), "a1".into()],
                last_activity_ms: 9
            }]
        );
    }

    /// Written from `projectsByActivity`.
    /// "Éclair" typed, or made on a Mac (an "E" and an accent): the same name.
    #[test]
    fn two_forms_of_an_accent_have_one_place() {
        let projects =
            |name: &str| vec![project("e", name), project("z", "Zed"), project("f", "Fig")];
        for name in ["\u{c9}clair", "E\u{301}clair"] {
            assert_eq!(
                order_projects_by_activity(projects(name), vec![]),
                ["f", "z", "e"]
            );
        }
    }

    #[test]
    fn projects_come_by_activity_then_name() {
        let projects = vec![
            project("z", "Same"),
            project("b", "Same"),
            project("q", "Quiet"),
            project("e", "Early"),
        ];
        let ts = vec![
            thread("1", "b", 5),
            thread("2", "z", 5),
            thread("3", "b", 2),
            thread("4", "gone", 99),
        ];
        assert_eq!(
            order_projects_by_activity(projects, ts),
            ["b", "z", "e", "q"]
        );
    }

    #[test]
    fn moving_inserts_before_the_target() {
        let abc = || vec!["a".to_string(), "b".into(), "c".into()];
        assert_eq!(
            order_after_move("c".into(), Some("a".into()), abc()),
            ["c", "a", "b"]
        );
        assert_eq!(order_after_move("a".into(), None, abc()), ["b", "c", "a"]);
    }
}
