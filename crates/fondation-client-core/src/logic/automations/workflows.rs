//! The page Workflows of the Labs (`ActivityPages.swift`, `WorkflowLinks.swift`): the runs, the
//! questions they ask, the files that define them. Engine: `workflows_labs.rs` of fondation-remote.

use std::collections::BTreeSet;

use serde_json::Value;

use crate::logic::fields::Fields;
use crate::logic::plan::counted;
use crate::logic::swift;
use crate::logic::text::format::relative_age;

/// What a new file starts with.
const TEMPLATE: &str = "{\n  \"name\": \"New workflow\",\n  \"steps\": [\n    { \"kind\": \"note\", \"text\": \"Hello\" }\n  ]\n}\n";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowFile {
    pub file: String,
    pub path: String,
    pub content: String,
    /// Why it does not load.
    pub error: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowFiles {
    pub dir: String,
    pub files: Vec<WorkflowFile>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowEvent {
    pub at_ms: i64,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowQuestion {
    pub step: i64,
    pub title: String,
    pub kind: String,
    pub choices: Vec<String>,
    pub answer: Option<String>,
    pub skipped: bool,
    /// Another client or the engine took it back.
    pub withdrawn: bool,
    /// The thread of the agent that asks.
    pub thread_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowBeat {
    pub name: String,
    pub status: String,
    pub step: i64,
    pub attempts: i64,
    pub thread_id: Option<String>,
}

/// The issue or the pull request a run is about.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowSubject {
    pub is_pull_request: bool,
    pub number: u64,
    /// "Pull request #12 Fix the build".
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowRun {
    pub id: String,
    pub workflow: String,
    pub file: String,
    pub status: String,
    /// "Needs you", "Paused".
    pub status_label: String,
    pub started_ms: i64,
    pub updated_ms: i64,
    pub transcript: Vec<WorkflowEvent>,
    pub questions: Vec<WorkflowQuestion>,
    /// The question that waits.
    pub open_question: Option<WorkflowQuestion>,
    pub beats: Vec<WorkflowBeat>,
    pub step: i64,
    pub detail: Option<String>,
    /// Its version of the workflow is not registered any more.
    pub unregistered: bool,
    pub resumes_at_ms: Option<i64>,
    pub subject: Option<WorkflowSubject>,
    pub can_stop: bool,
    pub can_resume: bool,
    /// A paused run is not over: it can still be cancelled.
    pub can_cancel: bool,
}

fn status_label(status: &str) -> &'static str {
    match status {
        "waiting" => "Needs you",
        "running" => "Running",
        "stopped" => "Stopped",
        "cancelled" => "Cancelled",
        "completed" => "Completed",
        "failed" => "Paused",
        _ => "Failure",
    }
}

fn question(f: Fields) -> Option<WorkflowQuestion> {
    Some(WorkflowQuestion {
        step: f.int("step")?,
        title: f.text("title")?,
        kind: f.text("kind")?,
        choices: f.texts("choices")?,
        answer: f.text("answer"),
        skipped: f.flag("skipped")?,
        withdrawn: f.text("withdrawn_by").is_some(),
        thread_id: f.text("thread_id"),
    })
}

fn beat(f: Fields) -> Option<WorkflowBeat> {
    Some(WorkflowBeat {
        name: f.text("name")?,
        status: f.text("status")?,
        step: f.int("step")?,
        attempts: f.int("attempts").unwrap_or(0),
        thread_id: f.text("thread_id"),
    })
}

fn event(f: Fields) -> Option<WorkflowEvent> {
    Some(WorkflowEvent {
        at_ms: f.int("at_ms")?,
        text: f.text("text")?,
    })
}

fn subject(f: Fields) -> Option<WorkflowSubject> {
    let is_pull_request = f.text("kind")? == "pull_request";
    let number = f.int("number")?.try_into().ok()?;
    let noun = if is_pull_request {
        "Pull request"
    } else {
        "Issue"
    };
    let title = f.text("title").filter(|t| !t.is_empty());
    let title = title.map(|t| format!(" {t}")).unwrap_or_default();
    Some(WorkflowSubject {
        is_pull_request,
        number,
        label: format!("{noun} #{number}{title}"),
    })
}

fn run(f: Fields) -> Option<WorkflowRun> {
    let status = f.text("status")?;
    let step = f.int("step")?;
    let questions = f.list("questions", question)?;
    let open = questions
        .iter()
        .find(|q| q.step == step && q.answer.is_none() && !q.skipped && !q.withdrawn);
    Some(WorkflowRun {
        id: f.text("id")?,
        workflow: f.text("workflow")?,
        file: f.text("file")?,
        status_label: status_label(&status).into(),
        started_ms: f.int("started_ms")?,
        updated_ms: f.int("updated_ms")?,
        transcript: f.list("transcript", event)?,
        open_question: open.filter(|_| status == "waiting").cloned(),
        questions,
        beats: f.list("beats", beat).unwrap_or_default(),
        step,
        detail: f.text("detail").filter(|d| !d.is_empty()),
        unregistered: f.flag("unregistered") == Some(true),
        resumes_at_ms: f.int("resumes_at_ms"),
        subject: f.object("subject").and_then(subject),
        can_stop: matches!(status.as_str(), "running" | "waiting"),
        can_resume: status == "stopped",
        can_cancel: !matches!(status.as_str(), "cancelled" | "completed"),
        status,
    })
}

/// `GET /api/labs/workflows/runs`. `None`: not a list, keep what is shown.
#[uniffi::export]
pub fn workflow_runs(json: String) -> Option<Vec<WorkflowRun>> {
    let v: Value = serde_json::from_str(&json).ok()?;
    v.as_array()?.iter().map(|v| run(Fields::of(v)?)).collect()
}

/// `GET /api/labs/workflows/definitions`.
#[uniffi::export]
pub fn workflow_files(json: String) -> Option<WorkflowFiles> {
    let o = swift::json_object(&json)?;
    Some(WorkflowFiles {
        dir: Fields(&o).text("dir")?,
        files: Fields(&o).list("files", |f| {
            Some(WorkflowFile {
                file: f.text("file")?,
                path: f.text("path")?,
                content: f.text("content")?,
                error: f.text("error"),
            })
        })?,
    })
}

/// The bar of filters. An empty text lets everything through.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowFilter {
    pub text: String,
    pub workflow: String,
    /// Kind of question.
    pub kind: String,
    pub hide_skipped: bool,
    /// "Needs you".
    pub waiting_only: bool,
    pub oldest_first: bool,
}

fn has(text: &str, words: &str) -> bool {
    words.is_empty() || text.to_lowercase().contains(&words.to_lowercase())
}

fn ordered(mut runs: Vec<WorkflowRun>, f: &WorkflowFilter) -> Vec<WorkflowRun> {
    runs.retain(|r| f.workflow.is_empty() || r.workflow == f.workflow);
    runs.sort_by_key(|r| {
        if f.oldest_first {
            r.started_ms
        } else {
            -r.started_ms
        }
    });
    runs
}

/// The cards of "Runs".
#[uniffi::export]
pub fn workflow_run_list(runs: Vec<WorkflowRun>, filter: WorkflowFilter) -> Vec<WorkflowRun> {
    let mut out = ordered(runs, &filter);
    out.retain(|r| {
        (!filter.waiting_only || r.status == "waiting")
            && (has(&r.workflow, &filter.text) || has(&r.status, &filter.text))
    });
    out
}

/// "All workflows" and "All kinds": what the menus list.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowMenus {
    pub workflows: Vec<String>,
    pub kinds: Vec<String>,
}

#[uniffi::export]
pub fn workflow_menus(runs: Vec<WorkflowRun>) -> WorkflowMenus {
    let kinds = runs.iter().flat_map(|r| &r.questions).map(|q| &q.kind);
    let sorted = |set: BTreeSet<&String>| set.into_iter().cloned().collect();
    WorkflowMenus {
        workflows: sorted(runs.iter().map(|r| &r.workflow).collect()),
        kinds: sorted(kinds.collect()),
    }
}

/// A question that waits, with its run.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowWaiting {
    pub run: WorkflowRun,
    pub question: WorkflowQuestion,
    /// "<run>#<step>".
    pub key: String,
    /// "Open linked item".
    pub has_linked_item: bool,
    /// Over the linked item: the title of the question, unless it is the name of the workflow.
    pub linked_title: String,
}

/// A question that is over.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowAnswered {
    pub title: String,
    /// "Answered Yes", "Closed elsewhere".
    pub state: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowQuestions {
    pub waiting: Vec<WorkflowWaiting>,
    pub answered: Vec<WorkflowAnswered>,
    /// In place of the questions that wait.
    pub empty: Option<String>,
}

fn waiting(r: &WorkflowRun, q: &WorkflowQuestion) -> WorkflowWaiting {
    let same = swift::trim_spaces(&q.title) == swift::trim_spaces(&r.workflow);
    let title = if same { &r.workflow } else { &q.title };
    WorkflowWaiting {
        key: format!("{}#{}", r.id, q.step),
        has_linked_item: q.thread_id.is_some() || r.subject.is_some(),
        linked_title: format!("{} · {title}", q.kind),
        question: q.clone(),
        run: r.clone(),
    }
}

fn answered(r: &WorkflowRun, q: &WorkflowQuestion) -> WorkflowAnswered {
    WorkflowAnswered {
        title: q.title.clone(),
        state: match &q.answer {
            _ if q.skipped => "Skipped".into(),
            Some(choice) => format!("Answered {choice}"),
            None if q.withdrawn => "Closed elsewhere".into(),
            None => format!("Not answered: {}", r.status_label),
        },
    }
}

/// The view "Questions".
#[uniffi::export]
pub fn workflow_questions(runs: Vec<WorkflowRun>, filter: WorkflowFilter) -> WorkflowQuestions {
    let (mut open, mut over) = (vec![], vec![]);
    for r in ordered(runs, &filter) {
        let shown = r.questions.iter().filter(|q| {
            (filter.kind.is_empty() || q.kind == filter.kind)
                && !(filter.hide_skipped && q.skipped)
                && has(&q.title, &filter.text)
        });
        for q in shown {
            if r.open_question.as_ref() == Some(q) {
                open.push(waiting(&r, q));
            } else {
                over.push(answered(&r, q));
            }
        }
    }
    let empty = if over.is_empty() && !filter.text.is_empty() {
        "No question matches the filter."
    } else {
        "Nothing waits on you."
    };
    WorkflowQuestions {
        empty: open.is_empty().then(|| empty.into()),
        waiting: open,
        answered: over,
    }
}

/// The card "Why it paused" of a run that failed.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct WorkflowPause {
    /// "Paused at Tests".
    pub title: String,
    /// "2nd try · 5m · tries again by itself in 4m". Written again each second.
    pub line: String,
    /// What finished before is kept.
    pub keeps: bool,
    pub can_resume: bool,
}

fn ordinal_try(n: i64) -> String {
    let suffix = match (n % 100, n % 10) {
        (11..=13, _) => "th",
        (_, 1) => "st",
        (_, 2) => "nd",
        (_, 3) => "rd",
        _ => "th",
    };
    format!("{n}{suffix} try")
}

/// "4m", "1h 20m", "2d 3h". Less than a minute counts for one.
fn countdown(ms: i64) -> String {
    let minutes = ms.max(0) / 60_000;
    match (minutes / 1440, minutes / 60 % 24, minutes % 60) {
        (0, 0, m) => format!("{}m", m.max(i64::from(ms > 0))),
        (0, h, m) => format!("{h}h {m}m"),
        (d, h, _) => format!("{d}d {h}h"),
    }
}

/// `None`: the run is not paused.
#[uniffi::export]
pub fn workflow_pause(run: WorkflowRun, now_ms: i64) -> Option<WorkflowPause> {
    if run.status != "failed" {
        return None;
    }
    let mut beats = run.beats.iter();
    let failed = beats.rfind(|b| b.step == run.step && b.status == "failed");
    let when = match run.resumes_at_ms {
        _ if run.unregistered => {
            "cannot go on until its workflow version is registered again".into()
        }
        None => "waits for you to resume it".into(),
        Some(at) if at > now_ms => format!("tries again by itself in {}", countdown(at - now_ms)),
        Some(_) => "about to try again by itself".into(),
    };
    let tries = failed.map(|b| b.attempts).filter(|n| *n > 0);
    let tries = tries.map(|n| ordinal_try(n) + " · ").unwrap_or_default();
    Some(WorkflowPause {
        title: failed.map_or("Paused".into(), |b| format!("Paused at {}", b.name)),
        line: format!("{tries}{} · {when}", relative_age(run.updated_ms, now_ms)),
        keeps: run.beats.iter().any(|b| b.status == "done"),
        can_resume: !run.unregistered,
    })
}

/// The run that started a thread, or asked through it: the chip "Workflow run".
#[uniffi::export]
pub fn workflow_run_of_thread(runs: Vec<WorkflowRun>, thread_id: String) -> Option<String> {
    let is = |id: &Option<String>| id.as_ref() == Some(&thread_id);
    let found = runs.into_iter().find(|r| {
        r.beats.iter().any(|b| is(&b.thread_id)) || r.questions.iter().any(|q| is(&q.thread_id))
    });
    found.map(|r| r.id)
}

/// "New file".
#[uniffi::export]
pub fn workflow_template() -> String {
    TEMPLATE.into()
}

/// Under the name of a file: "Has not run yet.", "2 runs".
#[uniffi::export]
pub fn workflow_runs_text(runs: Vec<WorkflowRun>, file: String) -> String {
    match runs.iter().filter(|r| r.file == file).count() {
        0 => "Has not run yet.".into(),
        n => counted(n, "run", "runs"),
    }
}

/// The draft is not what the machine has. `file`: the one that is open, none for a new one.
#[uniffi::export]
pub fn workflow_draft_changed(file: Option<WorkflowFile>, name: String, draft: String) -> bool {
    match file {
        Some(f) => draft != f.content,
        None => !swift::trim_spaces(&name).is_empty() && !draft.is_empty(),
    }
}

/// The name under which the machine keeps a file.
#[uniffi::export]
pub fn workflow_file_name(typed: String) -> String {
    let name = swift::trim_spaces(&typed);
    if name.ends_with(".json") {
        name.into()
    } else {
        format!("{name}.json")
    }
}

/// Written from `ActivityPages.swift`: it has no Swift tests.
#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    fn runs(list: Value) -> Vec<WorkflowRun> {
        workflow_runs(list.to_string()).unwrap()
    }

    fn one(changes: Value) -> Value {
        let mut r = json!({"id": "r1", "workflow": "Release", "file": "release.json",
            "status": "waiting", "step": 1, "started_ms": 10, "updated_ms": 0, "transcript": [],
            "questions": [
                {"step": 0, "title": "Tag it?", "kind": "approval", "choices": ["Yes"],
                 "answer": "Yes", "skipped": false},
                {"step": 1, "title": "Publish?", "kind": "choice", "choices": ["Yes", "No"],
                 "answer": null, "skipped": false, "thread_id": "thr"}]});
        for (k, v) in changes.as_object().unwrap() {
            r[k] = v.clone();
        }
        r
    }

    #[test]
    fn a_question_waits_only_while_its_run_does() {
        let stopped = one(json!({"id": "r2", "status": "stopped", "started_ms": 20}));
        let all = runs(json!([one(json!({})), stopped]));
        assert_eq!(all[0].status_label, "Needs you");
        let q = workflow_questions(all.clone(), WorkflowFilter::default());
        assert_eq!(q.waiting.len(), 1);
        let first = &q.waiting[0];
        assert_eq!(
            (&*first.key, &*first.linked_title),
            ("r1#1", "choice · Publish?")
        );
        assert!(first.has_linked_item && q.empty.is_none());
        let states: Vec<_> = q.answered.iter().map(|a| a.state.as_str()).collect();
        assert_eq!(
            states,
            ["Answered Yes", "Not answered: Stopped", "Answered Yes"]
        );
        let empty = |text: &str, kind: &str| {
            let filter = WorkflowFilter {
                text: text.into(),
                kind: kind.into(),
                ..Default::default()
            };
            workflow_questions(all.clone(), filter).empty.unwrap()
        };
        assert_eq!(empty("zz", ""), "No question matches the filter.");
        assert_eq!(empty("", "approval"), "Nothing waits on you.");
        let of = |id: &str| workflow_run_of_thread(all.clone(), id.into());
        assert_eq!(
            (of("thr").as_deref(), of("x").as_deref()),
            (Some("r1"), None)
        );
        assert_eq!(workflow_menus(all.clone()).kinds, ["approval", "choice"]);
        assert_eq!(workflow_runs_text(all, "release.json".into()), "2 runs");
    }

    #[test]
    fn runs_are_filtered_and_ordered() {
        let done = one(json!({"id": "r2", "status": "completed", "started_ms": 20}));
        let all = runs(json!([one(json!({})), done]));
        let ids = |change: &dyn Fn(&mut WorkflowFilter)| -> Vec<String> {
            let mut f = WorkflowFilter::default();
            change(&mut f);
            let list = workflow_run_list(all.clone(), f).into_iter();
            list.map(|r| r.id).collect()
        };
        assert_eq!(ids(&|_| ()), ["r2", "r1"]);
        let old = ids(&|f| (f.oldest_first, f.text) = (true, "rel".into()));
        assert_eq!(old, ["r1", "r2"]);
        assert_eq!(ids(&|f| f.text = "COMPLETED".into()), ["r2"]);
        assert_eq!(ids(&|f| f.waiting_only = true), ["r1"]);
        assert!(ids(&|f| f.workflow = "Other".into()).is_empty());
    }

    #[test]
    fn a_pause_says_when_it_goes_on() {
        let now = 100 * 86_400_000;
        let pause = |changes: Value| {
            let mut c = json!({"status": "failed", "updated_ms": now - 300_000, "beats": [
                {"name": "Build", "status": "done", "step": 0},
                {"name": "Tests", "status": "failed", "step": 1, "attempts": 2}]});
            for (k, v) in changes.as_object().unwrap() {
                c[k] = v.clone();
            }
            workflow_pause(runs(json!([one(c)])).remove(0), now).unwrap()
        };
        let p = pause(json!({}));
        assert_eq!((&*p.title, p.keeps), ("Paused at Tests", true));
        assert_eq!(p.line, "2nd try · 5m · waits for you to resume it");
        let at = |ms: i64| pause(json!({"resumes_at_ms": now + ms})).line;
        assert!(at(30_000).ends_with("in 1m"));
        assert!(at(4_800_000).ends_with("in 1h 20m"));
        assert!(at(183_600_000).ends_with("in 2d 3h"));
        assert!(at(0).ends_with("about to try again by itself"));
        let p = pause(json!({"unregistered": true, "beats": []}));
        assert_eq!((&*p.title, p.can_resume), ("Paused", false));
        assert!(p.line.starts_with("5m · cannot go on"));
        for (n, text) in [
            (1, "1st"),
            (3, "3rd"),
            (4, "4th"),
            (11, "11th"),
            (13, "13th"),
            (21, "21st"),
        ] {
            assert_eq!(ordinal_try(n), format!("{text} try"));
        }
        assert_eq!(
            workflow_pause(runs(json!([one(json!({}))])).remove(0), 0),
            None
        );
    }

    #[test]
    fn a_draft_is_lost_only_when_it_changed() {
        let file = WorkflowFile {
            file: "a.json".into(),
            path: String::new(),
            content: "x".into(),
            error: None,
        };
        let changed = |f: Option<WorkflowFile>, name: &str| {
            workflow_draft_changed(f, name.into(), "x".into())
        };
        assert!(!changed(Some(file), "b"));
        assert!(!changed(None, " "));
        assert!(changed(None, "b"));
        assert_eq!(workflow_file_name(" a ".into()), "a.json");
        assert!(serde_json::from_str::<Value>(&workflow_template()).is_ok());
    }
}
