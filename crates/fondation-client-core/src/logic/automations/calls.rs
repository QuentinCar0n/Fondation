//! The routes of the automations (`AutomationsStore.swift`).

use serde_json::{Map, Value, json};

use super::model::{AutomationRunItem, AutomationScope};
use crate::logic::plan::{CallPlan, is_ok, segment};
use crate::logic::swift;
use crate::request::RequestMethod;

/// What to change in an automation, or to give to a new one. Only what is there is sent.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct AutomationChange {
    #[uniffi(default = None)]
    pub name: Option<String>,
    #[uniffi(default = None)]
    pub enabled: Option<bool>,
    #[uniffi(default = None)]
    pub scope: Option<AutomationScope>,
    /// "01:00".
    #[uniffi(default = None)]
    pub time_of_day: Option<String>,
    #[uniffi(default = None)]
    pub end_time: Option<String>,
    /// 0 is Sunday.
    #[uniffi(default = None)]
    pub weekdays: Option<Vec<i64>>,
    #[uniffi(default = None)]
    pub label: Option<String>,
    #[uniffi(default = None)]
    pub budget_usd: Option<f64>,
    #[uniffi(default = None)]
    pub max_tries: Option<i64>,
    #[uniffi(default = None)]
    pub draft_pr: Option<bool>,
    /// Empty: the usual one.
    #[uniffi(default = None)]
    pub provider: Option<String>,
}

impl AutomationChange {
    fn json(self) -> Map<String, Value> {
        let table = |fields: Vec<(&str, Option<Value>)>| -> Map<String, Value> {
            let fields = fields.into_iter();
            fields.filter_map(|(k, v)| Some((k.into(), v?))).collect()
        };
        let sorted = |mut days: Vec<i64>| {
            days.sort_unstable();
            json!(days)
        };
        let scope = self.scope.map(|s| match s {
            AutomationScope::Projects { mut project_ids } => {
                project_ids.sort_unstable();
                AutomationScope::Projects { project_ids }.json()
            }
            all => all.json(),
        });
        let provider = |p: String| {
            if p.is_empty() { Value::Null } else { json!(p) }
        };
        let trigger = table(vec![
            ("timeOfDay", self.time_of_day.map(Value::from)),
            ("endTime", self.end_time.map(Value::from)),
            ("weekdays", self.weekdays.map(sorted)),
        ]);
        let settings = table(vec![
            ("label", self.label.map(Value::from)),
            ("budget_usd", self.budget_usd.map(Value::from)),
            ("max_tries", self.max_tries.map(Value::from)),
            ("draft_pr", self.draft_pr.map(Value::from)),
            ("provider", self.provider.map(provider)),
        ]);
        let some = |t: Map<String, Value>| (!t.is_empty()).then_some(Value::Object(t));
        table(vec![
            ("name", self.name.map(Value::from)),
            ("enabled", self.enabled.map(Value::from)),
            ("scope", scope),
            ("trigger", some(trigger)),
            ("settings", some(settings)),
        ])
    }
}

/// After a write that worked, read `Read` (when it names an automation), then `ReadAll`.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum AutomationCall {
    /// A 404: an older machine, the section hides.
    ReadAll,
    Templates,
    Read {
        id: String,
    },
    Runs {
        id: String,
    },
    Reports {
        id: String,
    },
    RunItems {
        id: String,
        run_id: String,
    },
    /// An empty name is not sent; without a scope, all the projects.
    Create {
        template: String,
        change: AutomationChange,
    },
    Update {
        id: String,
        change: AutomationChange,
    },
    /// A 404 counts as done.
    Remove {
        id: String,
    },
    Requeue {
        id: String,
        key: String,
    },
    RefreshQueue {
        id: String,
    },
    Retry {
        id: String,
        item_id: String,
    },
    /// Now, outside its window; `limit` issues at most.
    RunNow {
        id: String,
        limit: Option<u32>,
    },
    StopNight {
        id: String,
    },
    StopAll,
    ResumeAll,
    MarkSeen {
        id: String,
        run_id: String,
    },
}

pub(super) fn post(id: &str, what: &str) -> CallPlan {
    let route = format!("/api/automations/{}/{what}", segment(id));
    CallPlan::new(RequestMethod::Post, route).seconds(20)
}

#[uniffi::export]
pub fn automation_plan(call: AutomationCall) -> CallPlan {
    use AutomationCall::*;
    let get =
        |id: &str, what: &str| CallPlan::get(format!("/api/automations/{}{what}", segment(id)));
    let plan = match call {
        ReadAll => CallPlan::get("/api/automations"),
        Templates => CallPlan::get("/api/automations/templates"),
        Read { id } => get(&id, ""),
        Runs { id } => get(&id, "/runs"),
        Reports { id } => get(&id, "/items"),
        RunItems { id, run_id } => get(&id, &format!("/runs/{}", segment(&run_id))),
        Create { template, change } => {
            let change = AutomationChange {
                name: change.name.filter(|n| !n.is_empty()),
                scope: change.scope.or(Some(AutomationScope::All)),
                ..change
            };
            let mut body = change.json();
            body.insert("template".into(), json!(template));
            CallPlan::post("/api/automations", body.into())
        }
        Update { id, change } => {
            let route = format!("/api/automations/{}", segment(&id));
            CallPlan::new(RequestMethod::Patch, route).body(change.json().into())
        }
        Remove { id } => {
            let route = format!("/api/automations/{}", segment(&id));
            CallPlan::new(RequestMethod::Delete, route)
        }
        Requeue { id, key } => post(&id, &format!("queue/{}/requeue", segment(&key))),
        RefreshQueue { id } => post(&id, "queue/refresh"),
        Retry { id, item_id } => post(&id, &format!("review/{}/retry", segment(&item_id))),
        RunNow { id, limit } => {
            let mut body = json!({ "ignore_window": true });
            if let Some(n) = limit {
                body["limit"] = json!(n);
            }
            post(&id, "run-now").body(body)
        }
        StopNight { id } => post(&id, "stop"),
        StopAll => CallPlan::new(RequestMethod::Post, "/api/automations/stop"),
        ResumeAll => CallPlan::new(RequestMethod::Post, "/api/automations/resume"),
        MarkSeen { id, run_id } => post(&id, &format!("runs/{}/seen", segment(&run_id))),
    };
    plan.seconds(20)
}

/// Why a call was refused; none for 2xx.
#[uniffi::export]
pub fn automation_error_text(status: u16, body: String) -> Option<String> {
    if is_ok(status) {
        return None;
    }
    Some(match (status, swift::trim(&body)) {
        (0, _) => "The daemon is not reachable.".into(),
        (_, "") => format!("Request failed ({status})."),
        (_, text) => text.into(),
    })
}

/// A report to open: read its bytes with `FondationClient::request_bytes`.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AutomationReport {
    pub path: String,
    /// "fix-report-fondation-212.pdf".
    pub file_name: String,
    pub timeout_ms: u64,
}

#[uniffi::export]
pub fn automation_report(automation_id: String, item: AutomationRunItem) -> AutomationReport {
    let kind = if item.has_pdf { "pdf" } else { "html" };
    let project = item.project_name.replace(['/', '\\', ':'], "-");
    AutomationReport {
        path: format!(
            "/api/automations/{}/items/{}/report.{kind}",
            segment(&automation_id),
            segment(&item.id)
        ),
        file_name: format!("fix-report-{project}-{}.{kind}", item.number),
        timeout_ms: 60_000,
    }
}
