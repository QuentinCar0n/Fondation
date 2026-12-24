//! The chats list of the phone and the tablet: which threads show, in which section, and what each
//! row says (`MobileChatsListModel`, `MobileChatsSections`, `MobileProjectGroups`,
//! `MobileThreadGroups`). The app draws the answer as it is.

use std::collections::{HashMap, HashSet};

use fondation_protocol::ThreadSummary;

use crate::ffi_types::{ProjectView, ThreadView};
use crate::logic::composer::send::is_run_working;
use crate::logic::network::ConnectionPhase;
use crate::logic::ordering::{
    NO_PROJECT_ID, ProjectSortKey, ThreadSortKey, order_active_threads, order_pinned_threads,
    order_projects_by_activity, organize_threads,
};
use crate::logic::swift;
use crate::logic::text::format::relative_age;
use crate::logic::text::human_error::error_cause;
use crate::logic::threads::grouping::{
    ProjectFolder, ProjectGrouping, ProjectRepository, group_projects,
};

/// Projects of the bots: their threads live on the pages of the bots.
const BOT_PROJECT_PREFIX: &str = "prj_bot_";

/// The word and the color of a row. The app has one symbol and one color for each.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChatStatus {
    Connecting,
    Reconnecting,
    Offline,
    NeedsYou,
    SettingUp,
    Working,
    /// Working toward an active goal.
    Goal,
    Limited,
    Failed,
    /// A finished turn the user has not seen.
    Done,
    /// A snooze that ended.
    Woke,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChatShelf {
    Active,
    Working,
    Snoozed,
    Settled,
}

/// The dot of a project row, the most urgent first.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChatAttention {
    NeedsYou,
    Failed,
    Done,
    Working,
}

/// The pull request of a thread.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatPullRequest {
    pub number: u64,
    /// `open`, `merged`, `closed`; `None` when only the link is known.
    pub state: Option<String>,
}

/// A pull request of the machine, to match with the branch of a thread.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ListedPullRequest {
    pub number: u64,
    pub head_ref: String,
    pub state: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatRow {
    pub id: String,
    /// `NO_PROJECT_ID` for a chat without a project.
    pub project_id: String,
    pub title: String,
    /// `None` when the machine does not list the project.
    pub project_name: Option<String>,
    pub provider_instance_id: String,
    pub pinned: bool,
    pub shelf: ChatShelf,
    pub status: Option<ChatStatus>,
    /// `Needs you`, `Working`...
    pub status_label: Option<String>,
    /// Start of the run, for a time that moves: `Working 3m` (`elapsed_short_between`).
    pub timer_start_ms: Option<i64>,
    /// What stopped the last run, one line.
    pub error: Option<String>,
    /// `now`, `3m`, `2h`; time left for a snoozed thread.
    pub time: String,
    pub pull_request: Option<ChatPullRequest>,
    pub has_branch: bool,
    /// The agent works: the machine refuses to archive or move the thread.
    pub is_working: bool,
    pub is_awaiting_input: bool,
    pub group_name: Option<String>,
    pub can_snooze: bool,
}

/// A project of the list, or several projects of one repository shown as one.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatProject {
    /// The project that stands for the section.
    pub project_id: String,
    pub name: String,
    pub rows: Vec<ChatRow>,
    pub last_activity: String,
    pub attention: Option<ChatAttention>,
}

/// An entry of the flat list: a row, or a named group of rows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatEntry {
    /// `None`: `rows` holds one row, which is not in a group.
    pub group: Option<String>,
    pub rows: Vec<ChatRow>,
}

/// The main part of the page; the shelves follow it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ChatSections {
    /// Grouped by project. The phone shows the projects before the chats, the tablet after.
    Organized {
        pinned: Vec<ChatRow>,
        chats: Vec<ChatRow>,
        projects: Vec<ChatProject>,
    },
    /// The page of one project (the project filter).
    Project { project: ChatProject },
    /// Results of a search: rows that name their project.
    Results { rows: Vec<ChatRow> },
    /// Not grouped by project.
    Flat {
        entries: Vec<ChatEntry>,
        working: Vec<ChatRow>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatList {
    pub sections: ChatSections,
    pub snoozed: Vec<ChatRow>,
    pub settled: Vec<ChatRow>,
    pub settled_count: u32,
    /// Archived threads the search finds, id and title.
    pub archived: Vec<ArchivedMatch>,
    /// What "Select all" takes: every thread but the settled ones.
    pub selectable_ids: Vec<String>,
    /// Projects for the filter menu, the last used first.
    pub projects: Vec<ChatProjectName>,
    /// Names of the thread groups, by name.
    pub group_names: Vec<String>,
    pub is_empty: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ArchivedMatch {
    pub thread_id: String,
    pub title: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ChatProjectName {
    pub id: String,
    pub name: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ChatListInput {
    pub threads: Vec<ThreadView>,
    /// `thread_list` of `GET /api/shell/archived`.
    pub settled: Vec<ThreadView>,
    /// `thread_list` of `GET /api/threads/archived`.
    pub archived: Vec<ThreadView>,
    pub projects: Vec<ProjectView>,
    /// Settled threads the machine counts.
    pub settled_count: u64,
    pub phase: ConnectionPhase,
    pub grouping: ProjectGrouping,
    pub repositories: Vec<ProjectRepository>,
    /// Setting "Group chats by project".
    pub by_project: bool,
    /// Setting "Working section", of the flat list only.
    pub working_section: bool,
    pub project_filter: Option<String>,
    pub query: String,
    /// Threads with a message the search found.
    pub message_hits: Vec<String>,
    /// Threads that work toward a goal.
    pub goals: Vec<String>,
    /// Home threads of the bots.
    pub bot_threads: Vec<String>,
    pub pull_requests: Vec<ListedPullRequest>,
    /// Pull request linked to a thread by the machine.
    pub linked_pull_requests: HashMap<String, u64>,
    pub now_ms: i64,
}

/// The threads of `GET /api/shell/archived` (settled, a list) and `GET /api/threads/archived`
/// (`{"threads": [...]}`). A thread this version cannot read is left out. Their `unread` is not
/// known here.
#[uniffi::export]
pub fn thread_list(body: String) -> Vec<ThreadView> {
    let mut answer: serde_json::Value = serde_json::from_str(&body).unwrap_or_default();
    if let Some(threads) = answer.get_mut("threads") {
        answer = threads.take();
    }
    let rows = answer.as_array().cloned().unwrap_or_default();
    rows.into_iter()
        .filter_map(|v| serde_json::from_value::<ThreadSummary>(v).ok())
        .map(|t| ThreadView::from(&t))
        .collect()
}

pub(crate) fn project_of(t: &ThreadView) -> &str {
    t.project_id.as_deref().unwrap_or(NO_PROJECT_ID)
}

fn sort_key(t: &ThreadView) -> ThreadSortKey {
    ThreadSortKey {
        id: t.id.clone(),
        project_id: project_of(t).into(),
        updated_at_ms: t.updated_at_ms,
        pin_order: t.pin_order,
        active_order: t.active_order,
    }
}

fn is_failed(status: &str) -> bool {
    matches!(status, "failed" | "error")
}

/// The one status of a row. A wait for the user wins over the work.
fn status_of(
    t: &ThreadView,
    phase: ConnectionPhase,
    goal: bool,
    now_ms: i64,
) -> Option<ChatStatus> {
    let working = is_run_working(t.status.clone());
    if working {
        match phase {
            ConnectionPhase::Connecting => return Some(ChatStatus::Connecting),
            ConnectionPhase::Reconnecting => return Some(ChatStatus::Reconnecting),
            ConnectionPhase::Unavailable => return Some(ChatStatus::Offline),
            ConnectionPhase::Connected => {}
        }
    }
    if t.pending_approvals > 0
        || t.status == "awaiting_input"
        || t.pending_request_kind.as_deref() == Some("user_input")
    {
        return Some(ChatStatus::NeedsYou);
    }
    match t.status.as_str() {
        "starting" => return Some(ChatStatus::SettingUp),
        _ if working && goal => return Some(ChatStatus::Goal),
        _ if working => return Some(ChatStatus::Working),
        "paused_usage_limit" => return Some(ChatStatus::Limited),
        s if is_failed(s) => return Some(ChatStatus::Failed),
        "completed" if t.unread => return Some(ChatStatus::Done),
        _ => {}
    }
    t.snoozed_until_ms
        .is_some_and(|until| until <= now_ms)
        .then_some(ChatStatus::Woke)
}

fn label_of(status: ChatStatus) -> &'static str {
    match status {
        ChatStatus::Connecting => "Connecting",
        ChatStatus::Reconnecting => "Reconnecting",
        ChatStatus::Offline => "Offline",
        ChatStatus::NeedsYou => "Needs you",
        ChatStatus::SettingUp => "Setting up",
        ChatStatus::Working => "Working",
        ChatStatus::Goal => "Goal",
        ChatStatus::Limited => "Limited",
        ChatStatus::Failed => "Failed",
        ChatStatus::Done => "Done",
        ChatStatus::Woke => "Woke",
    }
}

/// No approval, no request but a question, no message in the queue.
pub(crate) fn can_snooze(t: &ThreadView) -> bool {
    t.pending_approvals == 0
        && t.pending_request_kind
            .as_deref()
            .is_none_or(|k| k == "user_input")
        && t.queued_turns == 0
}

/// The name of the group of a thread. "subagents" is a name of the machine, not a group.
fn group_of(t: &ThreadView) -> Option<String> {
    let name = swift::trim(t.group_name.as_deref()?);
    (!name.is_empty() && name != "subagents").then(|| name.to_string())
}

struct Builder<'a> {
    input: &'a ChatListInput,
    names: HashMap<&'a str, &'a str>,
    goals: HashSet<&'a str>,
    by_branch: HashMap<&'a str, &'a ListedPullRequest>,
    by_number: HashMap<u64, &'a ListedPullRequest>,
    bots: HashSet<&'a str>,
    hits: HashSet<&'a str>,
    /// The filtered project and the ones grouped with it.
    scope: Option<HashSet<String>>,
    query: String,
}

impl Builder<'_> {
    fn is_bot(&self, t: &ThreadView) -> bool {
        project_of(t).starts_with(BOT_PROJECT_PREFIX) || self.bots.contains(t.id.as_str())
    }

    fn matches(&self, t: &ThreadView) -> bool {
        let has = |text: &str| text.to_lowercase().contains(&self.query);
        self.query.is_empty()
            || has(&t.title)
            || t.branch.as_deref().is_some_and(has)
            || self.hits.contains(t.id.as_str())
    }

    fn keeps(&self, t: &ThreadView) -> bool {
        !t.is_side_chat
            && !self.is_bot(t)
            && self
                .scope
                .as_ref()
                .is_none_or(|s| s.contains(project_of(t)))
            && self.matches(t)
    }

    /// Of the branch first (never for the main one), else the link the machine keeps.
    fn pull_request(&self, t: &ThreadView) -> Option<ChatPullRequest> {
        let branch = t
            .branch
            .as_deref()
            .filter(|b| !matches!(*b, "main" | "master"));
        let linked = self.input.linked_pull_requests.get(&t.id);
        let found = branch
            .and_then(|b| self.by_branch.get(b))
            .or_else(|| self.by_number.get(linked?));
        match found {
            Some(p) => Some(ChatPullRequest {
                number: p.number,
                state: Some(p.state.clone()),
            }),
            None => linked.map(|n| ChatPullRequest {
                number: *n,
                state: None,
            }),
        }
    }

    fn row(&self, t: &ThreadView, shelf: ChatShelf) -> ChatRow {
        let now = self.input.now_ms;
        let status = match shelf {
            ChatShelf::Snoozed | ChatShelf::Settled => None,
            _ => status_of(t, self.input.phase, self.goals.contains(t.id.as_str()), now),
        };
        let stopped = is_failed(&t.status) || t.status == "paused_usage_limit";
        let runs = matches!(
            status,
            Some(ChatStatus::SettingUp | ChatStatus::Working | ChatStatus::Goal)
        );
        let time = match (shelf, t.snoozed_until_ms) {
            // Time left, in the words of a time past.
            (ChatShelf::Snoozed, Some(until)) => relative_age(now - (until - now), now),
            (ChatShelf::Settled, _) => {
                relative_age(t.settled_at_ms.unwrap_or(t.updated_at_ms), now)
            }
            _ => relative_age(t.updated_at_ms, now),
        };
        ChatRow {
            id: t.id.clone(),
            project_id: project_of(t).into(),
            title: t.title.clone(),
            project_name: self.names.get(project_of(t)).map(|n| n.to_string()),
            provider_instance_id: t.provider_instance_id.clone(),
            pinned: t.pinned,
            shelf,
            status,
            status_label: status.map(|s| label_of(s).into()),
            timer_start_ms: t.run_started_at_ms.filter(|_| runs),
            error: t
                .run_error_message
                .clone()
                .filter(|m| stopped && !m.is_empty())
                .and_then(error_cause),
            time,
            pull_request: self.pull_request(t),
            has_branch: t.branch.is_some(),
            is_working: is_run_working(t.status.clone()),
            is_awaiting_input: t.status == "awaiting_input",
            group_name: group_of(t),
            can_snooze: can_snooze(t),
        }
    }
}

fn attention<'a>(
    threads: impl IntoIterator<Item = &'a (&'a ThreadView, ChatRow)>,
) -> Option<ChatAttention> {
    let (mut failed, mut done, mut working) = (false, false, false);
    for (t, row) in threads {
        if t.pending_approvals > 0
            || matches!(t.status.as_str(), "awaiting_input" | "paused_usage_limit")
        {
            return Some(ChatAttention::NeedsYou);
        }
        if is_failed(&t.status) {
            failed = true;
        } else if row.status == Some(ChatStatus::Done) {
            done = true;
        } else if row.is_working {
            working = true;
        }
    }
    if failed {
        Some(ChatAttention::Failed)
    } else if done {
        Some(ChatAttention::Done)
    } else {
        working.then_some(ChatAttention::Working)
    }
}

type Placed<'a> = (&'a ThreadView, ChatRow);

fn in_order<'a>(ids: Vec<String>, by_id: &HashMap<&str, &Placed<'a>>) -> Vec<Placed<'a>> {
    ids.iter()
        .filter_map(|id| by_id.get(id.as_str()).map(|p| (p.0, p.1.clone())))
        .collect()
}

fn rows(placed: Vec<Placed<'_>>) -> Vec<ChatRow> {
    placed.into_iter().map(|(_, r)| r).collect()
}

/// Rows in their order; a group takes the place of its first thread.
fn grouped(list: Vec<ChatRow>) -> Vec<ChatEntry> {
    let mut out: Vec<ChatEntry> = vec![];
    for row in list {
        let group = row.group_name.clone();
        let known = group
            .as_ref()
            .and_then(|_| out.iter_mut().find(|e| e.group == group));
        match known {
            Some(entry) => entry.rows.push(row),
            None => out.push(ChatEntry {
                group,
                rows: vec![row],
            }),
        }
    }
    out
}

/// The whole list. Call it off the UI thread when the threads, a filter or the minute change.
#[uniffi::export]
pub fn chat_list(input: ChatListInput) -> ChatList {
    let folders = input
        .projects
        .iter()
        .map(|p| ProjectFolder {
            id: p.id.clone(),
            root_path: p.root_path.clone(),
        })
        .collect();
    let sets = group_projects(input.grouping, folders, input.repositories.clone());
    let set_of = |id: &str| sets.iter().find(|s| s.project_ids.iter().any(|p| p == id));
    let mut by_branch = HashMap::new();
    for p in &input.pull_requests {
        by_branch.entry(p.head_ref.as_str()).or_insert(p);
    }
    let b = Builder {
        names: input
            .projects
            .iter()
            .map(|p| (p.id.as_str(), p.name.as_str()))
            .collect(),
        goals: input.goals.iter().map(String::as_str).collect(),
        by_number: input.pull_requests.iter().map(|p| (p.number, p)).collect(),
        bots: input.bot_threads.iter().map(String::as_str).collect(),
        hits: input.message_hits.iter().map(String::as_str).collect(),
        scope: input.project_filter.as_ref().map(|f| {
            set_of(f).map_or_else(
                || HashSet::from([f.clone()]),
                |s| s.project_ids.iter().cloned().collect(),
            )
        }),
        query: swift::trim(&input.query).to_lowercase(),
        by_branch,
        input: &input,
    };

    let visible: Vec<&ThreadView> = input.threads.iter().filter(|t| b.keeps(t)).collect();
    let by_id: HashMap<&str, &ThreadView> = visible.iter().map(|t| (t.id.as_str(), *t)).collect();
    let keys = |pinned: bool| {
        visible
            .iter()
            .filter(|t| t.pinned == pinned)
            .map(|t| sort_key(t))
            .collect()
    };
    let mut order = order_pinned_threads(keys(true));
    order.extend(order_active_threads(keys(false)));
    let (mut active, mut working, mut snoozed): (Vec<Placed>, Vec<Placed>, Vec<Placed>) =
        Default::default();
    let splits_working = input.by_project || input.working_section;
    for t in order
        .iter()
        .filter_map(|id| by_id.get(id.as_str()).copied())
    {
        if t.snoozed_until_ms.is_some_and(|until| until > input.now_ms) {
            snoozed.push((t, b.row(t, ChatShelf::Snoozed)));
        } else if splits_working && is_run_working(t.status.clone()) && t.pending_approvals == 0 {
            working.push((t, b.row(t, ChatShelf::Working)));
        } else {
            active.push((t, b.row(t, ChatShelf::Active)));
        }
    }
    snoozed.sort_by_key(|(t, _)| t.snoozed_until_ms);

    let archived_ids: HashSet<&str> = input.archived.iter().map(|t| t.id.as_str()).collect();
    let settled: Vec<ChatRow> = input
        .settled
        .iter()
        .filter(|t| b.keeps(t) && !archived_ids.contains(t.id.as_str()))
        .map(|t| b.row(t, ChatShelf::Settled))
        .collect();
    let hidden = input.settled.iter().filter(|t| b.is_bot(t)).count();
    let settled_count = if b.query.is_empty() && input.project_filter.is_none() {
        (input.settled_count as usize)
            .saturating_sub(hidden)
            .max(settled.len())
    } else {
        settled.len()
    };
    let archived: Vec<ArchivedMatch> = if b.query.is_empty() {
        vec![]
    } else {
        let found = |t: &&ThreadView| {
            !b.is_bot(t)
                && (t.title.to_lowercase().contains(&b.query) || b.hits.contains(t.id.as_str()))
        };
        let matched = input.archived.iter().filter(found);
        matched
            .map(|t| ArchivedMatch {
                thread_id: t.id.clone(),
                title: t.title.clone(),
            })
            .collect()
    };
    let selectable_ids = active
        .iter()
        .chain(&working)
        .chain(&snoozed)
        .map(|(t, _)| t.id.clone())
        .collect();

    // Projects by their last activity, settled threads included. Bots have their own pages.
    let listed: Vec<ProjectSortKey> = input
        .projects
        .iter()
        .filter(|p| p.id != NO_PROJECT_ID && !p.id.starts_with(BOT_PROJECT_PREFIX))
        .map(|p| ProjectSortKey {
            id: p.id.clone(),
            name: p.name.clone(),
            updated_at_ms: p.updated_at_ms,
        })
        .collect();
    let every = input
        .threads
        .iter()
        .chain(&input.settled)
        .map(sort_key)
        .collect();
    let project_order = order_projects_by_activity(listed.clone(), every);
    let sorted: Vec<ProjectSortKey> = project_order
        .iter()
        .filter_map(|id| listed.iter().find(|p| p.id == *id).cloned())
        .collect();
    let projects = sorted
        .iter()
        .map(|p| ChatProjectName {
            id: p.id.clone(),
            name: p.name.clone(),
        })
        .collect();
    let project = |id: &str, placed: Vec<Placed>, last_ms: i64| ChatProject {
        project_id: id.into(),
        name: set_of(id)
            .and_then(|s| s.name.clone())
            .or_else(|| b.names.get(id).map(|n| n.to_string()))
            .unwrap_or_default(),
        attention: attention(&placed),
        rows: rows(placed),
        last_activity: relative_age(last_ms, input.now_ms),
    };
    let last = |placed: &[Placed]| placed.iter().map(|(t, _)| t.updated_at_ms).max();

    let sections = if !input.by_project {
        ChatSections::Flat {
            entries: grouped(rows(active)),
            working: rows(working),
        }
    } else {
        let all: Vec<Placed> = active.into_iter().chain(working).collect();
        let placed: HashMap<&str, &Placed> = all.iter().map(|p| (p.0.id.as_str(), p)).collect();
        let keys = |keep: fn(&ThreadView) -> bool| -> Vec<ThreadSortKey> {
            all.iter()
                .filter(|(t, _)| keep(t))
                .map(|(t, _)| sort_key(t))
                .collect()
        };
        if !b.query.is_empty() {
            ChatSections::Results { rows: rows(all) }
        } else if let Some(filter) = &input.project_filter {
            let threads = in_order(order_active_threads(keys(|_| true)), &placed);
            let last = last(&threads).unwrap_or_default();
            ChatSections::Project {
                project: project(filter, threads, last),
            }
        } else {
            let organized = organize_threads(keys(|t| !t.pinned), sorted);
            let mut merged: Vec<(String, Vec<String>)> = vec![];
            for g in organized.projects {
                let same =
                    |id: &str| set_of(id).is_some_and(|s| s.project_ids.contains(&g.project_id));
                match merged.iter_mut().find(|(id, _)| same(id)) {
                    Some((_, ids)) => ids.extend(g.thread_ids),
                    None => merged.push((g.project_id, g.thread_ids)),
                }
            }
            ChatSections::Organized {
                pinned: rows(in_order(order_pinned_threads(keys(|t| t.pinned)), &placed)),
                chats: rows(in_order(organized.chats, &placed)),
                projects: merged
                    .into_iter()
                    .map(|(id, ids)| {
                        let of_set = in_order(ids, &placed)
                            .iter()
                            .map(|(t, _)| sort_key(t))
                            .collect();
                        let threads = in_order(order_active_threads(of_set), &placed);
                        let last = last(&threads).unwrap_or_default();
                        project(&id, threads, last)
                    })
                    .collect(),
            }
        }
    };
    let main_empty = match &sections {
        ChatSections::Organized {
            pinned,
            chats,
            projects,
        } => pinned.is_empty() && chats.is_empty() && projects.is_empty(),
        ChatSections::Project { project } => project.rows.is_empty(),
        ChatSections::Results { rows } => rows.is_empty(),
        ChatSections::Flat { entries, working } => entries.is_empty() && working.is_empty(),
    };
    let mut group_names: Vec<String> = input.threads.iter().filter_map(group_of).collect();
    group_names.sort();
    group_names.dedup();
    ChatList {
        is_empty: main_empty && snoozed.is_empty() && settled.is_empty() && archived.is_empty(),
        sections,
        snoozed: rows(snoozed),
        settled,
        settled_count: settled_count as u32,
        archived,
        selectable_ids,
        projects,
        group_names,
    }
}

#[cfg(test)]
#[path = "chat_list_tests.rs"]
mod tests;
