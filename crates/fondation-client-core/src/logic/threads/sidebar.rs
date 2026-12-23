//! The list beside the conversation on a computer (`FondationMacApp.swift`, "Données de la sidebar"):
//! which threads show, in which section, under which group, and the order of the projects. The
//! phone has its own list (`ordering::organize_threads`).

use std::collections::{HashMap, HashSet};

use fondation_protocol::ThreadSummary;
use serde::Deserialize;

use crate::ffi_types::{ProjectView, ThreadView};
use crate::logic::composer::send::is_run_working;
use crate::logic::ordering::{
    NO_PROJECT_ID, ProjectSortKey, ThreadSortKey, order_active_threads, order_pinned_threads,
    order_projects_by_activity,
};
use crate::logic::swift;

const BOT_PROJECT: &str = "prj_bot_";
/// The group the daemon gives to delegated threads: never shown as a group.
const SUBAGENTS: &str = "subagents";

/// What the list is made from.
#[derive(Debug, Clone, uniffi::Record)]
pub struct SidebarFacts {
    pub threads: Vec<ThreadView>,
    /// Every project of the shell.
    pub projects: Vec<ProjectView>,
    /// Order of the project folders: `sidebar_projects`.
    pub project_order: Vec<String>,
    pub archived: Vec<String>,
    /// Home threads of the bots: the bot page shows them.
    pub bot_homes: Vec<String>,
    /// `all`, `none` (threads without a project) or a project id.
    pub scope: String,
    /// Project of the draft: its folder shows even when empty.
    pub draft_project: Option<String>,
    /// Folders by project (Labs) instead of one flat list.
    pub folders: bool,
    /// Threads at work leave the list for a section of their own.
    pub working_section: bool,
    /// Thread groups: the advanced interface only.
    pub groups: bool,
    pub now_ms: i64,
}

/// One thread alone, or a named group at the place of its first thread.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SidebarEntry {
    pub group: Option<String>,
    pub thread_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SidebarFolder {
    pub project_id: String,
    pub thread_ids: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SidebarSections {
    /// Every thread a person may see, in any scope.
    pub visible: Vec<String>,
    /// Those of the scope.
    pub scoped: Vec<String>,
    pub pinned: Vec<SidebarEntry>,
    pub active: Vec<SidebarEntry>,
    pub working: Vec<String>,
    pub snoozed: Vec<String>,
    /// Back from a snooze and not seen yet.
    pub woke: Vec<String>,
    /// Folders only: threads without a project, then the projects.
    pub chats: Vec<String>,
    pub folders: Vec<SidebarFolder>,
    /// Names of the groups in use, sorted.
    pub group_names: Vec<String>,
}

fn key(t: &ThreadView) -> ThreadSortKey {
    ThreadSortKey {
        id: t.id.clone(),
        project_id: t.project_id.clone().unwrap_or_default(),
        updated_at_ms: t.updated_at_ms,
        pin_order: t.pin_order,
        active_order: t.active_order,
    }
}

fn group_of(t: &ThreadView) -> Option<&str> {
    t.group_name
        .as_deref()
        .filter(|g| !g.is_empty() && *g != SUBAGENTS)
}

fn grouped(
    ids: &[String],
    threads: &HashMap<&str, &ThreadView>,
    groups: bool,
) -> Vec<SidebarEntry> {
    let of = |id: &String| threads.get(id.as_str()).and_then(|t| group_of(t));
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for id in ids {
        match of(id).filter(|_| groups) {
            Some(g) if seen.insert(g) => out.push(SidebarEntry {
                group: Some(g.into()),
                thread_ids: ids.iter().filter(|i| of(i) == Some(g)).cloned().collect(),
            }),
            Some(_) => {}
            None => out.push(SidebarEntry {
                group: None,
                thread_ids: vec![id.clone()],
            }),
        }
    }
    out
}

fn in_scope(project: Option<&str>, scope: &str, projects: &[ProjectView]) -> bool {
    match scope {
        "all" => true,
        "none" => !projects
            .iter()
            .any(|p| p.id != NO_PROJECT_ID && Some(p.id.as_str()) == project),
        id => project == Some(id),
    }
}

/// Whether a thread is of the scope. A scope whose project is gone holds nothing.
#[uniffi::export]
pub fn sidebar_in_scope(
    project_id: Option<String>,
    scope: String,
    projects: Vec<ProjectView>,
) -> bool {
    in_scope(project_id.as_deref(), &scope, &projects)
}

#[uniffi::export]
pub fn sidebar_sections(facts: SidebarFacts) -> SidebarSections {
    let hidden: HashSet<&String> = facts.archived.iter().chain(&facts.bot_homes).collect();
    let visible: Vec<&ThreadView> = facts
        .threads
        .iter()
        .filter(|t| {
            let of_bot = t
                .project_id
                .as_deref()
                .is_some_and(|p| p.starts_with(BOT_PROJECT));
            !t.is_side_chat && !of_bot && !hidden.contains(&t.id)
        })
        .collect();
    let by_id: HashMap<&str, &ThreadView> = visible.iter().map(|t| (t.id.as_str(), *t)).collect();
    let scoped: Vec<&ThreadView> = visible
        .iter()
        .copied()
        .filter(|t| in_scope(t.project_id.as_deref(), &facts.scope, &facts.projects))
        .collect();
    let ids = |list: &[&ThreadView]| list.iter().map(|t| t.id.clone()).collect::<Vec<_>>();

    let (mut asleep, awake): (Vec<_>, Vec<_>) = scoped
        .iter()
        .copied()
        .partition(|t| t.snoozed_until_ms.unwrap_or(0) > facts.now_ms);
    asleep.sort_by_key(|t| t.snoozed_until_ms);
    let (pinned, others): (Vec<_>, Vec<_>) = awake.into_iter().partition(|t| t.pinned);
    let own_section = facts.working_section && !facts.folders;
    let (working, active): (Vec<_>, Vec<_>) = others
        .into_iter()
        .partition(|t| own_section && is_run_working(t.status.clone()));
    let pinned = order_pinned_threads(pinned.into_iter().map(key).collect());
    let active = order_active_threads(active.into_iter().map(key).collect());

    let project = |id: &String| {
        by_id
            .get(id.as_str())
            .and_then(|t| t.project_id.as_deref())
            .unwrap_or("")
    };
    let (mut chats, mut folders) = (Vec::new(), Vec::new());
    if facts.folders {
        let known: HashSet<&str> = facts.project_order.iter().map(String::as_str).collect();

        chats = active
            .iter()
            .filter(|id| !known.contains(project(id)))
            .cloned()
            .collect();
        for p in &facts.project_order {
            let folder = SidebarFolder {
                project_id: p.clone(),
                thread_ids: active
                    .iter()
                    .filter(|id| project(id) == p)
                    .cloned()
                    .collect(),
            };
            let scoped_in = facts.scope == *p;
            let wanted = scoped_in || facts.draft_project.as_ref() == Some(p);
            if (facts.scope == "all" || scoped_in) && (wanted || !folder.thread_ids.is_empty()) {
                folders.push(folder);
            }
        }
    }
    let mut group_names: Vec<String> = visible
        .iter()
        .filter_map(|t| group_of(t))
        .map(String::from)
        .collect();
    group_names.sort();
    group_names.dedup();

    // The folders show the pinned threads without their groups.
    let groups = facts.groups && !facts.folders;
    SidebarSections {
        visible: ids(&visible),
        woke: scoped
            .iter()
            .filter(|t| t.snoozed_until_ms.is_some_and(|w| w <= facts.now_ms))
            .map(|t| t.id.clone())
            .collect(),
        scoped: ids(&scoped),
        pinned: grouped(&pinned, &by_id, groups),
        active: grouped(&active, &by_id, groups),
        working: ids(&working),
        snoozed: ids(&asleep),
        chats,
        folders,
        group_names,
    }
}

/// The projects a person sees, in the order of the setting: `created_at` (the daemon's), `manual`
/// (ids with commas, the others after) or the latest activity. `threads`: active and settled.
#[uniffi::export]
pub fn sidebar_projects(
    projects: Vec<ProjectView>,
    threads: Vec<ThreadSortKey>,
    order: String,
    manual: String,
) -> Vec<String> {
    let shown: Vec<ProjectSortKey> = projects
        .into_iter()
        .filter(|p| p.id != NO_PROJECT_ID && !p.id.starts_with(BOT_PROJECT))
        .map(|p| ProjectSortKey {
            id: p.id,
            name: p.name,
            updated_at_ms: 0,
        })
        .collect();
    let mut ids: Vec<String> = shown.iter().map(|p| p.id.clone()).collect();
    match order.as_str() {
        "created_at" => ids,
        "manual" => {
            let saved: Vec<&str> = manual.split(',').filter(|s| !s.is_empty()).collect();
            // Stable: the ones without a place keep the order of the daemon.
            ids.sort_by_key(|id| saved.iter().position(|s| s == id).unwrap_or(saved.len()));
            ids
        }
        _ => order_projects_by_activity(shown, threads),
    }
}

/// The manual order after `dragged` is dropped on `target`: it takes its place.
#[uniffi::export]
pub fn move_sidebar_project(
    dragged: String,
    target: String,
    visible: Vec<String>,
    saved: String,
) -> String {
    let place = |id: &String| visible.iter().position(|v| v == id);
    let (Some(from), Some(to)) = (place(&dragged), place(&target)) else {
        return saved;
    };
    if from == to {
        return saved;
    }
    let mut list = visible;
    list.remove(from);
    list.insert(to, dragged);
    list.join(",")
}

/// Threads whose title or project holds the query, the latest first. An empty query finds none.
#[uniffi::export]
pub fn sidebar_search(
    threads: Vec<ThreadView>,
    projects: Vec<ProjectView>,
    query: String,
) -> Vec<String> {
    let q = swift::trim(&query).to_lowercase();
    if q.is_empty() {
        return Vec::new();
    }
    let names: HashMap<&str, String> = projects
        .iter()
        .map(|p| (p.id.as_str(), p.name.to_lowercase()))
        .collect();
    let mut hits: Vec<&ThreadView> = threads
        .iter()
        .filter(|t| {
            t.title.to_lowercase().contains(&q)
                || t.project_id
                    .as_deref()
                    .and_then(|p| names.get(p))
                    .is_some_and(|n| n.contains(&q))
        })
        .collect();
    hits.sort_by_key(|t| std::cmp::Reverse(t.updated_at_ms));
    hits.into_iter().map(|t| t.id.clone()).collect()
}

/// The recent searches after this one: newest first, no double, 8 at most. JSON to JSON.
#[uniffi::export]
pub fn remember_sidebar_search(saved: String, query: String) -> String {
    let mut list: Vec<String> = serde_json::from_str(&saved).unwrap_or_default();
    let q = swift::trim(&query);
    if !q.is_empty() {
        list.retain(|s| s != q);
        list.insert(0, q.into());
        list.truncate(8);
    }
    serde_json::json!(list).to_string()
}

/// The threads of `/api/shell/archived` (a list) or `/api/threads/archived` (under `threads`),
/// without those this build cannot read.
#[uniffi::export]
pub fn thread_list(body: String) -> Vec<ThreadView> {
    let mut answer: serde_json::Value = serde_json::from_str(&body).unwrap_or_default();
    if answer.is_object() {
        answer = answer["threads"].take();
    }
    let serde_json::Value::Array(list) = answer else {
        return Vec::new();
    };
    list.into_iter()
        .filter_map(|t| serde_json::from_value::<ThreadSummary>(t).ok())
        .map(|t| ThreadView::from(&t))
        .collect()
}

/// A message found by `/api/search`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct MessageHit {
    pub thread_id: String,
    pub thread_title: String,
    pub snippet: String,
    /// `user` or `agent`.
    pub source: Option<String>,
}

#[uniffi::export]
pub fn message_hits(body: String) -> Vec<MessageHit> {
    serde_json::from_str(&body).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn thread(id: &str, project: &str, at: i64) -> ThreadView {
        serde_json::from_value(serde_json::json!({
            "id": id, "title": format!("Title {id}"), "project_id": project, "updated_at_ms": at, "status": "idle",
        }))
        .unwrap()
    }
    fn project(id: &str, name: &str) -> ProjectView {
        ProjectView {
            id: id.into(),
            name: name.into(),
            ..Default::default()
        }
    }
    fn facts(threads: Vec<ThreadView>) -> SidebarFacts {
        SidebarFacts {
            threads,
            projects: vec![
                project("p1", "One"),
                project("p2", "Two"),
                project(NO_PROJECT_ID, "No project"),
            ],
            project_order: vec!["p1".into(), "p2".into()],
            archived: vec![],
            bot_homes: vec![],
            scope: "all".into(),
            draft_project: None,
            folders: false,
            working_section: true,
            groups: true,
            now_ms: 1000,
        }
    }
    fn alone(list: &[SidebarEntry]) -> Vec<&str> {
        list.iter()
            .flat_map(|e| e.thread_ids.iter().map(String::as_str))
            .collect()
    }

    #[test]
    fn each_thread_is_in_one_section() {
        let mut t: Vec<_> = (0..7)
            .map(|i| thread(&format!("t{i}"), "p1", 100 - i))
            .collect();
        t[1].pinned = true;
        t[2].status = "running".into();
        t[3].snoozed_until_ms = Some(3000);
        t[4].snoozed_until_ms = Some(2000);
        t[5].snoozed_until_ms = Some(900);
        t[6].is_side_chat = true;
        t.push(thread("bot", "prj_bot_1", 1));
        t.push(thread("gone", "p1", 1));
        t.push(thread("home", "p1", 1));
        let mut f = facts(t);
        f.archived = vec!["gone".into()];
        f.bot_homes = vec!["home".into()];
        let s = sidebar_sections(f.clone());
        assert_eq!(s.visible.len(), 6);
        assert_eq!(alone(&s.pinned), ["t1"]);
        assert_eq!(s.working, ["t2"]);
        assert_eq!(s.snoozed, ["t4", "t3"]);
        assert_eq!(s.woke, ["t5"]);
        assert_eq!(alone(&s.active), ["t0", "t5"]);
        f.working_section = false;
        assert_eq!(alone(&sidebar_sections(f).active), ["t0", "t2", "t5"]);
    }

    #[test]
    fn a_group_stands_where_its_latest_thread_is() {
        let mut t: Vec<_> = (0..5)
            .map(|i| thread(&format!("t{i}"), "p1", 100 - i))
            .collect();
        t[1].group_name = Some("G".into());
        t[3].group_name = Some("G".into());
        t[4].group_name = Some("subagents".into());
        let mut f = facts(t);
        let s = sidebar_sections(f.clone());
        assert_eq!(s.active.len(), 4);
        assert_eq!(s.active[1].group.as_deref(), Some("G"));
        assert_eq!(s.active[1].thread_ids, ["t1", "t3"]);
        assert_eq!(s.group_names, ["G"]);
        f.groups = false;
        assert_eq!(sidebar_sections(f).active.len(), 5);
    }

    #[test]
    fn folders_and_scopes() {
        let mut f = facts(vec![
            thread("a", "p1", 3),
            thread("b", NO_PROJECT_ID, 2),
            thread("c", "gone", 1),
        ]);
        f.folders = true;
        let s = sidebar_sections(f.clone());
        assert_eq!(s.chats, ["b", "c"]);
        assert_eq!(s.folders.len(), 1);
        f.draft_project = Some("p2".into());
        assert_eq!(sidebar_sections(f.clone()).folders.len(), 2);
        f.scope = "none".into();
        let s = sidebar_sections(f.clone());
        assert_eq!((s.scoped.len(), s.folders.len()), (2, 0));
        f.scope = "p2".into();
        assert_eq!(sidebar_sections(f).folders[0].project_id, "p2");
        let p = facts(vec![]).projects;
        assert!(!sidebar_in_scope(Some("p1".into()), "gone".into(), p));
    }

    #[test]
    fn projects_follow_the_setting() {
        let p = || {
            vec![
                project("a", "A"),
                project("b", "B"),
                project("prj_bot_x", "Bot"),
                project("c", "C"),
            ]
        };
        let t = vec![key(&thread("t", "c", 5))];
        let order = |o: &str, m: &str| sidebar_projects(p(), t.clone(), o.into(), m.into());
        assert_eq!(order("created_at", ""), ["a", "b", "c"]);
        assert_eq!(order("updated_at", ""), ["c", "a", "b"]);
        assert_eq!(order("manual", "b,gone"), ["b", "a", "c"]);
        let moved = |a: &str, b: &str| {
            move_sidebar_project(a.into(), b.into(), order("created_at", ""), "kept".into())
        };
        assert_eq!(moved("a", "c"), "b,c,a");
        assert_eq!(moved("c", "a"), "c,a,b");
        assert_eq!(moved("x", "a"), "kept");
        assert_eq!(moved("a", "a"), "kept");
    }

    #[test]
    fn lists_of_the_daemon() {
        let hits = message_hits(
            r#"[{"thread_id":"t","thread_title":"T","ordinal":1,"snippet":"s","score_millis":3}]"#
                .into(),
        );
        assert_eq!((hits[0].snippet.as_str(), &hits[0].source), ("s", &None));
        assert!(thread_list("[{\"id\":1}]".into()).is_empty());
        assert!(thread_list("{\"thread_ids\":[]}".into()).is_empty());
    }

    #[test]
    fn search_reads_titles_and_projects() {
        let t = vec![thread("x", "p1", 1), thread("y", "p2", 2)];
        let p = facts(vec![]).projects;
        let find = |q: &str| sidebar_search(t.clone(), p.clone(), q.into());
        assert_eq!(find(" title "), ["y", "x"]);
        assert_eq!(find("ONE"), ["x"]);
        assert!(find("  ").is_empty());
        let s = remember_sidebar_search("[\"a\",\"b\"]".into(), " b ".into());
        assert_eq!(s, r#"["b","a"]"#);
    }
}
