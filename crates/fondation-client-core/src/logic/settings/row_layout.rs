//! Arrangement of a thread row in the chat list (`ThreadRowLayout.swift`), stored as JSON under
//! `fondation.mobile.threadRowLayout`.
//!
//! Item ids: `projectIcon`, `title`, `time` (or the status in its place), `environment`,
//! `pullRequest`, `provider`, `projectName`, `branch`, `subagents`, `issues`, and `spacer-N`,
//! which pushes the items after it to the end of the line.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ThreadRowLayout {
    pub top: Vec<String>,
    pub middle: Vec<String>,
    pub bottom: Vec<String>,
    pub hidden: Vec<String>,
}

/// A change made in Settings > Thread rows.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ThreadRowEdit {
    /// Moves an item to a lane at an index (the end when `None`). A spacer dropped on `hidden`
    /// is removed; the title stays on the top line.
    Move {
        id: String,
        lane: String,
        index: Option<i32>,
    },
    /// Earlier (-1) or later (+1) on its line.
    Shift {
        id: String,
        by: i32,
    },
    /// Back on its standard line, or hidden.
    SetShown {
        id: String,
        on: bool,
    },
    AddSpacer,
}

/// What one row draws: the top line and the lines under it, item ids in order.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadRowLines {
    pub top: Vec<String>,
    pub below: Vec<Vec<String>>,
}

const LANES: [&str; 4] = ["top", "middle", "bottom", "hidden"];
const STANDARD: [&[&str]; 4] = [
    &["projectIcon", "title", "time"],
    &[],
    &[
        "environment",
        "spacer-1",
        "issues",
        "pullRequest",
        "provider",
    ],
    &["projectName", "branch", "subagents"],
];

fn is_spacer(id: &str) -> bool {
    id.starts_with("spacer")
}

fn items() -> impl Iterator<Item = &'static str> {
    STANDARD
        .iter()
        .flat_map(|l| l.iter().copied())
        .filter(|id| !is_spacer(id))
}

fn standard_lane(id: &str) -> Option<&'static str> {
    (0..4)
        .find(|i| STANDARD[*i].contains(&id))
        .map(|i| LANES[i])
}

impl ThreadRowLayout {
    pub fn standard() -> Self {
        let lane = |i: usize| STANDARD[i].iter().map(|s| s.to_string()).collect();
        ThreadRowLayout {
            top: lane(0),
            middle: lane(1),
            bottom: lane(2),
            hidden: lane(3),
        }
    }

    fn lane(&self, name: &str) -> &Vec<String> {
        match name {
            "top" => &self.top,
            "middle" => &self.middle,
            "bottom" => &self.bottom,
            _ => &self.hidden,
        }
    }

    fn lane_mut(&mut self, name: &str) -> &mut Vec<String> {
        match name {
            "top" => &mut self.top,
            "middle" => &mut self.middle,
            "bottom" => &mut self.bottom,
            _ => &mut self.hidden,
        }
    }

    pub fn lane_of(&self, id: &str) -> Option<&'static str> {
        LANES
            .into_iter()
            .find(|l| self.lane(l).iter().any(|i| i == id))
    }

    pub fn shows(&self, id: &str) -> bool {
        self.lane_of(id).is_some_and(|l| l != "hidden")
    }

    fn completed(mut self) -> Self {
        for lane in LANES {
            let mut seen = std::collections::HashSet::new();
            self.lane_mut(lane).retain(|id| {
                let known = if is_spacer(id) {
                    lane != "hidden"
                } else {
                    items().any(|i| i == id)
                };
                known && seen.insert(id.clone())
            });
        }
        for id in items() {
            if self.lane_of(id).is_none() {
                self.lane_mut(standard_lane(id).unwrap_or("hidden"))
                    .push(id.into());
            }
        }
        if let Some(lane) = self.lane_of("title").filter(|l| *l != "top") {
            self.lane_mut(lane).retain(|i| i != "title");
            self.top.insert(1.min(self.top.len()), "title".into());
        }
        self
    }

    fn move_to(&mut self, id: &str, lane: &str, index: Option<i32>) {
        let Some(from) = self.lane_of(id) else {
            return;
        };
        if id == "title" && lane != "top" {
            return;
        }
        self.lane_mut(from).retain(|i| i != id);
        if lane == "hidden" && is_spacer(id) {
            return;
        }
        let l = self.lane_mut(lane);
        let at = index.map_or(l.len(), |i| (i.max(0) as usize).min(l.len()));
        l.insert(at, id.into());
    }

    pub fn apply(&mut self, edit: &ThreadRowEdit) {
        match edit {
            ThreadRowEdit::Move { id, lane, index } => self.move_to(id, lane, *index),
            ThreadRowEdit::Shift { id, by } => {
                let Some(lane) = self.lane_of(id) else {
                    return;
                };
                let l = self.lane_mut(lane);
                let Some(i) = l.iter().position(|x| x == id) else {
                    return;
                };
                if let Some(j) = i.checked_add_signed(*by as isize).filter(|j| *j < l.len()) {
                    l.swap(i, j);
                }
            }
            ThreadRowEdit::SetShown { id, on: false } => self.move_to(id, "hidden", None),
            ThreadRowEdit::SetShown { id, on: true } => {
                if self.hidden.contains(id) {
                    let lane = standard_lane(id)
                        .filter(|l| *l != "hidden")
                        .unwrap_or("bottom");
                    self.move_to(id, lane, None);
                }
            }
            ThreadRowEdit::AddSpacer => {
                let last = [&self.top, &self.middle, &self.bottom]
                    .into_iter()
                    .flatten()
                    .filter_map(|id| id.replace("spacer-", "").parse::<i64>().ok())
                    .max();
                self.bottom
                    .push(format!("spacer-{}", last.unwrap_or(0) + 1));
            }
        }
    }

    /// `present`: whether the thread has something to show for an item. The top line always
    /// draws. A line under it draws when one of its items is present; with `same_height` every
    /// line that holds an item draws. `needs_line` (an error to show) keeps one line below.
    pub fn lines(
        &self,
        present: impl Fn(&str) -> bool,
        same_height: bool,
        needs_line: bool,
    ) -> ThreadRowLines {
        let keep = |ids: &[String]| -> Vec<String> {
            ids.iter()
                .filter(|id| is_spacer(id) || present(id))
                .cloned()
                .collect()
        };
        let mut below = Vec::new();
        for lane in [&self.middle, &self.bottom] {
            let shown = keep(lane);
            let filled = shown.iter().any(|id| !is_spacer(id));
            let holds = lane.iter().any(|id| !is_spacer(id));
            if filled || (same_height && holds) {
                below.push(shown);
            }
        }
        if needs_line && below.is_empty() {
            below.push(keep(&self.bottom));
        }
        ThreadRowLines {
            top: keep(&self.top),
            below,
        }
    }
}

/// The stored layout, or the standard one. Items it misses go where the standard row has them;
/// unknown ids are dropped.
#[uniffi::export]
pub fn thread_row_layout(raw: String) -> ThreadRowLayout {
    serde_json::from_str::<ThreadRowLayout>(&raw)
        .map_or_else(|_| ThreadRowLayout::standard(), ThreadRowLayout::completed)
}

/// The JSON to store.
#[uniffi::export]
pub fn thread_row_layout_json(layout: ThreadRowLayout) -> String {
    serde_json::to_string(&layout).unwrap_or_default()
}

#[uniffi::export]
pub fn edit_thread_row_layout(mut layout: ThreadRowLayout, edit: ThreadRowEdit) -> ThreadRowLayout {
    layout.apply(&edit);
    layout
}

/// The lines of one row whose thread has the items `present`.
#[uniffi::export]
pub fn thread_row_lines(
    layout: ThreadRowLayout,
    present: Vec<String>,
    same_height: bool,
    needs_line: bool,
) -> ThreadRowLines {
    layout.lines(
        |id| present.iter().any(|p| p == id),
        same_height,
        needs_line,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mv(l: &mut ThreadRowLayout, id: &str, lane: &str, index: Option<i32>) {
        l.apply(&ThreadRowEdit::Move {
            id: id.into(),
            lane: lane.into(),
            index,
        });
    }
    fn shown(l: &mut ThreadRowLayout, id: &str, on: bool) {
        l.apply(&ThreadRowEdit::SetShown { id: id.into(), on });
    }

    #[test]
    fn empty_or_broken_stored_values_give_the_standard_row() {
        assert_eq!(thread_row_layout("".into()), ThreadRowLayout::standard());
        assert_eq!(thread_row_layout("{".into()), ThreadRowLayout::standard());
    }

    #[test]
    fn stored_layouts_gain_missing_items_and_lose_unknown_ones() {
        let raw = r#"{"top":["title","bogus"],"middle":["branch","branch"],"bottom":["pullRequest"],"hidden":["spacer-3"]}"#;
        let l = thread_row_layout(raw.into());
        assert_eq!(l.top, ["title", "projectIcon", "time"]);
        assert_eq!(l.middle, ["branch"]);
        assert_eq!(
            l.bottom,
            ["pullRequest", "environment", "issues", "provider"]
        );
        assert_eq!(l.lane_of("subagents"), Some("hidden"));
        assert!(l.hidden.iter().all(|id| !is_spacer(id)));
        assert_eq!(thread_row_layout(thread_row_layout_json(l.clone())), l);
    }

    #[test]
    fn the_title_stays_on_top_and_spacers_dropped_on_hidden_go_away() {
        let mut l = ThreadRowLayout::standard();
        mv(&mut l, "title", "hidden", None);
        mv(&mut l, "title", "bottom", None);
        assert_eq!(l.lane_of("title"), Some("top"));
        let raw = r#"{"top":["time"],"middle":["title"],"bottom":[],"hidden":[]}"#;
        assert_eq!(
            thread_row_layout(raw.into()).top,
            ["time", "title", "projectIcon"]
        );
        mv(&mut l, "spacer-1", "hidden", None);
        assert_eq!(l.lane_of("spacer-1"), None);
        l.apply(&ThreadRowEdit::AddSpacer);
        assert_eq!(l.bottom.last().unwrap(), "spacer-1");
        l.apply(&ThreadRowEdit::AddSpacer);
        assert_eq!(l.bottom.last().unwrap(), "spacer-2");
    }

    #[test]
    fn move_shift_and_switches() {
        let mut l = ThreadRowLayout::standard();
        mv(&mut l, "branch", "middle", None);
        assert!(l.middle == ["branch"] && l.shows("branch"));
        mv(&mut l, "subagents", "middle", Some(0));
        assert_eq!(l.middle, ["subagents", "branch"]);
        let later = ThreadRowEdit::Shift {
            id: "subagents".into(),
            by: 1,
        };
        l.apply(&later);
        assert_eq!(l.middle, ["branch", "subagents"]);
        l.apply(&later);
        assert_eq!(l.middle, ["branch", "subagents"]);
        shown(&mut l, "provider", false);
        assert!(!l.shows("provider") && l.hidden.contains(&"provider".to_string()));
        shown(&mut l, "provider", true);
        assert_eq!(l.lane_of("provider"), Some("bottom"));
    }

    #[test]
    fn lines_drop_empty_lines_unless_rows_keep_the_same_height() {
        let mut l = ThreadRowLayout::standard();
        mv(&mut l, "branch", "middle", None);
        let present = |id: &str| ["projectIcon", "title", "time", "provider"].contains(&id);
        let fit = l.lines(present, false, false);
        assert_eq!(fit.top, ["projectIcon", "title", "time"]);
        assert_eq!(fit.below, [["spacer-1", "provider"]]);
        let same = l.lines(present, true, false);
        assert_eq!(
            same.below,
            [vec![], vec!["spacer-1".to_string(), "provider".into()]]
        );
    }

    #[test]
    fn an_error_keeps_the_line_under_the_top() {
        let mut l = ThreadRowLayout::standard();
        for id in ["environment", "issues", "pullRequest", "provider"] {
            shown(&mut l, id, false);
        }
        assert!(l.lines(|_| true, false, false).below.is_empty());
        assert_eq!(l.lines(|_| true, false, true).below, [["spacer-1"]]);
        assert!(l.lines(|_| true, true, false).below.is_empty());
    }
}
