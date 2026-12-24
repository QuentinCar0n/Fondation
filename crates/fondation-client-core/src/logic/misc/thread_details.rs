//! The card "Thread details" (`ThreadDetailsLayout` of `PanelExtras.swift`): which of its parts
//! show, in which order, and what is kept of both choices.
//!
//! `items` is the setting `pref.threadDetails.items` (`"tasks=1,servers=0"`: only what differs
//! from the usual choice), `order` is `pref.threadDetails.order` (ids of blocks, with commas).

use std::collections::BTreeMap;

use crate::ffi_types::ThreadView;
use crate::logic::composer::send::is_run_working;
use crate::logic::text::format::elapsed_short_between;

/// A line of the menu "Show in thread details".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadDetailsItem {
    pub id: String,
    pub label: String,
    pub visible: bool,
}

/// A block of the card, with the name of its "Move" handle.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadDetailsBlock {
    pub id: String,
    pub label: String,
}

/// What there is to show for the open thread.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ThreadDetailsFacts {
    /// Repositories added to the thread.
    pub repositories: bool,
    /// Local servers were found.
    pub servers: bool,
    /// Automations of the project that write in this thread.
    pub automations: bool,
    /// A parent thread, or a sub-agent.
    pub lineage: bool,
    pub side_chats: bool,
}

/// Id, label, shown at first.
const ITEMS: [(&str, &str, bool); 14] = [
    ("environment", "Environment and worktree", true),
    ("openIn", "Open in editor", true),
    ("scripts", "Project scripts", true),
    ("branch", "Branch and pull request", true),
    ("gitActions", "Git actions", true),
    ("changes", "Changes", true),
    ("servers", "Servers", true),
    ("automations", "Automations", true),
    ("lineage", "Lineage", true),
    ("sideChats", "Side chats", true),
    ("tasks", "Agent tasks", false),
    ("usage", "Usage limits", false),
    ("context", "Context window", false),
    ("machineLoad", "Machine load", false),
];

/// Id, label, group: neighbours of the same group share a section.
const BLOCKS: [(&str, &str, &str); 13] = [
    ("environment", "Environment and worktree", "workspace"),
    ("openIn", "Open in editor", "workspace"),
    ("scripts", "Project scripts", "workspace"),
    ("branch", "Branch and pull request", "versionControl"),
    ("git", "Git actions", "versionControl"),
    ("repositories", "Repositories", "versionControl"),
    ("servers", "Servers", ""),
    ("automations", "Automations", ""),
    ("relationships", "Lineage and side chats", ""),
    ("tasks", "Agent tasks", ""),
    ("usage", "Usage limits", ""),
    ("context", "Context window", ""),
    ("machineLoad", "Machine load", ""),
];

fn choices(items: &str) -> BTreeMap<&str, bool> {
    items
        .split(',')
        .filter_map(|part| part.split_once('='))
        .filter(|(id, value)| !id.is_empty() && !value.is_empty() && !value.contains('='))
        .map(|(id, value)| (id, value == "1"))
        .collect()
}

fn visible(items: &str, id: &str) -> bool {
    let usual = ITEMS.iter().any(|(i, _, shown)| *i == id && *shown);
    choices(items).get(id).copied().unwrap_or(usual)
}

/// The menu, in its order.
#[uniffi::export]
pub fn thread_details_items(items: &str) -> Vec<ThreadDetailsItem> {
    let line = |(id, label, _): &(&str, &str, bool)| ThreadDetailsItem {
        id: (*id).into(),
        label: (*label).into(),
        visible: visible(items, id),
    };
    ITEMS.iter().map(line).collect()
}

/// The setting after a click on a line. A choice that is the usual one is not kept.
#[uniffi::export]
pub fn thread_details_toggled(items: &str, id: &str) -> String {
    let mut all = choices(items);
    let next = !visible(items, id);
    if ITEMS.iter().any(|(i, _, usual)| *i == id && *usual == next) {
        all.remove(id);
    } else {
        all.insert(id, next);
    }
    let part = |(id, on): (&str, bool)| format!("{id}={}", u8::from(on));
    all.into_iter().map(part).collect::<Vec<_>>().join(",")
}

fn known(id: &str) -> Option<&'static str> {
    BLOCKS.iter().map(|b| b.0).find(|b| *b == id)
}

/// Every block: the kept order, and those it does not name after the one they usually follow.
fn arranged(order: &str) -> Vec<&'static str> {
    let mut out: Vec<&'static str> = Vec::new();
    for id in order.split(',').filter_map(known) {
        if !out.contains(&id) {
            out.push(id);
        }
    }
    for (n, (id, ..)) in BLOCKS.iter().enumerate() {
        if out.contains(id) {
            continue;
        }
        // The one before it is there: this loop put it in.
        let at = match n.checked_sub(1).map(|p| BLOCKS[p].0) {
            None => 0,
            Some(before) => out.iter().position(|b| *b == before).map_or(0, |i| i + 1),
        };
        out.insert(at, id);
    }
    out
}

/// What to keep of an order: nothing for the usual one.
fn kept(order: &[&str]) -> String {
    if order.iter().eq(BLOCKS.iter().map(|b| &b.0)) {
        String::new()
    } else {
        order.join(",")
    }
}

/// The blocks to draw, by section, from top to bottom.
#[uniffi::export]
pub fn thread_details_sections(
    items: &str,
    order: &str,
    facts: ThreadDetailsFacts,
) -> Vec<Vec<ThreadDetailsBlock>> {
    let on = |id: &str| visible(items, id);
    let shown = |id: &str| match id {
        "git" => on("gitActions") || on("changes"),
        "repositories" => facts.repositories,
        "servers" => on("servers") && facts.servers,
        "automations" => on("automations") && facts.automations,
        "relationships" => {
            (on("lineage") && facts.lineage) || (on("sideChats") && facts.side_chats)
        }
        other => on(other),
    };
    let mut out: Vec<Vec<ThreadDetailsBlock>> = Vec::new();
    let mut last = "";
    for id in arranged(order).into_iter().filter(|b| shown(b)) {
        let Some((id, label, group)) = BLOCKS.iter().find(|b| b.0 == id) else {
            continue;
        };
        let block = ThreadDetailsBlock {
            id: (*id).into(),
            label: (*label).into(),
        };
        match out.last_mut() {
            Some(section) if !group.is_empty() && *group == last => section.push(block),
            _ => out.push(vec![block]),
        }
        last = group;
    }
    out
}

/// "Move up" (-1) and "Move down" (1).
#[uniffi::export]
pub fn thread_details_moved(order: &str, id: &str, by: i32) -> String {
    let mut all = arranged(order);
    let Some(at) = all.iter().position(|b| *b == id) else {
        return order.into();
    };
    let to = (at as i64 + i64::from(by)).clamp(0, all.len() as i64 - 1) as usize;
    let block = all.remove(at);
    all.insert(to, block);
    kept(&all)
}

/// A block dropped on another one goes before it.
#[uniffi::export]
pub fn thread_details_dropped(order: &str, id: &str, target: &str) -> String {
    let mut all = arranged(order);
    let Some(at) = all.iter().position(|b| *b == id).filter(|_| id != target) else {
        return order.into();
    };
    let block = all.remove(at);
    let to = all.iter().position(|b| *b == target).unwrap_or(all.len());
    all.insert(to, block);
    kept(&all)
}

/// The state of a sub-agent beside its title (`SubagentStatus` of the Mac), asked again now and then.
#[uniffi::export]
pub fn thread_details_agent_status(agent: ThreadView, now_ms: i64) -> String {
    let rest = if agent.settled_at_ms.is_none() {
        "Idle · resumable"
    } else {
        "Completed"
    };
    match agent.status.as_str() {
        s if is_run_working(s.into()) => match agent.run_started_at_ms {
            Some(from) => format!("Working {}", elapsed_short_between(from, now_ms)),
            None => "Working".into(),
        },
        "awaiting_input" => "Waiting".into(),
        "failed" => "Failed".into(),
        "idle" | "cancelled" => "Idle · resumable".into(),
        _ => rest.into(),
    }
}

/// "2 subagents running".
#[uniffi::export]
pub fn thread_details_agents_running(agents: &[ThreadView]) -> String {
    let n = agents
        .iter()
        .filter(|a| is_run_working(a.status.clone()))
        .count();
    format!("{n} subagent{} running", if n == 1 { "" } else { "s" })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_sub_agent_says_what_it_does() {
        let agent = |status: &str, from: Option<i64>, settled: Option<i64>| ThreadView {
            status: status.into(),
            run_started_at_ms: from,
            settled_at_ms: settled,
            ..ThreadView::default()
        };
        let say = |a: &ThreadView| thread_details_agent_status(a.clone(), 250_000);
        assert_eq!(say(&agent("running", Some(10_000), None)), "Working 4m");
        assert_eq!(say(&agent("starting", None, None)), "Working");
        assert_eq!(say(&agent("awaiting_input", None, None)), "Waiting");
        assert_eq!(say(&agent("completed", None, None)), "Idle · resumable");
        assert_eq!(say(&agent("completed", None, Some(1))), "Completed");
        assert_eq!(say(&agent("cancelled", None, Some(1))), "Idle · resumable");
        assert_eq!(say(&agent("failed", None, None)), "Failed");
        let all = [agent("running", None, None), agent("idle", None, None)];
        assert_eq!(thread_details_agents_running(&all), "1 subagent running");
        assert_eq!(thread_details_agents_running(&[]), "0 subagents running");
    }

    fn ids(items: &str, order: &str, facts: ThreadDetailsFacts) -> Vec<String> {
        thread_details_sections(items, order, facts)
            .into_iter()
            .map(|s| s.into_iter().map(|b| b.id).collect::<Vec<_>>().join("+"))
            .collect()
    }

    #[test]
    fn a_choice_is_kept_only_while_it_differs() {
        assert_eq!(
            thread_details_items("")
                .iter()
                .filter(|i| i.visible)
                .count(),
            10
        );
        let one = thread_details_toggled("", "tasks");
        assert_eq!(one, "tasks=1");
        let two = thread_details_toggled(&one, "servers");
        assert_eq!(two, "servers=0,tasks=1");
        assert_eq!(thread_details_toggled(&two, "tasks"), "servers=0");
        assert_eq!(thread_details_toggled("servers=0", "servers"), "");
        let shown = |items: &str, id: &str| {
            let all = thread_details_items(items);
            all.into_iter().any(|i| i.id == id && i.visible)
        };
        assert!(!shown("servers=0", "servers") && shown("tasks=1", "tasks"));
        // A damaged setting changes nothing.
        assert!(shown("servers,=1,servers=", "servers"));
    }

    #[test]
    fn neighbours_of_a_group_share_a_section() {
        let none = ThreadDetailsFacts::default();
        assert_eq!(
            ids("", "", none.clone()),
            ["environment+openIn+scripts", "branch+git"]
        );
        let all = ThreadDetailsFacts {
            repositories: true,
            servers: true,
            automations: true,
            lineage: true,
            side_chats: false,
        };
        assert_eq!(
            ids("", "", all.clone()),
            [
                "environment+openIn+scripts",
                "branch+git+repositories",
                "servers",
                "automations",
                "relationships"
            ]
        );
        assert_eq!(ids("lineage=0,servers=0,automations=0", "", all).len(), 2);
        assert_eq!(ids("gitActions=0", "", none.clone())[1], "branch+git");
        assert_eq!(ids("gitActions=0,changes=0", "", none)[1], "branch");
    }

    #[test]
    fn a_block_moves_and_the_usual_order_is_not_kept() {
        let up = thread_details_moved("", "openIn", -1);
        assert!(up.starts_with("openIn,environment,scripts,"));
        assert_eq!(thread_details_moved(&up, "openIn", 1), "");
        assert_eq!(thread_details_moved("", "environment", -1), "");
        assert_eq!(thread_details_moved("", "unknown", 1), "");
        let dropped = thread_details_dropped("", "machineLoad", "branch");
        assert!(dropped.starts_with("environment,openIn,scripts,machineLoad,branch,"));
        assert_eq!(thread_details_dropped("x", "git", "git"), "x");
    }

    #[test]
    fn a_block_the_order_does_not_name_follows_its_usual_neighbour() {
        let o = arranged("branch,environment,branch,nothing");
        assert_eq!(o[..2], ["branch", "git"]);
        assert_eq!(o.len(), 13);
        let at = |id| o.iter().position(|b| *b == id).unwrap();
        assert_eq!(at("openIn"), at("environment") + 1);
        assert_eq!(arranged("git")[0], "environment");
    }
}
