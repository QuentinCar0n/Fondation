//! Arrangement of a thread card in the sidebar of a computer (`SidebarRowLayout.swift`), stored as
//! JSON under `pref.appearance.sidebarRowLayout`. The phone has its own (`row_layout`).
//!
//! A token is an id, or `id:form` for those with several forms: `title:truncate`,
//! `environment:wide`, `branch:compact`. `spacer` pushes what follows to the end of the line.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, uniffi::Record)]
pub struct SidebarRowLayout {
    pub top: Vec<String>,
    pub middle: Vec<String>,
    pub bottom: Vec<String>,
    pub hidden: Vec<String>,
    /// "Same height": lines that draw even when empty, both or none.
    pub keep: Vec<String>,
}

#[derive(Default, Deserialize)]
struct Stored {
    top: Option<Vec<String>>,
    middle: Option<Vec<String>>,
    bottom: Option<Vec<String>>,
    hidden: Option<Vec<String>>,
    keep: Option<Vec<String>>,
}

/// One item a card can show, with its words.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SidebarRowItem {
    pub id: String,
    pub label: String,
    /// The first one is the default.
    pub forms: Vec<SidebarRowForm>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SidebarRowForm {
    pub id: String,
    pub label: String,
}

/// A line of a card with its tokens. `line`: `top`, `middle`, `bottom`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SidebarRowLine {
    pub line: String,
    pub tokens: Vec<String>,
}

const LINES: [&str; 4] = ["top", "middle", "bottom", "hidden"];
const ITEMS: [(&str, &str); 12] = [
    ("title", "Thread title"),
    ("projectIcon", "Project icon"),
    ("projectName", "Project name"),
    ("environment", "Environment"),
    ("branch", "Branch and worktree"),
    ("terminals", "Running terminals"),
    ("pullRequest", "Pull request"),
    ("issues", "Linked issues"),
    ("agents", "Provider"),
    ("subagents", "Running subagents"),
    ("time", "Time and status"),
    ("spacer", "Spacer"),
];

fn forms(id: &str) -> &'static [(&'static str, &'static str)] {
    match id {
        "environment" | "branch" => &[("wide", "Icon and name"), ("compact", "Icon only")],
        "title" => &[("truncate", "One line"), ("wrap", "Wrap to two lines")],
        _ => &[],
    }
}

fn id_of(token: &str) -> &str {
    token.split(':').next().unwrap_or("")
}

/// The token with a form it has; `None` for an unknown one.
fn normalized(token: &str) -> Option<String> {
    let id = id_of(token);
    ITEMS.iter().find(|(i, _)| *i == id)?;
    let own = forms(id);
    let asked = token.split(':').nth(1).unwrap_or("");
    Some(
        match own.iter().find(|(f, _)| *f == asked).or(own.first()) {
            Some((form, _)) => format!("{id}:{form}"),
            None => id.into(),
        },
    )
}

impl SidebarRowLayout {
    fn standard() -> Self {
        let line = |ids: &[&str]| ids.iter().filter_map(|t| normalized(t)).collect();
        Self {
            top: line(&["title", "spacer", "time"]),
            middle: line(&[
                "projectIcon",
                "projectName",
                "environment:wide",
                "spacer",
                "terminals",
                "subagents",
                "pullRequest",
                "issues",
                "agents",
            ]),
            bottom: vec![],
            hidden: line(&["branch:wide"]),
            keep: vec![],
        }
    }

    fn line(&self, name: &str) -> &Vec<String> {
        match name {
            "top" => &self.top,
            "middle" => &self.middle,
            "bottom" => &self.bottom,
            _ => &self.hidden,
        }
    }

    fn line_mut(&mut self, name: &str) -> &mut Vec<String> {
        match name {
            "top" => &mut self.top,
            "middle" => &mut self.middle,
            "bottom" => &mut self.bottom,
            _ => &mut self.hidden,
        }
    }

    /// Line and index of a key: an id, or `spacer-{line}-{n}` for the nth spacer of a line.
    fn locate(&self, key: &str) -> Option<(&'static str, usize)> {
        LINES.into_iter().find_map(|line| {
            let mut spacers = 0;
            let at = self.line(line).iter().position(|t| {
                let id = id_of(t);
                if id != "spacer" {
                    return id == key;
                }
                spacers += 1;
                key == format!("spacer-{line}-{}", spacers - 1)
            });
            at.map(|i| (line, i))
        })
    }
}

/// The stored arrangement, or the standard one: unknown tokens and doubles are dropped, the title
/// is never hidden, and what is missing goes back to its standard line.
#[uniffi::export]
pub fn sidebar_row_layout(stored: String) -> SidebarRowLayout {
    let standard = SidebarRowLayout::standard();
    let Ok(raw) = serde_json::from_str::<Stored>(&stored) else {
        return standard;
    };
    let mut given = SidebarRowLayout {
        top: raw.top.unwrap_or_default(),
        middle: raw.middle.unwrap_or_default(),
        bottom: raw.bottom.unwrap_or_default(),
        hidden: raw.hidden.unwrap_or_default(),
        keep: raw.keep.unwrap_or_default(),
    };
    if LINES.iter().all(|l| given.line(l).is_empty()) {
        given = standard.clone();
    }
    let mut out = SidebarRowLayout::default();
    let mut seen = HashSet::new();
    for (from, spacers) in [(&given, true), (&standard, false)] {
        for line in LINES {
            for token in from.line(line).iter().filter_map(|t| normalized(t)) {
                let id = id_of(&token).to_string();
                if id == "spacer" {
                    if spacers && line != "hidden" {
                        out.line_mut(line).push(token);
                    }
                } else if seen.insert(id.clone()) {
                    let shown = id == "title" && line == "hidden";
                    out.line_mut(if shown { "middle" } else { line })
                        .push(token);
                }
            }
        }
    }
    if given.keep.iter().any(|k| k == "middle" || k == "bottom") {
        out.keep = vec!["middle".into(), "bottom".into()];
    }
    out
}

/// What to store: empty for the standard arrangement.
#[uniffi::export]
pub fn sidebar_row_layout_json(layout: SidebarRowLayout) -> String {
    if layout == SidebarRowLayout::standard() {
        return String::new();
    }
    serde_json::to_string(&layout).unwrap_or_default()
}

/// The items in the order of the settings.
#[uniffi::export]
pub fn sidebar_row_items() -> Vec<SidebarRowItem> {
    ITEMS
        .iter()
        .map(|(id, label)| SidebarRowItem {
            id: id.to_string(),
            label: label.to_string(),
            forms: forms(id)
                .iter()
                .map(|(id, label)| SidebarRowForm {
                    id: id.to_string(),
                    label: label.to_string(),
                })
                .collect(),
        })
        .collect()
}

/// Moves an item to a line, at an index or at its end. `key`: an id, `spacer-{line}-{n}`, or
/// `spacer-new` for one more spacer. The title is not hidden; a spacer that is goes away.
#[uniffi::export]
pub fn move_sidebar_row_item(
    layout: SidebarRowLayout,
    key: String,
    line: String,
    index: Option<u32>,
) -> SidebarRowLayout {
    let mut out = layout.clone();
    let token = match out.locate(&key) {
        Some((from, i)) => {
            let token = out.line_mut(from).remove(i);
            if id_of(&token) == "title" && line == "hidden" {
                return layout;
            }
            token
        }
        None if key == "spacer-new" => "spacer".into(),
        None => return layout,
    };
    if token == "spacer" && line == "hidden" {
        return out;
    }
    let to = out.line_mut(&line);
    let at = index.map_or(to.len(), |i| (i as usize).min(to.len()));
    to.insert(at, token);
    out
}

/// "Show Branch as > Icon only".
#[uniffi::export]
pub fn set_sidebar_row_form(
    mut layout: SidebarRowLayout,
    id: String,
    form: String,
) -> SidebarRowLayout {
    if forms(&id).iter().any(|(f, _)| *f == form) {
        for line in LINES {
            for t in layout.line_mut(line) {
                if id_of(t) == id {
                    *t = format!("{id}:{form}");
                }
            }
        }
    }
    layout
}

/// Labs, "Two-line folder rows": the title, then the rest without the project, which the folder says.
#[uniffi::export]
pub fn sidebar_folder_row_layout(layout: SidebarRowLayout) -> SidebarRowLayout {
    let (title, rest): (Vec<String>, Vec<String>) = [&layout.top, &layout.middle, &layout.bottom]
        .into_iter()
        .flatten()
        .filter(|t| !["projectIcon", "projectName"].contains(&id_of(t)))
        .cloned()
        .partition(|t| id_of(t) == "title");
    SidebarRowLayout {
        top: title,
        middle: rest,
        bottom: vec![],
        hidden: layout.hidden,
        keep: vec![],
    }
}

/// The lines a card draws. `present`: ids of the items that have something to show for the thread;
/// the title, the project and the time always do. A line under the title with nothing to show
/// goes away, and its provider logo joins the line of the title.
#[uniffi::export]
pub fn sidebar_row_lines(layout: SidebarRowLayout, present: Vec<String>) -> Vec<SidebarRowLine> {
    const OPTIONAL: [&str; 8] = [
        "environment",
        "branch",
        "terminals",
        "pullRequest",
        "issues",
        "agents",
        "subagents",
        "spacer",
    ];
    let has = |t: &String| {
        let id = id_of(t);
        !OPTIONAL.contains(&id) || present.iter().any(|p| p == id)
    };
    let drawn = ["top", "middle", "bottom"];
    let title = drawn
        .into_iter()
        .find(|l| layout.line(l).iter().any(|t| id_of(t) == "title"))
        .unwrap_or("middle");
    let kept = |l: &str| layout.keep.iter().any(|k| k == l);
    let gone = |l: &str| {
        let tokens = layout.line(l);
        l != "top"
            && l != title
            && !(kept(l) && !tokens.is_empty())
            && !tokens.iter().any(|t| id_of(t) != "agents" && has(t))
    };
    let mut out = Vec::new();
    for line in drawn.into_iter().filter(|l| !gone(l)) {
        let mut tokens = layout.line(line).clone();
        if line == title {
            for l in drawn.into_iter().filter(|l| gone(l)) {
                tokens.extend(
                    layout
                        .line(l)
                        .iter()
                        .filter(|t| id_of(t) == "agents")
                        .cloned(),
                );
            }
        }
        if tokens.is_empty() && !kept(line) {
            continue;
        }
        tokens.retain(|t| id_of(t) == "spacer" || has(t));
        out.push(SidebarRowLine {
            line: line.into(),
            tokens,
        });
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lines(l: &SidebarRowLayout, present: &[&str]) -> Vec<String> {
        sidebar_row_lines(l.clone(), present.iter().map(|p| p.to_string()).collect())
            .into_iter()
            .map(|l| format!("{} {}", l.line, l.tokens.join(" ")))
            .collect()
    }
    fn mv(l: &SidebarRowLayout, key: &str, line: &str, index: Option<u32>) -> SidebarRowLayout {
        move_sidebar_row_item(l.clone(), key.into(), line.into(), index)
    }

    #[test]
    fn stored_values_are_read_with_care() {
        let standard = sidebar_row_layout("".into());
        assert_eq!(standard, sidebar_row_layout("[[\"old\"]]".into()));
        assert_eq!(standard, sidebar_row_layout("{}".into()));
        assert_eq!(sidebar_row_layout_json(standard.clone()), "");
        let l = sidebar_row_layout(
            r#"{"top":["time","x","time"],"hidden":["title:wrap","spacer","branch:odd"],"keep":["bottom"]}"#.into(),
        );
        assert_eq!(l.top, ["time"]);
        assert_eq!(l.middle[0], "title:wrap");
        assert_eq!(l.hidden, ["branch:wide"]);
        assert!(l.middle.contains(&"environment:wide".to_string()));
        assert_eq!(l.keep, ["middle", "bottom"]);
        assert_eq!(sidebar_row_layout(sidebar_row_layout_json(l.clone())), l);
    }

    #[test]
    fn items_move_and_change_form() {
        let l = sidebar_row_layout("".into());
        assert_eq!(mv(&l, "title", "hidden", None), l);
        assert_eq!(mv(&l, "spacer-top-0", "hidden", None).top.len(), 2);
        assert_eq!(mv(&l, "spacer-new", "bottom", None).bottom, ["spacer"]);
        assert_eq!(mv(&l, "spacer-new", "hidden", None), l);
        assert_eq!(mv(&l, "branch", "top", Some(0)).top[0], "branch:wide");
        assert_eq!(mv(&l, "time", "top", Some(0)).top[0], "time");
        let l = set_sidebar_row_form(l, "branch".into(), "compact".into());
        assert_eq!(l.hidden, ["branch:compact"]);
        assert_eq!(
            set_sidebar_row_form(l.clone(), "branch".into(), "wrap".into()),
            l
        );
    }

    #[test]
    fn empty_lines_go_and_the_logo_stays() {
        let l = sidebar_row_layout("".into());
        assert_eq!(
            lines(&l, &["agents"]),
            [
                "top title:truncate spacer time",
                "middle projectIcon projectName spacer agents"
            ]
        );
        let f = sidebar_folder_row_layout(l.clone());
        assert_eq!(f.top, ["title:truncate"]);
        assert_eq!(lines(&f, &[])[1], "middle spacer time spacer");
        let mut l = mv(&l, "projectIcon", "top", None);
        l = mv(&l, "projectName", "top", None);
        assert_eq!(
            lines(&l, &["agents"]),
            ["top title:truncate spacer time projectIcon projectName agents"]
        );
        l.keep = vec!["middle".into(), "bottom".into()];
        // The middle line keeps its place; the bottom one holds no item.
        assert_eq!(lines(&l, &["agents"]).len(), 2);
    }
}
