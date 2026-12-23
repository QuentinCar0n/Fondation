//! Actions on several threads (`FondationAPI+ThreadBulk.swift`) and what they do to the thread on
//! screen.

use std::collections::HashMap;

use serde_json::Value;

use crate::logic::failures::GENERIC;
use crate::logic::ordering::NO_PROJECT_ID;
use crate::logic::swift;

/// Threads done and refusals per thread, with the text to show.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ThreadBulkResult {
    pub done: Vec<String>,
    pub failures: HashMap<String, String>,
    /// New titles, after "Regenerate titles".
    pub titles: HashMap<String, String>,
}

const OFFLINE: &str = "Check the connection and try again.";
const UNSUPPORTED: &str =
    "This environment's server does not support this action yet. Update the server to use it.";

fn failed(status: u16) -> String {
    format!("The request failed ({status}).")
}

/// The answer of `POST /api/threads/archive` or `/regenerate-titles` for the threads asked, or of
/// `/archive-settled` (no ids: a failure of the whole request is under the empty id). Status 0:
/// no answer.
#[uniffi::export]
pub fn thread_bulk_result(status: u16, body: String, thread_ids: Vec<String>) -> ThreadBulkResult {
    let answer = (status == 200).then(|| swift::json_object(&body)).flatten();
    let Some(o) = answer else {
        let text = swift::trim(&body);
        let message = match status {
            0 => OFFLINE.into(),
            404 => UNSUPPORTED.into(),
            // `archive-settled` never shows the body.
            _ if text.is_empty() || thread_ids.is_empty() => failed(status),
            _ => text.to_string(),
        };
        let ids = if thread_ids.is_empty() {
            vec![String::new()]
        } else {
            thread_ids
        };
        return ThreadBulkResult {
            failures: ids.into_iter().map(|id| (id, message.clone())).collect(),
            ..Default::default()
        };
    };
    let list = |k: &str| {
        o.get(k)
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default()
    };
    let text = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).map(String::from);
    let mut out = ThreadBulkResult::default();
    for d in list("done") {
        if let Some(id) = d.as_str() {
            out.done.push(id.into());
        } else if let Some(id) = text(&d, "thread_id") {
            if let Some(title) = text(&d, "title") {
                out.titles.insert(id.clone(), title);
            }
            out.done.push(id);
        }
    }
    for f in list("failures") {
        if let Some(id) = text(&f, "thread_id") {
            let message = text(&f, "message").unwrap_or_else(|| GENERIC.into());
            out.failures.insert(id, message);
        }
    }
    out
}

/// Why one command of a series (settle, wake, delete) was not taken; `None` when it was.
#[uniffi::export]
pub fn thread_command_refusal(status: u16, body: String) -> Option<String> {
    match status {
        200..300 => None,
        0 => Some(OFFLINE.into()),
        _ => Some(match swift::trim(&body) {
            "" => failed(status),
            t => t.into(),
        }),
    }
}

/// What the user did to threads, for the thread on screen.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ThreadAction {
    Settle,
    Unsettle,
    Delete,
    Archive,
    Unarchive,
    /// "Archive settled": `acted` holds the threads done.
    ArchiveSettled,
}

/// Whether the open thread and its page close (the app shows a new thread draft). `acted`: the
/// threads the action was asked for. `any_done`: for an archive, the machine did at least one.
#[uniffi::export]
pub fn closes_open_thread(
    action: ThreadAction,
    open_thread: Option<String>,
    acted: Vec<String>,
    any_done: bool,
) -> bool {
    if !open_thread.is_some_and(|t| acted.contains(&t)) {
        return false;
    }
    match action {
        // Swift closes these two whatever the answer.
        ThreadAction::Settle | ThreadAction::Delete => true,
        ThreadAction::Archive => any_done,
        ThreadAction::ArchiveSettled => true,
        ThreadAction::Unsettle | ThreadAction::Unarchive => false,
    }
}

/// The hidden project of a thread without a project: known already, or made by
/// `POST /api/shell/no-project` whose answer (200) is read by `no_project_id`.
#[uniffi::export]
pub fn known_no_project(project_ids: Vec<String>) -> Option<String> {
    project_ids.into_iter().find(|id| id == NO_PROJECT_ID)
}

#[uniffi::export]
pub fn no_project_id(status: u16, body: String) -> Option<String> {
    let o = (status == 200).then(|| swift::json_object(&body))??;
    swift::str_of(&o, "project_id").map(Into::into)
}

/// The command that snoozes a thread until a time (Unix ms), or wakes it.
#[uniffi::export]
pub fn snooze_thread_command(thread_id: String, until_ms: Option<i64>) -> String {
    serde_json::json!({
        "type": "snooze_thread",
        "thread_id": thread_id,
        "snoozed_until_ms": until_ms,
    })
    .to_string()
}

/// What `POST /api/threads/{id}/checkpoints/{checkpoint}/revert` did.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum RevertOutcome {
    /// Drop the items from this ordinal at once, then load the thread with its diff.
    Reverted { truncated_from: Option<u64> },
    /// A daemon without the route: send the `rollback_checkpoint` command.
    UseCommand,
    /// The files were not restored: "Couldn't restore the checkpoint" and this text.
    Failed { message: String },
}

#[uniffi::export]
pub fn revert_outcome(status: u16, body: String) -> RevertOutcome {
    match status {
        404 if body.is_empty() => RevertOutcome::UseCommand,
        200..300 => RevertOutcome::Reverted {
            truncated_from: swift::json_object(&body)
                .and_then(|o| o.get("truncated_from")?.as_u64()),
        },
        _ => RevertOutcome::Failed {
            message: crate::logic::failures::action_failure_text(status, body),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ids(l: &[&str]) -> Vec<String> {
        l.iter().map(|s| s.to_string()).collect()
    }

    /// Written from `bulkPost` and `bulkPostArchive`.
    #[test]
    fn bulk_answers_say_what_happened_per_thread() {
        let r = thread_bulk_result(
            200,
            r#"{"done":["a",{"thread_id":"b","title":"New"}],"failures":[{"thread_id":"c","message":"Working"},{"thread_id":"d"}]}"#.into(),
            ids(&["a", "b", "c", "d"]),
        );
        assert_eq!(r.done, ["a", "b"]);
        assert_eq!(r.titles["b"], "New");
        assert_eq!(
            (r.failures["c"].as_str(), r.failures["d"].as_str()),
            ("Working", GENERIC)
        );

        let fail = |status, body: &str, asked: &[&str]| {
            thread_bulk_result(status, body.into(), ids(asked)).failures
        };
        assert_eq!(fail(0, "", &["a", "b"])["b"], OFFLINE);
        assert_eq!(fail(404, "x", &["a"])["a"], UNSUPPORTED);
        assert_eq!(fail(409, " Busy ", &["a"])["a"], "Busy");
        assert_eq!(fail(500, "", &["a"])["a"], "The request failed (500).");
        assert_eq!(fail(500, "trace", &[])[""], "The request failed (500).");
    }

    #[test]
    fn a_refused_command_has_a_text() {
        assert_eq!(thread_command_refusal(204, String::new()), None);
        assert_eq!(
            thread_command_refusal(0, String::new()).as_deref(),
            Some(OFFLINE)
        );
        assert_eq!(
            thread_command_refusal(409, "Busy\n".into()).as_deref(),
            Some("Busy")
        );
    }

    /// Written from `settleThread`, `deleteThread` and `archiveThreads`.
    #[test]
    fn the_open_thread_closes_with_it() {
        let c = |a, acted: &[&str], done| closes_open_thread(a, Some("t".into()), ids(acted), done);
        assert!(c(ThreadAction::Settle, &["t"], false));
        assert!(!c(ThreadAction::Unsettle, &["t"], true));
        assert!(!c(ThreadAction::Delete, &["other"], true));
        assert!(c(ThreadAction::Archive, &["x", "t"], true));
        assert!(!c(ThreadAction::Archive, &["t"], false));
        assert!(!closes_open_thread(
            ThreadAction::Settle,
            None,
            ids(&["t"]),
            true
        ));
    }

    #[test]
    fn small_answers() {
        assert_eq!(
            known_no_project(ids(&["p", NO_PROJECT_ID])).as_deref(),
            Some(NO_PROJECT_ID)
        );
        assert_eq!(
            no_project_id(200, r#"{"project_id":"x"}"#.into()).as_deref(),
            Some("x")
        );
        assert_eq!(no_project_id(500, r#"{"project_id":"x"}"#.into()), None);
        assert!(snooze_thread_command("t".into(), None).contains(r#""snoozed_until_ms":null"#));
        assert_eq!(
            revert_outcome(404, String::new()),
            RevertOutcome::UseCommand
        );
        assert_eq!(
            revert_outcome(200, r#"{"truncated_from":3}"#.into()),
            RevertOutcome::Reverted {
                truncated_from: Some(3)
            }
        );
        assert_eq!(
            revert_outcome(404, "Unknown checkpoint".into()),
            RevertOutcome::Failed {
                message: "Unknown checkpoint".into()
            }
        );
    }
}
