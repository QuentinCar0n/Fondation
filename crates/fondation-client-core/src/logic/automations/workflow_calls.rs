//! The routes of the workflows and what the page says after each (`WorkflowsClient`).

use serde_json::{Value, json};

use crate::logic::plan::{CallPlan, is_ok, segment};
use crate::logic::swift;
use crate::request::RequestMethod;

const ROOT: &str = "/api/labs/workflows";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum WorkflowCall {
    Files,
    Runs,
    Save {
        file: String,
        content: String,
    },
    Delete {
        file: String,
    },
    Start {
        file: String,
    },
    Stop {
        run: String,
    },
    Resume {
        run: String,
    },
    Cancel {
        run: String,
    },
    Skip {
        run: String,
    },
    Answer {
        run: String,
        choice: String,
        reason: Option<String>,
    },
}

#[uniffi::export]
pub fn workflow_plan(call: WorkflowCall) -> CallPlan {
    let definition = |file: &str| format!("{ROOT}/definitions/{}", segment(file));
    let act = |run: &str, what: &str, body: Value| {
        CallPlan::post(format!("{ROOT}/runs/{}/{what}", segment(run)), body)
    };
    match call {
        WorkflowCall::Files => CallPlan::get(format!("{ROOT}/definitions")),
        WorkflowCall::Runs => CallPlan::get(format!("{ROOT}/runs")),
        WorkflowCall::Save { file, content } => {
            let body = json!({ "content": content });
            CallPlan::new(RequestMethod::Put, definition(&file)).body(body)
        }
        WorkflowCall::Delete { file } => CallPlan::new(RequestMethod::Delete, definition(&file)),
        WorkflowCall::Start { file } => {
            CallPlan::post(format!("{ROOT}/runs"), json!({ "file": file }))
        }
        WorkflowCall::Stop { run } => act(&run, "stop", json!({})),
        WorkflowCall::Resume { run } => act(&run, "resume", json!({})),
        WorkflowCall::Cancel { run } => act(&run, "cancel", json!({})),
        WorkflowCall::Skip { run } => act(&run, "skip", json!({})),
        WorkflowCall::Answer {
            run,
            choice,
            reason,
        } => {
            let mut body = json!({ "choice": choice });
            if let Some(r) = reason {
                body["reason"] = json!(r);
            }
            act(&run, "answer", body)
        }
    }
}

/// What the page says after a call; none: nothing.
#[uniffi::export]
pub fn workflow_call_text(call: WorkflowCall, status: u16, body: String) -> Option<String> {
    Some(match (call, status) {
        (WorkflowCall::Files | WorkflowCall::Runs, _) => return None,
        (WorkflowCall::Save { .. }, 0) => "Could not save".into(),
        (WorkflowCall::Save { .. }, 200) => {
            let o = swift::json_object(&body);
            let said = o.and_then(|o| swift::str_of(&o, "status").map(str::to_string));
            said.unwrap_or("Saved".into())
        }
        (WorkflowCall::Save { .. }, _) => {
            format!("Not saved. Nothing changed on the server. {body}")
        }
        (WorkflowCall::Delete { .. }, s) if is_ok(s) => "Deleted".into(),
        (WorkflowCall::Delete { .. }, _) => "Not deleted. Nothing changed on the server.".into(),
        (WorkflowCall::Start { .. }, 0) => "Could not start".into(),
        (WorkflowCall::Start { .. }, 200) => "Started".into(),
        (_, 0) => "Could not reach the server".into(),
        (_, 200) => return None,
        _ => body,
    })
}

/// Written from `ActivityPages.swift`: it has no Swift tests.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn calls_and_what_they_say() {
        let save = WorkflowCall::Save {
            file: "a b".into(),
            content: "x".into(),
        };
        let path = workflow_plan(save.clone()).path;
        assert_eq!(path, "/api/labs/workflows/definitions/a%20b");
        let say = |c: &WorkflowCall, s, b: &str| workflow_call_text(c.clone(), s, b.into());
        assert_eq!(say(&save, 0, "").as_deref(), Some("Could not save"));
        assert_eq!(
            say(&save, 400, "no name").as_deref(),
            Some("Not saved. Nothing changed on the server. no name")
        );
        assert_eq!(say(&save, 200, "{}").as_deref(), Some("Saved"));
        let stop = WorkflowCall::Stop { run: "r".into() };
        assert_eq!(workflow_plan(stop.clone()).body.as_deref(), Some("{}"));
        assert_eq!(say(&stop, 200, "{}"), None);
        let lost = say(&stop, 0, "");
        assert_eq!(lost.as_deref(), Some("Could not reach the server"));
        let delete = WorkflowCall::Delete { file: "a".into() };
        assert_eq!(say(&delete, 204, "").as_deref(), Some("Deleted"));
        let answer = WorkflowCall::Answer {
            run: "r".into(),
            choice: "Yes".into(),
            reason: None,
        };
        assert_eq!(
            workflow_plan(answer).body.as_deref(),
            Some(r#"{"choice":"Yes"}"#)
        );
    }
}
