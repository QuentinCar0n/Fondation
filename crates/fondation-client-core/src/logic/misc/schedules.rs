//! Scheduled tasks: a new one, and what the app says when a call fails
//! (`FondationAPI+ScheduleReporting.swift`, `addScheduledTask`).

use std::sync::Arc;

use serde_json::{Map, Value, json};

use crate::client::FondationClient;
use crate::logic::calls::{Answer, DaemonCalls};
use crate::logic::drivers::job;
use crate::logic::{percent, plan, swift};

const TIMEOUT_MS: u64 = 15_000;

/// The error of a call, or none.
fn failure(a: &Answer) -> Option<String> {
    match a.status {
        0 => Some("Check the connection and try again.".into()),
        _ if a.ok() => None,
        code => Some(plan::refusal(
            &a.body,
            &format!("The request failed ({code})."),
        )),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ScheduleCall {
    Run,
    Update,
    Delete,
}

/// Title of the alert when a call failed.
#[uniffi::export]
pub fn schedule_failure_title(call: ScheduleCall) -> String {
    match call {
        ScheduleCall::Run => "Could not run task",
        ScheduleCall::Update => "Could not update task",
        ScheduleCall::Delete => "Could not delete task",
    }
    .into()
}

/// The JSON of a task made here. `provider_instance_id`: the default one of the machine settings.
#[uniffi::export]
pub fn new_schedule_json(
    project_id: String,
    title: String,
    prompt: String,
    interval_secs: u64,
    provider_instance_id: Option<String>,
) -> String {
    let id = |n: usize| uuid::Uuid::new_v4().to_string()[..n].to_string();
    json!({"id": format!("sch_{}", id(8)), "project_id": project_id, "title": title,
        "prompt": prompt, "runtime_mode": "auto", "interval_secs": interval_secs,
        "provider_instance_id": provider_instance_id.unwrap_or("claude-default".into()),
        "enabled": true, "webhook_token": format!("whk_{}", id(12)), "run_count": 0})
    .to_string()
}

/// `schedule.<id>.last_error` of the machine values: none after a run that worked.
fn last_error(a: &Answer) -> Option<String> {
    if !a.ok() {
        return None;
    }
    let text = match serde_json::from_str(&a.body).ok()? {
        Value::String(s) => s,
        Value::Object(o) => swift::str_of(&o, "value")?.to_string(),
        _ => return None,
    };
    (!text.is_empty()).then_some(text)
}

/// What the alert says of a call of the app on a task; none when it worked. Status 0: no answer.
#[uniffi::export]
pub fn schedule_failure_text(status: u16, body: String) -> Option<String> {
    failure(&Answer { status, body })
}

/// The error of the last run, from the answer of `/api/kv/schedule.<id>.last_error`.
#[uniffi::export]
pub fn schedule_last_error_text(status: u16, body: String) -> Option<String> {
    last_error(&Answer { status, body })
}

async fn send(
    client: &Arc<FondationClient>,
    method: &'static str,
    path: String,
    body: Option<String>,
) -> Option<String> {
    let answer = job(client, |c| async move {
        c.call(method, path, body, TIMEOUT_MS).await
    });
    failure(&answer.await.unwrap_or_default())
}

fn path(id: &str, tail: &str) -> String {
    format!("/api/schedules/{}{tail}", percent::encode(id, "-._~"))
}

/// Each gives the error to show, or none. Read the shell and the list again after them.
#[uniffi::export]
impl FondationClient {
    pub async fn run_schedule(self: Arc<Self>, id: String) -> Option<String> {
        send(&self, "POST", path(&id, "/run"), Some("{}".into())).await
    }

    /// Makes or replaces a task. `task_json`: as `GET /api/schedules` gives it, or
    /// `new_schedule_json`. `enabled`: turns it on or off at the same time.
    pub async fn save_schedule(
        self: Arc<Self>,
        task_json: String,
        enabled: Option<bool>,
    ) -> Option<String> {
        let Ok(mut task) = serde_json::from_str::<Map<String, Value>>(&task_json) else {
            return Some("Check the connection and try again.".into());
        };
        if let Some(on) = enabled {
            task.insert("enabled".into(), on.into());
        }
        let body = Value::Object(task).to_string();
        send(&self, "POST", "/api/schedules".into(), Some(body)).await
    }

    pub async fn delete_schedule(self: Arc<Self>, id: String) -> Option<String> {
        send(&self, "DELETE", path(&id, ""), None).await
    }

    /// "Last run failed: ...": why, or none.
    pub async fn schedule_last_error(self: Arc<Self>, id: String) -> Option<String> {
        let path = format!(
            "/api/kv/schedule.{}.last_error",
            percent::encode(&id, "-._~")
        );
        let answer = job(&self, |c| async move {
            c.call("GET", path, None, TIMEOUT_MS).await
        });
        last_error(&answer.await?)
    }
}

/// Written from the Swift calls.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failures_read_like_sentences() {
        let f = |s, b: &str| failure(&Answer::new(s, b));
        assert_eq!(f(204, ""), None);
        assert_eq!(
            f(0, "").as_deref(),
            Some("Check the connection and try again.")
        );
        assert_eq!(f(409, " busy ").as_deref(), Some("busy"));
        assert_eq!(f(500, "").as_deref(), Some("The request failed (500)."));
        let e = |s, b: &str| last_error(&Answer::new(s, b));
        assert_eq!(e(200, r#""no agent""#).as_deref(), Some("no agent"));
        assert_eq!(e(200, r#"{"value":"x"}"#).as_deref(), Some("x"));
        assert_eq!(e(200, r#""""#), None);
        assert_eq!(e(404, "missing"), None);
    }

    #[test]
    fn a_new_task_has_its_ids_and_defaults() {
        let t = new_schedule_json("prj".into(), "T".into(), "P".into(), 60, None);
        // What the machine reads.
        serde_json::from_str::<fondation_protocol::ScheduledTask>(&t).unwrap();
        let t: Value = serde_json::from_str(&t).unwrap();
        assert_eq!(t["provider_instance_id"], "claude-default");
        assert_eq!(t["id"].as_str().unwrap().len(), 12);
        assert_eq!(t["webhook_token"].as_str().unwrap().len(), 16);
        assert_eq!((&t["enabled"], &t["run_count"]), (&json!(true), &json!(0)));
    }
}
