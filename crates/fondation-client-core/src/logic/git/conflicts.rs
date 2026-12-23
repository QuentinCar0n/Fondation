//! Conflicts of a merge or a rebase (`MergeConflicts.swift`): titles, blocks, and what the window
//! does next. The daemon does the git part.

use std::collections::HashMap;

use serde::Deserialize;
use serde_json::json;

use crate::logic::error::LogicError;
use crate::logic::plan::{CallPlan, read, refusal};
use crate::logic::swift::split_line_feed;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ConflictFile {
    pub path: String,
    pub kind: String,
    pub resolved: bool,
    /// "Both modified", computed by the core.
    #[serde(skip)]
    pub kind_label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ConflictState {
    /// merge, rebase, cherry-pick, revert; none when nothing is in progress.
    pub operation: Option<String>,
    pub ours_label: Option<String>,
    pub theirs_label: Option<String>,
    pub step: Option<i64>,
    pub total_steps: Option<i64>,
    pub files: Vec<ConflictFile>,
    pub unresolved: i64,
    pub can_continue: bool,
    /// "Merging feature into main".
    #[serde(skip)]
    pub title: String,
    /// "2 files with conflicts", for the banner above the diff.
    #[serde(skip)]
    pub banner: String,
    /// "1 of 3 files left", for the window.
    #[serde(skip)]
    pub progress: String,
}

fn title(s: &ConflictState) -> String {
    let ours = s.ours_label.as_deref().unwrap_or("HEAD");
    let theirs = s.theirs_label.as_deref().unwrap_or("the other side");
    match s.operation.as_deref() {
        Some("merge") => format!("Merging {theirs} into {ours}"),
        Some("rebase") => match (s.step, s.total_steps) {
            (Some(step), Some(total)) => {
                format!("Rebasing onto {ours} (step {step} of {total})")
            }
            _ => format!("Rebasing onto {ours}"),
        },
        Some("cherry-pick") => format!("Cherry-picking {theirs}"),
        Some("revert") => format!("Reverting {theirs}"),
        _ => "No merge in progress".into(),
    }
}

fn kind_label(kind: &str) -> &'static str {
    match kind {
        "both-modified" => "Both modified",
        "both-added" => "Both added",
        "deleted-by-us" => "Deleted by us",
        "deleted-by-them" => "Deleted by them",
        "added-by-us" => "Added by us",
        "added-by-them" => "Added by them",
        _ => "Both deleted",
    }
}

/// `GET /api/threads/<id>/conflicts`, and the `state` of an action.
#[uniffi::export]
pub fn conflict_state(json: String) -> Result<ConflictState, LogicError> {
    Ok(with_texts(read(&json)?))
}

fn with_texts(mut s: ConflictState) -> ConflictState {
    s.title = title(&s);
    s.banner = match s.unresolved {
        0 => "All conflicts resolved".into(),
        1 => "1 file with conflicts".into(),
        n => format!("{n} files with conflicts"),
    };
    s.progress = if s.unresolved == 0 {
        "Every file is resolved. Continue to finish.".into()
    } else {
        format!("{} of {} files left", s.unresolved, s.files.len())
    };
    for f in &mut s.files {
        f.kind_label = kind_label(&f.kind).into();
    }
    s
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ConflictSegment {
    /// `folded`: what to show, one entry per line; `skipped` of them say how many are hidden.
    Common {
        text: String,
        folded: Vec<ConflictLine>,
    },
    Conflict {
        index: u32,
        ours: String,
        base: String,
        theirs: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConflictLine {
    pub text: String,
    /// "⋯ 12 unchanged lines": drawn dimmed.
    pub skipped: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConflictFileDetail {
    pub path: String,
    pub kind: String,
    pub resolved: bool,
    pub binary: bool,
    pub base: Option<String>,
    pub ours: Option<String>,
    pub theirs: Option<String>,
    pub working: Option<String>,
    /// Empty when one side deleted the file.
    pub segments: Vec<ConflictSegment>,
    pub conflict_count: u32,
}

/// Unchanged text: three lines on each side, the rest folded; seven lines or less stay whole.
fn fold(text: &str) -> Vec<ConflictLine> {
    let line = |text: &str| ConflictLine {
        text: text.strip_suffix('\r').unwrap_or(text).into(),
        skipped: false,
    };
    let mut lines: Vec<&str> = split_line_feed(text).collect();
    if lines.last() == Some(&"") {
        lines.pop();
    }
    if lines.len() <= 7 {
        return lines.into_iter().map(line).collect();
    }
    let hidden = ConflictLine {
        text: format!("⋯ {} unchanged lines", lines.len() - 6),
        skipped: true,
    };
    let (head, tail) = (&lines[..3], &lines[lines.len() - 3..]);
    let head = head.iter().map(|l| line(l)).chain([hidden]);
    head.chain(tail.iter().map(|l| line(l))).collect()
}

/// `GET /api/threads/<id>/conflicts/file?path=`.
#[uniffi::export]
pub fn conflict_file(json: String) -> Result<ConflictFileDetail, LogicError> {
    #[derive(Deserialize)]
    #[serde(tag = "kind")]
    enum Segment {
        #[serde(rename = "conflict")]
        Conflict {
            index: u32,
            ours: String,
            base: String,
            theirs: String,
        },
        #[serde(untagged)]
        Common { text: String },
    }
    #[derive(Deserialize)]
    struct Detail {
        path: String,
        kind: String,
        resolved: bool,
        binary: bool,
        base: Option<String>,
        ours: Option<String>,
        theirs: Option<String>,
        working: Option<String>,
        segments: Vec<Segment>,
        conflict_count: u32,
    }
    let d: Detail = read(&json)?;
    let segment = |s: Segment| match s {
        Segment::Common { text } => ConflictSegment::Common {
            folded: fold(&text),
            text,
        },
        Segment::Conflict {
            index,
            ours,
            base,
            theirs,
        } => ConflictSegment::Conflict {
            index,
            ours,
            base,
            theirs,
        },
    };
    Ok(ConflictFileDetail {
        path: d.path,
        kind: d.kind,
        resolved: d.resolved,
        binary: d.binary,
        base: d.base,
        ours: d.ours,
        theirs: d.theirs,
        working: d.working,
        segments: d.segments.into_iter().map(segment).collect(),
        conflict_count: d.conflict_count,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConflictChoice {
    Ours,
    Theirs,
    /// Ours, then theirs.
    Both,
    Base,
    /// The text the user wrote for this block (it starts as ours).
    Custom,
}

impl ConflictChoice {
    fn wire(self) -> &'static str {
        match self {
            Self::Ours => "ours",
            Self::Theirs => "theirs",
            Self::Both => "both",
            Self::Base => "base",
            Self::Custom => "custom",
        }
    }
}

/// What follows "Conflict 2 · ".
#[uniffi::export]
pub fn conflict_choice_caption(choice: ConflictChoice) -> String {
    match choice {
        ConflictChoice::Ours => "ours",
        ConflictChoice::Theirs => "theirs",
        ConflictChoice::Both => "ours then theirs",
        ConflictChoice::Base => "base",
        ConflictChoice::Custom => "edited",
    }
    .into()
}

/// Whether every block has its choice: "Apply" waits for it.
#[uniffi::export]
pub fn conflict_all_chosen(conflict_count: u32, choices: HashMap<u32, ConflictChoice>) -> bool {
    conflict_count > 0 && (0..conflict_count).all(|i| choices.contains_key(&i))
}

/// The file to open. `selected`: the one open. `keep_selection`: true when the window loads or
/// reads again (only an empty selection is filled, and a narrow window stays on its list), false
/// after a file was resolved (go to the next one, else load this one again).
#[uniffi::export]
pub fn conflict_file_to_open(
    files: Vec<ConflictFile>,
    selected: Option<String>,
    keep_selection: bool,
    narrow: bool,
) -> Option<String> {
    let next = files.iter().find(|f| !f.resolved).map(|f| f.path.clone());
    if !keep_selection {
        return next.or(selected);
    }
    if selected.is_some() || narrow {
        return None;
    }
    next.or_else(|| files.first().map(|f| f.path.clone()))
}

/// How a file is resolved.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ConflictResolution {
    /// Ours or theirs for the whole file.
    Side { side: ConflictChoice },
    /// One choice per block (a block without one takes ours), and the texts written by hand.
    Blocks {
        conflict_count: u32,
        choices: HashMap<u32, ConflictChoice>,
        custom: HashMap<u32, String>,
    },
    /// The file written by hand.
    Content { content: String },
    /// Staged as it is on the disk; refused while markers remain.
    MarkOnly,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ConflictCall {
    State,
    File {
        path: String,
    },
    Resolve {
        path: String,
        resolution: ConflictResolution,
    },
    /// The user confirmed. "Commit merge" or "Continue" is `Continue`.
    Abort,
    Continue,
    /// Starts an operation (merge, rebase...) with `reference`.
    Start {
        operation: String,
        reference: String,
    },
}

/// After a resolution or an action, read the diff of the thread again; after an action, the
/// git state too.
#[uniffi::export]
pub fn conflict_plan(thread_id: String, call: ConflictCall) -> CallPlan {
    let route = |what: &str| format!("/api/threads/{thread_id}/conflicts{what}");
    match call {
        ConflictCall::State => CallPlan::get(route("")),
        ConflictCall::File { path } => CallPlan::get(route("/file")).query("path", path),
        ConflictCall::Resolve { path, resolution } => {
            let mark_only = resolution == ConflictResolution::MarkOnly;
            let mut body = json!({ "path": path, "mark_only": mark_only, "force": false });
            match resolution {
                ConflictResolution::Side { side } => body["side"] = json!(side.wire()),
                ConflictResolution::Blocks {
                    conflict_count,
                    choices,
                    custom,
                } => {
                    body["choices"] = (0..conflict_count)
                        .map(|i| choices.get(&i).map_or("ours", |c| c.wire()))
                        .collect();
                    if !custom.is_empty() {
                        body["custom"] = json!(custom);
                    }
                }
                ConflictResolution::Content { content } => body["content"] = json!(content),
                ConflictResolution::MarkOnly => {}
            }
            CallPlan::post(route("/resolve"), body)
        }
        ConflictCall::Abort => CallPlan::post(route("/abort"), json!({})),
        ConflictCall::Continue => CallPlan::post(route("/continue"), json!({})),
        ConflictCall::Start {
            operation,
            reference,
        } => CallPlan::post(
            route("/start"),
            json!({ "operation": operation, "reference": reference }),
        ),
    }
    .seconds(90)
}

/// The red text when the machine refused a call; `State` fails without a word.
#[uniffi::export]
pub fn conflict_failure(call: ConflictCall, body: String) -> Option<String> {
    let fallback = match call {
        ConflictCall::State => return None,
        ConflictCall::File { .. } => "Could not load the conflict.",
        ConflictCall::Resolve { .. } => "Could not resolve the file.",
        _ => "Git refused the action.",
    };
    Some(refusal(&body, fallback))
}

/// The answer of an action.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConflictActionResult {
    pub message: String,
    pub state: ConflictState,
    /// The operation is over: close the window. Else read the conflicts again, from no selection.
    pub done: bool,
}

#[uniffi::export]
pub fn conflict_action_result(json: String) -> Result<ConflictActionResult, LogicError> {
    #[derive(Deserialize)]
    struct Wire {
        outcome: String,
        message: String,
        state: ConflictState,
    }
    let w: Wire = read(&json)?;
    Ok(ConflictActionResult {
        done: w.outcome == "done",
        message: w.message,
        state: with_texts(w.state),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_conflict_state_and_title() {
        let s = conflict_state(
            r#"{"operation":"rebase","ours_label":"main","theirs_label":"abc123 feature","step":1,"total_steps":3,
             "files":[{"path":"a.txt","kind":"both-modified","resolved":false},{"path":"b.txt","kind":"deleted-by-us","resolved":true}],
             "unresolved":1,"can_continue":false}"#
                .into(),
        )
        .unwrap();
        assert!(s.operation.is_some() && !s.can_continue);
        assert_eq!(s.title, "Rebasing onto main (step 1 of 3)");
        assert_eq!(s.files[1].kind_label, "Deleted by us");
        assert_eq!(s.banner, "1 file with conflicts");
        assert_eq!(s.progress, "1 of 2 files left");
        let merge = conflict_state(
            r#"{"operation":"merge","ours_label":"main","theirs_label":"feature","step":null,"total_steps":null,"files":[],"unresolved":0,"can_continue":true}"#
                .into(),
        )
        .unwrap();
        assert_eq!(merge.title, "Merging feature into main");
        assert_eq!(
            merge.progress,
            "Every file is resolved. Continue to finish."
        );
        for (operation, title) in [
            (Some("cherry-pick"), "Cherry-picking the other side"),
            (Some("revert"), "Reverting the other side"),
            (Some("rebase"), "Rebasing onto HEAD"),
            (None, "No merge in progress"),
        ] {
            let json = json!({"operation": operation, "files": [], "unresolved": 0, "can_continue": false});
            assert_eq!(conflict_state(json.to_string()).unwrap().title, title);
        }
    }

    #[test]
    fn decodes_conflict_segments() {
        let d = conflict_file(
            r#"{"path":"a.txt","kind":"both-modified","resolved":false,"binary":false,"base":"1\n2\n","ours":"1\nM\n","theirs":"1\nF\n",
             "working":"x","segments":[{"kind":"common","text":"1\n"},{"kind":"conflict","index":0,"ours":"M\n","base":"2\n","theirs":"F\n"}],
             "conflict_count":1}"#
                .into(),
        )
        .unwrap();
        assert_eq!(d.conflict_count, 1);
        assert!(
            matches!(&d.segments[0], ConflictSegment::Common { text, folded }
            if text == "1\n" && folded.len() == 1)
        );
        assert_eq!(
            d.segments[1],
            ConflictSegment::Conflict {
                index: 0,
                ours: "M\n".into(),
                base: "2\n".into(),
                theirs: "F\n".into()
            }
        );
    }

    #[test]
    fn unchanged_text_is_folded() {
        let texts = |n: usize, end: &str| -> Vec<String> {
            let text: String = (1..=n).map(|i| format!("{i}{end}")).collect();
            fold(&text).into_iter().map(|l| l.text).collect()
        };
        assert_eq!(texts(7, "\n").len(), 7);
        let long = ["1", "2", "3", "⋯ 14 unchanged lines", "18", "19", "20"];
        assert_eq!(texts(20, "\n"), long);
        assert_eq!(texts(20, "\r\n"), long);
    }

    fn body(resolution: ConflictResolution) -> serde_json::Value {
        let call = ConflictCall::Resolve {
            path: "a".into(),
            resolution,
        };
        let p = conflict_plan("t".into(), call);
        assert_eq!(p.path, "/api/threads/t/conflicts/resolve");
        serde_json::from_str(&p.body.unwrap()).unwrap()
    }

    #[test]
    fn a_resolution_has_one_form() {
        assert_eq!(
            body(ConflictResolution::Side {
                side: ConflictChoice::Theirs
            }),
            json!({"path": "a", "mark_only": false, "force": false, "side": "theirs"})
        );
        let choices = HashMap::from([(1, ConflictChoice::Custom)]);
        assert!(!conflict_all_chosen(2, choices.clone()));
        assert!(!conflict_all_chosen(0, HashMap::new()));
        assert_eq!(
            body(ConflictResolution::Blocks {
                conflict_count: 2,
                choices,
                custom: HashMap::from([(1, "mine".into())])
            }),
            json!({"path": "a", "mark_only": false, "force": false,
                "choices": ["ours", "custom"], "custom": {"1": "mine"}})
        );
        assert_eq!(
            body(ConflictResolution::MarkOnly),
            json!({"path": "a", "mark_only": true, "force": false})
        );
        assert_eq!(
            conflict_failure(ConflictCall::Abort, " \n".into()).as_deref(),
            Some("Git refused the action.")
        );
        assert_eq!(
            conflict_choice_caption(ConflictChoice::Both),
            "ours then theirs"
        );
    }

    #[test]
    fn the_window_moves_to_the_next_conflict() {
        let file = |path: &str, resolved| ConflictFile {
            path: path.into(),
            kind: String::new(),
            resolved,
            kind_label: String::new(),
        };
        let open = |a, b, selected: Option<&str>, keep, narrow| {
            let files = vec![file("a", a), file("b", b)];
            conflict_file_to_open(files, selected.map(Into::into), keep, narrow)
        };
        assert_eq!(open(true, false, None, true, false).as_deref(), Some("b"));
        assert_eq!(open(true, true, None, true, false).as_deref(), Some("a"));
        assert_eq!(open(true, false, None, true, true), None);
        assert_eq!(open(true, false, Some("a"), true, false), None);
        assert_eq!(
            open(true, false, Some("a"), false, false).as_deref(),
            Some("b")
        );
        assert_eq!(
            open(true, true, Some("b"), false, false).as_deref(),
            Some("b")
        );
    }

    #[test]
    fn a_finished_operation_closes_the_window() {
        let state = json!({"files": [], "unresolved": 0, "can_continue": false});
        let result = |outcome: &str| {
            let json = json!({"outcome": outcome, "message": "m", "state": state});
            conflict_action_result(json.to_string()).unwrap()
        };
        assert!(result("done").done && !result("conflicts").done);
        assert_eq!(result("done").state.title, "No merge in progress");
    }
}
