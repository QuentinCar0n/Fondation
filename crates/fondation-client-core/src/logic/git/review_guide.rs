//! Review guides: a pull request told as a tour of stops (`FondationAPI+ReviewGuide.swift`).

use std::collections::{BTreeMap, HashSet};
use std::sync::{Mutex, MutexGuard};

use fondation_protocol::{DiffFile, DiffLineKind};
use serde::{Deserialize, Serialize};

use crate::logic::diff::{DiffDocument, DiffLineType};
use crate::logic::error::LogicError;
use crate::logic::plan::{CallPlan, body_or_http, counted, is_ok, read};
use crate::request::RequestMethod;

mod wire {
    use serde::Deserialize;

    #[derive(Clone, Deserialize)]
    pub struct Attention {
        pub kind: String,
        pub note: String,
    }
    #[derive(Clone, Deserialize)]
    pub struct Excerpt {
        pub path: String,
        pub side: String,
        pub start: u32,
        pub end: u32,
        pub caption: String,
    }
    #[derive(Clone, Deserialize)]
    pub struct Note {
        pub path: String,
        pub line: u32,
        pub title: String,
        pub body: String,
    }
    #[derive(Clone, Deserialize)]
    pub struct Stop {
        pub title: String,
        pub summary: String,
        pub attention: Option<Attention>,
        pub excerpts: Vec<Excerpt>,
        pub files: Vec<super::ReviewGuideFile>,
        pub notes: Vec<Note>,
        pub questions: Vec<String>,
    }
    #[derive(Clone, Deserialize)]
    pub struct Model {
        pub instance_id: String,
        pub model: String,
    }
    #[derive(Clone, Deserialize)]
    pub struct Guide {
        pub head_sha: String,
        pub generated_at: String,
        pub model_selection: Model,
        pub stops: Vec<Stop>,
    }
    #[derive(Clone, Deserialize)]
    pub struct Run {
        /// Running or Failed.
        pub tag: String,
        pub head_sha: String,
        pub detail: Option<String>,
    }
    #[derive(Clone, Deserialize)]
    pub struct Answer {
        pub guide: Option<Guide>,
        pub run: Option<Run>,
        pub current_head_sha: Option<String>,
        pub enabled: bool,
    }
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewGuideAttention {
    /// tradeoff, contract, product, risk, accessibility.
    pub kind: String,
    pub label: String,
    pub note: String,
}

/// The notes of one line of an excerpt.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewGuideMarker {
    pub line: u32,
    pub markers: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewGuideExcerpt {
    pub path: String,
    /// `new` or `old`: the side `start` and `end` count on.
    pub side: String,
    pub start: u32,
    pub end: u32,
    pub caption: String,
    pub markers: Vec<ReviewGuideMarker>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ReviewGuideFile {
    pub path: String,
    pub note: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewGuideNote {
    /// A to Z, then 27, 28...
    pub marker: String,
    pub path: String,
    pub line: u32,
    pub title: String,
    pub body: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewGuideStop {
    pub title: String,
    pub summary: String,
    pub attention: Option<ReviewGuideAttention>,
    pub excerpts: Vec<ReviewGuideExcerpt>,
    pub files: Vec<ReviewGuideFile>,
    pub notes: Vec<ReviewGuideNote>,
    pub questions: Vec<String>,
    /// Every file of the stop once, excerpts first.
    pub file_paths: Vec<String>,
    /// "3 files", or "Context, no code".
    pub subline: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewGuide {
    pub head_sha: String,
    /// ISO 8601.
    pub generated_at: String,
    pub instance_id: String,
    pub model: String,
    pub stops: Vec<ReviewGuideStop>,
}

fn attention_label(kind: &str) -> &'static str {
    match kind {
        "tradeoff" => "A tradeoff to weigh",
        "contract" => "A contract to check",
        "product" => "A product call",
        "risk" => "A risk to judge",
        "accessibility" => "An accessibility call",
        _ => "Look closely",
    }
}

fn marker(index: usize) -> String {
    match u8::try_from(index) {
        Ok(i) if i < 26 => char::from(b'A' + i).into(),
        _ => (index + 1).to_string(),
    }
}

fn stop(s: wire::Stop) -> ReviewGuideStop {
    let mut seen = HashSet::new();
    let file_paths: Vec<String> = s
        .excerpts
        .iter()
        .map(|e| &e.path)
        .chain(s.files.iter().map(|f| &f.path))
        .filter(|p| seen.insert(*p))
        .cloned()
        .collect();
    let markers = |e: &wire::Excerpt| {
        let mut lines: BTreeMap<u32, Vec<String>> = BTreeMap::new();
        for (i, n) in s.notes.iter().enumerate() {
            if n.path == e.path && (e.start..=e.end).contains(&n.line) {
                lines.entry(n.line).or_default().push(marker(i));
            }
        }
        lines
            .into_iter()
            .map(|(line, markers)| ReviewGuideMarker { line, markers })
            .collect()
    };
    ReviewGuideStop {
        excerpts: s
            .excerpts
            .iter()
            .map(|e| ReviewGuideExcerpt {
                markers: markers(e),
                path: e.path.clone(),
                side: e.side.clone(),
                start: e.start,
                end: e.end,
                caption: e.caption.clone(),
            })
            .collect(),
        subline: match file_paths.len() {
            0 => "Context, no code".into(),
            n => counted(n, "file", "files"),
        },
        file_paths,
        title: s.title,
        summary: s.summary,
        attention: s.attention.map(|a| ReviewGuideAttention {
            label: attention_label(&a.kind).into(),
            kind: a.kind,
            note: a.note,
        }),
        files: s.files,
        notes: s
            .notes
            .into_iter()
            .enumerate()
            .map(|(i, n)| ReviewGuideNote {
                marker: marker(i),
                path: n.path,
                line: n.line,
                title: n.title,
                body: n.body,
            })
            .collect(),
        questions: s.questions,
    }
}

/// One line of an excerpt, cut from the diff of the pull request.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewGuideRow {
    /// Place in the hunk.
    pub id: u32,
    pub kind: DiffLineType,
    pub old_line: Option<u32>,
    pub new_line: Option<u32>,
    pub text: String,
}

fn rows(file: &DiffFile, side: &str, start: u32, end: u32) -> Vec<ReviewGuideRow> {
    let new_side = side == "new";
    for hunk in &file.hunks {
        let lines = &hunk.lines;
        let inside = |l: &fondation_protocol::DiffLine| {
            let n = if new_side { l.new_line } else { l.old_line };
            n.is_some_and(|n| (start..=end).contains(&n))
        };
        let (Some(mut first), Some(mut last)) = (
            lines.iter().position(inside),
            lines.iter().rposition(inside),
        ) else {
            continue;
        };
        let is = |i: usize, kind| lines.get(i).is_some_and(|l| l.kind == kind);
        // What was replaced comes along: deletions above the first added line, additions under
        // the last deleted one.
        if new_side && is(first, DiffLineKind::Add) {
            while first > 0 && is(first - 1, DiffLineKind::Del) {
                first -= 1;
            }
        }
        if side == "old" && is(last, DiffLineKind::Del) {
            while is(last + 1, DiffLineKind::Add) {
                last += 1;
            }
        }
        return (first..=last)
            .map(|i| ReviewGuideRow {
                id: i as u32,
                kind: match lines[i].kind {
                    DiffLineKind::Add => DiffLineType::Added,
                    DiffLineKind::Del => DiffLineType::Deleted,
                    DiffLineKind::Context => DiffLineType::Context,
                },
                old_line: lines[i].old_line,
                new_line: lines[i].new_line,
                text: lines[i].content.clone(),
            })
            .collect();
    }
    vec![]
}

/// The rows of each excerpt of a stop, in the order of `stop.excerpts`; nothing for a file that
/// is not in the diff.
#[uniffi::export]
pub fn review_guide_rows(stop: ReviewGuideStop, diff: &DiffDocument) -> Vec<Vec<ReviewGuideRow>> {
    let excerpt = |e: &ReviewGuideExcerpt| {
        diff.file(&e.path)
            .map(|f| rows(f, &e.side, e.start, e.end))
            .unwrap_or_default()
    };
    stop.excerpts.iter().map(excerpt).collect()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReviewGuideState {
    /// Nothing was read yet.
    pub pending: bool,
    pub enabled: bool,
    pub guide: Option<ReviewGuide>,
    /// An agent writes it now, or was just asked to.
    pub running: bool,
    /// Written for another head than the current one.
    pub stale: bool,
    /// Why the last run failed, for this head.
    pub failure: Option<String>,
    /// Why the last start was refused.
    pub start_error: Option<String>,
    /// Why the last read failed; the guide read before stays.
    pub error: Option<String>,
    /// The button that writes a guide works.
    pub can_write: bool,
    /// Read again after this time.
    pub refresh_after_ms: Option<u64>,
}

struct Session {
    data: Option<wire::Answer>,
    pending: bool,
    starting: bool,
    start_error: Option<String>,
    error: Option<String>,
}

/// The guide of one pull request: the app does the calls and gives the answers.
#[derive(uniffi::Object)]
pub struct ReviewGuideSession {
    path: String,
    inner: Mutex<Session>,
}

impl ReviewGuideSession {
    fn lock(&self) -> MutexGuard<'_, Session> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

fn answer(status: u16, body: &str) -> Result<wire::Answer, String> {
    if !is_ok(status) {
        return Err(body_or_http(status, body));
    }
    read(body).map_err(|e| e.to_string())
}

impl Session {
    fn running(&self) -> bool {
        let run = self.data.as_ref().and_then(|d| d.run.as_ref());
        // After a failed read the run cannot be confirmed any more.
        self.starting || (self.error.is_none() && run.is_some_and(|r| r.tag == "Running"))
    }
    fn can_write(&self) -> bool {
        self.data.as_ref().is_none_or(|d| d.enabled)
            && (self.error.is_none() || self.data.is_some())
            && !self.running()
    }
}

#[uniffi::export]
impl ReviewGuideSession {
    #[uniffi::constructor]
    pub fn new(project_id: String, number: u64) -> Self {
        Self {
            path: format!("/api/projects/{project_id}/prs/{number}/review-guide"),
            inner: Mutex::new(Session {
                data: None,
                pending: true,
                starting: false,
                start_error: None,
                error: None,
            }),
        }
    }

    pub fn read_plan(&self) -> CallPlan {
        CallPlan::get(self.path.clone()).seconds(90)
    }

    /// The answer of `read_plan`. Status 0: `body` is the text of the error.
    pub fn loaded(&self, status: u16, body: String) {
        let mut s = self.lock();
        match answer(status, &body) {
            Ok(d) => {
                s.data = Some(d);
                s.error = None;
            }
            Err(e) => s.error = Some(e),
        }
        s.pending = false;
    }

    /// Asks for a guide of the current head; none while the button does not work.
    pub fn start(&self) -> Option<CallPlan> {
        let mut s = self.lock();
        if !s.can_write() {
            return None;
        }
        s.starting = true;
        s.start_error = None;
        Some(CallPlan::new(RequestMethod::Post, self.path.clone()).seconds(90))
    }

    /// The answer of `start`.
    pub fn started(&self, status: u16, body: String) {
        let mut s = self.lock();
        match answer(status, &body) {
            Ok(d) => {
                s.data = Some(d);
                s.error = None;
            }
            // Only a refusal of the machine has a text for the user.
            Err(e) => {
                s.start_error = Some(if status == 0 || is_ok(status) {
                    "Could not start the review guide.".into()
                } else {
                    e
                })
            }
        }
        s.starting = false;
    }

    pub fn state(&self) -> ReviewGuideState {
        let s = self.lock();
        let guide = s.data.as_ref().and_then(|d| d.guide.clone());
        let head = s.data.as_ref().and_then(|d| d.current_head_sha.clone());
        let run = s.data.as_ref().and_then(|d| d.run.clone());
        ReviewGuideState {
            pending: s.pending,
            enabled: s.data.as_ref().is_none_or(|d| d.enabled),
            running: s.running(),
            stale: guide
                .as_ref()
                .zip(head.as_ref())
                .is_some_and(|(g, h)| g.head_sha != *h),
            failure: run
                .filter(|r| r.tag == "Failed" && Some(&r.head_sha) == head.as_ref())
                .and_then(|r| r.detail),
            start_error: s.start_error.clone(),
            error: s.error.clone(),
            can_write: s.can_write(),
            refresh_after_ms: s.running().then_some(5_000),
            guide: guide.map(|g| ReviewGuide {
                head_sha: g.head_sha,
                generated_at: g.generated_at,
                instance_id: g.model_selection.instance_id,
                model: g.model_selection.model,
                stops: g.stops.into_iter().map(stop).collect(),
            }),
        }
    }
}

/// `GET` and `PUT /api/review-guides/settings`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ReviewGuideSettings {
    pub enabled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub writer_model: Option<String>,
    pub instructions: String,
}

#[uniffi::export]
pub fn review_guide_settings(json: String) -> Result<ReviewGuideSettings, LogicError> {
    read(&json)
}

/// Reads the settings, or saves `settings`. Both answer the settings in use.
#[uniffi::export]
pub fn review_guide_settings_plan(settings: Option<ReviewGuideSettings>) -> CallPlan {
    const PATH: &str = "/api/review-guides/settings";
    match settings {
        None => CallPlan::get(PATH),
        Some(s) => CallPlan::new(RequestMethod::Put, PATH).body(serde_json::json!(s)),
    }
    .seconds(90)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn answer_json(run: Value, head: &str) -> String {
        let note =
            |line: u32, path: &str| json!({"path": path, "line": line, "title": "n", "body": "b"});
        json!({"enabled": true, "current_head_sha": head, "run": run, "guide": {
            "head_sha": "h1", "generated_at": "2026-12-23T00:00:00Z",
            "model_selection": {"instance_id": "claude", "model": "m"},
            "stops": [{"title": "t", "summary": "s", "attention": {"kind": "risk", "note": "x"},
                "excerpts": [{"path": "a.rs", "side": "new", "start": 2, "end": 4, "caption": "c"}],
                "files": [{"path": "a.rs", "note": null}, {"path": "b.rs"}],
                "notes": [note(3, "a.rs"), note(9, "a.rs"), note(3, "b.rs"), note(3, "a.rs")],
                "questions": ["q"]}]}})
        .to_string()
    }

    #[test]
    fn stops_have_their_files_and_letters() {
        let s = ReviewGuideSession::new("p".into(), 7);
        assert!(s.state().pending && s.state().can_write);
        s.loaded(200, answer_json(Value::Null, "h1"));
        let state = s.state();
        assert!(!state.pending && !state.stale && !state.running);
        let stop = &state.guide.unwrap().stops[0];
        assert_eq!(stop.file_paths, ["a.rs", "b.rs"]);
        assert_eq!(stop.subline, "2 files");
        assert_eq!(stop.attention.as_ref().unwrap().label, "A risk to judge");
        let letters: Vec<&str> = stop.notes.iter().map(|n| n.marker.as_str()).collect();
        assert_eq!(letters, ["A", "B", "C", "D"]);
        assert_eq!(
            stop.excerpts[0].markers,
            [ReviewGuideMarker {
                line: 3,
                markers: vec!["A".into(), "D".into()]
            }]
        );
        assert_eq!((marker(25), marker(26)), ("Z".into(), "27".into()));
    }

    #[test]
    fn it_polls_while_an_agent_writes() {
        let s = ReviewGuideSession::new("p".into(), 7);
        let plan = s.start().unwrap();
        assert_eq!(plan.path, "/api/projects/p/prs/7/review-guide");
        assert!(s.state().running && s.start().is_none());
        let running = json!({"tag": "Running", "head_sha": "h2", "started_at": "x"});
        s.started(200, answer_json(running, "h2"));
        let state = s.state();
        assert!(state.running && state.stale && !state.can_write);
        assert_eq!(state.refresh_after_ms, Some(5_000));
        // A failed read keeps the guide, but the run is not known any more.
        s.loaded(0, "offline".into());
        let state = s.state();
        assert_eq!(state.error.as_deref(), Some("offline"));
        assert!(state.guide.is_some() && !state.running && state.can_write);
        let failed = |head: &str| json!({"tag": "Failed", "head_sha": head, "detail": "no quota"});
        s.loaded(200, answer_json(failed("h2"), "h2"));
        assert_eq!(s.state().failure.as_deref(), Some("no quota"));
        s.loaded(200, answer_json(failed("h1"), "h2"));
        assert_eq!(s.state().failure, None);
    }

    #[test]
    fn a_refused_start_says_why() {
        let s = ReviewGuideSession::new("p".into(), 7);
        for (status, body, text) in [
            (409, "busy", "busy"),
            (500, "", "HTTP 500"),
            (0, "timed out", "Could not start the review guide."),
        ] {
            assert!(s.start().is_some());
            s.started(status, body.into());
            assert_eq!(s.state().start_error.as_deref(), Some(text));
        }
        // Without any answer yet and offline, nothing can be written.
        s.loaded(0, "offline".into());
        assert!(s.start().is_none());
    }

    #[test]
    fn excerpts_take_the_replaced_lines_along() {
        let line = |kind: &str, old: Option<u32>, new: Option<u32>| json!({"kind": kind, "old_line": old, "new_line": new, "content": kind});
        let lines = json!([
            line("context", Some(1), Some(1)),
            line("del", Some(2), None),
            line("del", Some(3), None),
            line("add", None, Some(2)),
            line("add", None, Some(3)),
            line("context", Some(4), Some(4)),
        ]);
        let diff = json!([{"path": "a.rs", "status": "modified", "added": 2, "removed": 2,
            "hunks": [{"header": "@@", "lines": lines}]}]);
        let file: Vec<DiffFile> = serde_json::from_value(diff.clone()).unwrap();
        let ids = |side: &str, start, end| -> Vec<u32> {
            rows(&file[0], side, start, end)
                .iter()
                .map(|r| r.id)
                .collect()
        };
        assert_eq!(ids("new", 2, 3), [1, 2, 3, 4]);
        assert_eq!(ids("new", 1, 1), [0]);
        assert_eq!(ids("new", 3, 9), [4, 5]);
        assert_eq!(ids("old", 3, 3), [2, 3, 4]);
        assert!(ids("new", 50, 60).is_empty());

        let s = ReviewGuideSession::new("p".into(), 7);
        s.loaded(200, answer_json(Value::Null, "h1"));
        let stop = s.state().guide.unwrap().stops.remove(0);
        let doc = DiffDocument::parse(diff.to_string()).unwrap();
        assert_eq!(review_guide_rows(stop, &doc)[0].len(), 5);
    }

    #[test]
    fn settings_go_back_as_they_came() {
        let json = r#"{"enabled":true,"model":null,"writer_model":"x","instructions":"i"}"#;
        let s = review_guide_settings(json.into()).unwrap();
        let plan = review_guide_settings_plan(Some(s.clone()));
        assert_eq!(plan.method, RequestMethod::Put);
        assert_eq!(review_guide_settings(plan.body.unwrap()).unwrap(), s);
    }
}
