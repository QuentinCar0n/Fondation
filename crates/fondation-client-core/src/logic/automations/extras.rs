//! What the pages of the desktop write beside the numbers: the projects of an automation, the date of
//! a night, the templates before the machine answers, the nights already announced
//! (`AutomationPage.swift`, `AutomationsSample.swift`, `AutomationDigestNotifier`).

use serde_json::{Value, json};

use super::model::*;
use crate::logic::clock::LocalClock;
use crate::logic::state::{DeviceState, StateError};

const ANNOUNCED: &str = "automations.notifiedRuns";
const ANNOUNCED_KEPT: usize = 200;

/// "All projects", "alpha, beta", "alpha +2".
#[uniffi::export]
pub fn automation_projects_text(detail: AutomationDetail) -> String {
    let line = detail.automation.scope_line;
    let AutomationScope::Projects { project_ids } = &detail.automation.scope else {
        return line;
    };
    let name = |id: &String| {
        let found = detail.projects.iter().find(|p| p.id == *id);
        found.map(|p| p.name.as_str())
    };
    let names: Vec<_> = project_ids.iter().filter_map(name).collect();
    match names.as_slice() {
        [] => line,
        [_] | [_, _] => names.join(", "),
        [first, rest @ ..] => format!("{first} +{}", rest.len()),
    }
}

/// "Thu 24 Dec · 01:00 · Run now".
#[uniffi::export]
pub fn automation_night_text(run: AutomationRun, clock: LocalClock) -> String {
    let clock = LocalClock {
        hour24: true,
        ..clock
    };
    let at = run.started_at;
    let date = clock.month_day(at);
    let (month, day) = date.split_once(' ').unwrap_or((&date, ""));
    let by_hand = if run.manual { " · Run now" } else { "" };
    let (weekday, time) = (clock.weekday(at), clock.time(at));
    format!("{weekday} {day} {month} · {time}{by_hand}")
}

/// The nights that ended with something to look at, each once.
#[uniffi::export]
pub fn automation_digests_to_announce(
    state: &DeviceState,
    automations: Vec<Automation>,
) -> Result<Vec<AutomationDigest>, StateError> {
    let known = match state.pref(ANNOUNCED) {
        Some(Value::Array(list)) => list,
        _ => vec![],
    };
    let known = known.iter().filter_map(|v| v.as_str().map(Into::into));
    let mut done: Vec<String> = known.collect();
    let mut out = vec![];
    for digest in automations.into_iter().filter_map(|a| a.unseen_digest) {
        if !done.contains(&digest.run_id) {
            done.push(digest.run_id.clone());
            out.push(digest);
        }
    }
    if !out.is_empty() {
        let old = done.len().saturating_sub(ANNOUNCED_KEPT);
        state.set_pref(ANNOUNCED, json!(done[old..]))?;
    }
    Ok(out)
}

/// The gallery until the machine gives its own. Only the first can be created.
#[uniffi::export]
pub fn automation_usual_templates() -> Vec<AutomationTemplate> {
    let list = [
        (
            "nightly_issue_fixer",
            "Nightly issue fixer",
            "Tagged GitHub issues fixed one by one at night, draft PR + PDF report each.",
            "GitHub · schedule · PDF",
            "🌙",
            ["#1e3a8a", "#7c3aed"],
        ),
        (
            "ci_failure_triage",
            "CI failure triage",
            "When CI goes red, find the cause, propose a fix, post a short report on the PR.",
            "GitHub webhook · PR comment",
            "⚠︎",
            ["#7c2d12", "#9a3412"],
        ),
        (
            "morning_pr_digest",
            "Morning PR digest",
            "Every morning: open PRs, reviews waiting on you, stale branches.",
            "Schedule · Today / iMessage",
            "☀︎",
            ["#064e3b", "#065f46"],
        ),
        (
            "weekly_deps_update",
            "Weekly deps update",
            "Bump dependencies, run tests, open one PR with a changelog.",
            "Weekly · PR",
            "⟳",
            ["#3f3f46", "#52525b"],
        ),
        (
            "release_notes",
            "Release notes",
            "On a tag, write notes from merged PRs with screenshots.",
            "Git tag · PDF / Markdown",
            "◎",
            ["#831843", "#9d174d"],
        ),
        (
            "blank",
            "Blank automation",
            "Trigger → steps → output, built with the same blocks.",
            "Custom",
            "＋",
            ["#27272a", "#3f3f46"],
        ),
    ];
    let made = list.into_iter().map(
        |(id, name, summary, meta, glyph, tint)| AutomationTemplate {
            id: id.into(),
            name: name.into(),
            summary: summary.into(),
            meta: meta.into(),
            glyph: glyph.into(),
            tint: tint.map(Into::into).into(),
            available: id == "nightly_issue_fixer",
        },
    );
    made.collect()
}
