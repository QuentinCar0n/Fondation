//! The scheduled tasks of Settings: their list, the form and its rules (`SettingsPagesAgents.swift`,
//! `SettingsScheduledEditor.swift`). The requests of a webhook are in `deliveries`.

use serde_json::{Map, Value, json};

use crate::logic::clock::LocalClock;
use crate::logic::fields::Fields;
use crate::logic::plan::{counted, refusal};
use crate::logic::swift;

const DAY_MS: i64 = 86_400_000;
/// Monday first.
const WEEK: [i64; 7] = [1, 2, 3, 4, 5, 6, 0];
const WEEKDAYS: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const WEBHOOK_PROMPT: &str =
    "A webhook request arrived:\n\n{{request}}\n\nDecide what it needs and act on it.";

/// A task as `GET /api/schedules` gives it.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ScheduledTaskView {
    pub id: String,
    pub project_id: String,
    pub title: String,
    pub prompt: String,
    pub provider_instance_id: String,
    pub interval_secs: i64,
    pub enabled: bool,
    pub webhook_token: String,
    pub last_run_at_ms: Option<i64>,
    pub last_thread_id: Option<String>,
    pub run_count: i64,
    /// `cron_expr` says webhook: the mode of a task without options.
    pub on_webhook: bool,
    /// The whole task, for `save_schedule`.
    pub json: String,
}

/// `None`: not a list of tasks.
#[uniffi::export]
pub fn scheduled_tasks(json: String) -> Option<Vec<ScheduledTaskView>> {
    let v: Value = serde_json::from_str(&json).ok()?;
    let read = |v: &Value| {
        let f = Fields::of(v)?;
        Some(ScheduledTaskView {
            id: f.text("id")?,
            project_id: f.text("project_id")?,
            title: f.text("title")?,
            prompt: f.text("prompt")?,
            provider_instance_id: f.text("provider_instance_id")?,
            interval_secs: f.int("interval_secs")?,
            enabled: f.flag("enabled")?,
            webhook_token: f.text("webhook_token").unwrap_or_default(),
            last_run_at_ms: f.int("last_run_at_ms"),
            last_thread_id: f.text("last_thread_id"),
            run_count: f.int("run_count").unwrap_or(0),
            on_webhook: f.text("cron_expr").as_deref() == Some("webhook"),
            json: v.to_string(),
        })
    };
    v.as_array()?.iter().map(read).collect()
}

/// A condition on a request.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ScheduleFilter {
    pub path: String,
    /// `equals`, `notEquals`, `in`, `startsWith`, `exists`.
    pub op: String,
    pub value: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ScheduleSignature {
    pub header: String,
    /// `hex` or `base64`.
    pub encoding: String,
    pub prefix: Option<String>,
}

/// The value `schedule.<id>.options` of the machine.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ScheduleOptions {
    /// `new_thread`, `continue`, `fresh_session`.
    pub thread_mode: String,
    pub thread_id: Option<String>,
    /// `worktree`, `root`, `existing_worktree`.
    pub workspace: String,
    pub base_branch: Option<String>,
    pub checkout_path: Option<String>,
    /// `fixed_time`, `once`, `interval`, `webhook`.
    pub mode: String,
    /// "09:00".
    pub time_of_day: String,
    /// 0 is Sunday.
    pub weekdays: Vec<i64>,
    pub run_at_ms: Option<i64>,
    pub max_delivery_age_minutes: Option<i64>,
    pub filters: Vec<ScheduleFilter>,
    pub replay_key: String,
    pub coalesce_key: String,
    pub coalesce_window_secs: Option<i64>,
    pub gate_script: String,
    pub signature: Option<ScheduleSignature>,
    /// The runs go to a bot in place of a thread.
    pub to_bot: bool,
    pub bot_id: Option<String>,
}

fn options(mode: &str, workspace: &str) -> ScheduleOptions {
    ScheduleOptions {
        thread_mode: "new_thread".into(),
        thread_id: None,
        workspace: workspace.into(),
        base_branch: None,
        checkout_path: None,
        mode: mode.into(),
        time_of_day: "09:00".into(),
        weekdays: (0..7).collect(),
        run_at_ms: None,
        max_delivery_age_minutes: None,
        filters: vec![],
        replay_key: String::new(),
        coalesce_key: String::new(),
        coalesce_window_secs: None,
        gate_script: String::new(),
        signature: None,
        to_bot: false,
        bot_id: None,
    }
}

/// The options of a task: `json` is the value of the machine, none for a task that has none. For a
/// new task, neither.
#[uniffi::export]
pub fn schedule_options(json: Option<String>, task: Option<ScheduledTaskView>) -> ScheduleOptions {
    let Some(task) = task else {
        return options("fixed_time", "worktree");
    };
    let Some(o) = json.as_deref().and_then(swift::json_object) else {
        return options(
            if task.on_webhook {
                "webhook"
            } else {
                "interval"
            },
            "root",
        );
    };
    let f = Fields(&o);
    let text = |key: &str, usual: &str| f.text(key).unwrap_or(usual.into());
    let destination = f.object("destination");
    let to_bot = destination.and_then(|d| d.text("kind")).as_deref() == Some("bot");
    ScheduleOptions {
        thread_mode: text("threadMode", "new_thread"),
        thread_id: f.text("threadId"),
        workspace: text("workspace", "root"),
        base_branch: f.text("baseBranch"),
        checkout_path: f.text("checkoutPath"),
        mode: text("mode", "interval"),
        time_of_day: text("timeOfDay", "09:00"),
        weekdays: match f.get("weekdays").and_then(Value::as_array) {
            Some(days) => days.iter().filter_map(swift::as_int).collect(),
            None => (0..7).collect(),
        },
        run_at_ms: f.int("runAtMs"),
        max_delivery_age_minutes: f.int("maxDeliveryAgeMinutes"),
        filters: f
            .list("filters", |f| {
                Some(ScheduleFilter {
                    path: f.text("path").unwrap_or_default(),
                    op: f.text("op").unwrap_or("equals".into()),
                    value: f.text("value").unwrap_or_default(),
                })
            })
            .unwrap_or_default(),
        replay_key: text("replayKey", ""),
        coalesce_key: text("coalesceKey", ""),
        coalesce_window_secs: f.int("coalesceWindowSecs"),
        gate_script: text("gateScript", ""),
        signature: f.object("signature").and_then(|s| {
            Some(ScheduleSignature {
                header: s.text("header")?,
                encoding: s.text("encoding")?,
                prefix: s.text("prefix"),
            })
        }),
        to_bot,
        bot_id: destination.and_then(|d| d.text("botId")).filter(|_| to_bot),
    }
}

impl ScheduleOptions {
    fn json(&self) -> String {
        let mut o = Map::new();
        let mut put = |key: &str, v: Value| {
            if !v.is_null() {
                o.insert(key.into(), v);
            }
        };
        put("threadMode", json!(self.thread_mode));
        put("threadId", json!(self.thread_id));
        put("workspace", json!(self.workspace));
        put("baseBranch", json!(self.base_branch));
        put("checkoutPath", json!(self.checkout_path));
        put("mode", json!(self.mode));
        put("timeOfDay", json!(self.time_of_day));
        put("weekdays", json!(self.weekdays));
        put("runAtMs", json!(self.run_at_ms));
        put(
            "maxDeliveryAgeMinutes",
            json!(self.max_delivery_age_minutes),
        );
        let filters = self.filters.iter();
        let filters = filters.map(|f| json!({"path": f.path, "op": f.op, "value": f.value}));
        put("filters", filters.collect());
        put("replayKey", json!(self.replay_key));
        put("coalesceKey", json!(self.coalesce_key));
        put("coalesceWindowSecs", json!(self.coalesce_window_secs));
        put("gateScript", json!(self.gate_script));
        if let Some(s) = &self.signature {
            let mut v = json!({"header": s.header, "encoding": s.encoding});
            if let Some(p) = &s.prefix {
                v["prefix"] = json!(p);
            }
            put("signature", v);
        }
        if self.to_bot {
            put("destination", json!({"kind": "bot", "botId": self.bot_id}));
        }
        Value::Object(o).to_string()
    }
}

fn minutes_of(time: &str) -> Option<i64> {
    let (h, m) = time.split_once(':')?;
    let (h, m): (i64, i64) = (h.parse().ok()?, m.parse().ok()?);
    ((0..24).contains(&h) && (0..60).contains(&m)).then_some(h * 60 + m)
}

/// "Weekdays at 09:00", "Every 5 min", "On webhook".
fn label(t: &ScheduledTaskView, o: &ScheduleOptions, clock: LocalClock) -> String {
    match o.mode.as_str() {
        "webhook" => "On webhook".into(),
        "once" => {
            let at = o.run_at_ms.unwrap_or(0);
            format!("Once, {} at {}", clock.date(at), clock.time(at))
        }
        "fixed_time" => {
            let at = minutes_of(&o.time_of_day).map_or(o.time_of_day.clone(), |m| {
                clock.time(clock.start_ms(clock.today()) + m * 60_000)
            });
            let days = WEEK.into_iter().filter(|d| o.weekdays.contains(d));
            match days.collect::<Vec<_>>().as_slice() {
                days if days.len() == 7 => format!("Daily at {at}"),
                [1, 2, 3, 4, 5] => format!("Weekdays at {at}"),
                days => {
                    let names: Vec<_> = days.iter().map(|d| WEEKDAYS[*d as usize]).collect();
                    format!("{} at {at}", names.join(", "))
                }
            }
        }
        _ if t.interval_secs % 60 == 0 => format!("Every {} min", t.interval_secs / 60),
        _ => format!("Every {} sec", t.interval_secs),
    }
}

/// As the scheduler of the daemon counts it. None: no run is planned.
fn next_run(t: &ScheduledTaskView, o: &ScheduleOptions, clock: LocalClock) -> Option<i64> {
    let now = clock.now_ms;
    match o.mode.as_str() {
        "webhook" => None,
        "once" => o
            .run_at_ms
            .filter(|at| t.last_run_at_ms.is_none_or(|l| l < *at)),
        "fixed_time" => {
            let minutes = minutes_of(&o.time_of_day)?;
            let today = clock.today();
            (today..today + 8)
                // 1970-01-01 was a Thursday.
                .filter(|day| o.weekdays.contains(&(day + 4).rem_euclid(7)))
                .map(|day| clock.start_ms(day) + minutes * 60_000)
                .find(|at| *at > now)
        }
        _ if t.interval_secs <= 0 => None,
        _ => Some(now.max(t.last_run_at_ms.unwrap_or(now) + t.interval_secs * 1000)),
    }
}

fn until(ms: i64) -> String {
    match ms.max(0) {
        s if s < 60_000 => "in less than a minute".into(),
        s if s < 3_600_000 => format!("in {} min", s / 60_000),
        s if s < DAY_MS => format!("in {} h", s / 3_600_000),
        s => format!("in {} d", s / DAY_MS),
    }
}

/// "Daily at 09:00 · Next run in 3 h · 2 runs · Fondation".
#[uniffi::export]
pub fn schedule_status_line(
    task: ScheduledTaskView,
    options: ScheduleOptions,
    clock: LocalClock,
    project_name: String,
) -> String {
    let state = if !task.enabled {
        "Paused".into()
    } else if options.mode == "webhook" {
        "Listening".into()
    } else {
        match next_run(&task, &options, clock) {
            Some(at) => format!("Next run {}", until(at - clock.now_ms)),
            None => "Not scheduled".into(),
        }
    };
    let mut parts = vec![label(&task, &options, clock), state];
    if task.run_count > 0 {
        parts.push(counted(task.run_count as usize, "run", "runs"));
    }
    parts.push(project_name);
    parts.join(" · ")
}

/// What the destination means, under its menu.
#[uniffi::export]
pub fn schedule_destination_text(options: ScheduleOptions) -> String {
    match (options.thread_mode.as_str(), options.thread_id.is_some()) {
        ("new_thread", _) => "Each run starts a new thread with the workspace and model below.",
        ("continue", false) => {
            "The first run starts a thread with the workspace and model below. Later runs continue that conversation."
        }
        (_, false) => {
            "The first run starts a thread with the workspace and model below. Later runs post there, each in a fresh session without earlier runs' context."
        }
        ("continue", true) => {
            "Each run continues this conversation, in its workspace and with its current model."
        }
        (_, true) => {
            "Each run starts a fresh session in this thread, without earlier runs' context."
        }
    }
    .into()
}

/// The form of a task, as it is typed. It has no `Debug`: it holds a secret.
#[derive(Clone, PartialEq, uniffi::Record)]
pub struct ScheduleDraft {
    pub title: String,
    pub prompt: String,
    pub project_id: String,
    pub provider_instance_id: String,
    pub enabled: bool,
    pub interval_minutes: String,
    /// "Skip requests older than".
    pub max_age: String,
    pub coalesce_window: String,
    pub run_at_ms: i64,
    /// Of the day.
    pub time_minutes: i64,
    pub options: ScheduleOptions,
    pub require_signature: bool,
    pub signature_header: String,
    pub signature_prefix: String,
    pub signature_encoding: String,
    pub signature_secret: String,
}

/// The form when it opens. `task`: none for a new one, which starts in `project_id` with
/// `provider_instance_id`.
#[uniffi::export]
pub fn schedule_draft(
    task: Option<ScheduledTaskView>,
    options: ScheduleOptions,
    project_id: String,
    provider_instance_id: String,
    now_ms: i64,
) -> ScheduleDraft {
    let digits = |n: Option<i64>| n.map(|n| n.to_string()).unwrap_or_default();
    let signature = options.signature.clone();
    let mut draft = ScheduleDraft {
        title: String::new(),
        prompt: String::new(),
        project_id,
        provider_instance_id,
        enabled: true,
        interval_minutes: "60".into(),
        max_age: digits(options.max_delivery_age_minutes),
        coalesce_window: digits(options.coalesce_window_secs),
        run_at_ms: options.run_at_ms.unwrap_or(now_ms + 3_600_000),
        time_minutes: minutes_of(&options.time_of_day).unwrap_or(9 * 60),
        require_signature: signature.is_some(),
        signature_header: "x-hub-signature-256".into(),
        signature_prefix: "sha256=".into(),
        signature_encoding: "hex".into(),
        signature_secret: String::new(),
        options,
    };
    if let Some(s) = signature {
        draft.signature_header = s.header;
        draft.signature_encoding = s.encoding;
        draft.signature_prefix = s.prefix.unwrap_or_default();
    }
    if let Some(t) = task {
        draft.title = t.title;
        draft.prompt = t.prompt;
        draft.project_id = t.project_id;
        draft.provider_instance_id = t.provider_instance_id;
        draft.enabled = t.enabled;
        if t.interval_secs > 0 {
            draft.interval_minutes = (t.interval_secs as f64 / 60.0).to_string();
        }
    }
    draft
}

/// The form after "Schedule type": a webhook without a prompt gets one.
#[uniffi::export]
pub fn schedule_draft_mode(mut draft: ScheduleDraft, mode: String) -> ScheduleDraft {
    if mode == "webhook" && swift::trim(&draft.prompt).is_empty() {
        draft.prompt = WEBHOOK_PROMPT.into();
    }
    draft.options.mode = mode;
    draft
}

/// The calls that save a task, in order: the options, so that the scheduler reads the mode first, the
/// task, then the signature.
#[derive(Clone, PartialEq, uniffi::Record)]
pub struct ScheduleSave {
    pub id: String,
    /// Value `schedule.<id>.options`.
    pub options_json: String,
    /// `POST /api/schedules`.
    pub task_json: String,
    /// `PUT /api/schedules/<id>/webhook-signature`.
    pub signature_json: Option<String>,
    /// `DELETE` of the same.
    pub removes_signature: bool,
}

/// An alert of the form.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ScheduleProblem {
    pub title: String,
    pub detail: String,
}

#[derive(Clone, PartialEq, uniffi::Enum)]
pub enum ScheduleCheck {
    Refused { problem: ScheduleProblem },
    Ready { save: ScheduleSave },
}

type Refusal = (&'static str, String);

fn blank(s: &str) -> bool {
    swift::trim_spaces(s).is_empty()
}

fn minutes(d: &ScheduleDraft) -> f64 {
    d.interval_minutes.parse().unwrap_or(0.0)
}

fn check(d: &ScheduleDraft) -> Result<ScheduleOptions, Refusal> {
    let mut o = d.options.clone();
    let incomplete = swift::trim(&d.title).is_empty()
        || swift::trim(&d.prompt).is_empty()
        || d.project_id.is_empty()
        || (!o.to_bot && d.provider_instance_id.is_empty());
    if incomplete {
        let detail = if o.to_bot {
            "Add a title, prompt, and project."
        } else {
            "Add a title, prompt, project, and model."
        };
        return Err(("Scheduled task is incomplete", detail.into()));
    }
    if o.to_bot && o.bot_id.as_deref().unwrap_or_default().is_empty() {
        let detail = "Pick the bot that receives each run.";
        return Err(("Choose a bot", detail.into()));
    }
    o.time_of_day = format!("{:02}:{:02}", d.time_minutes / 60, d.time_minutes % 60);
    if o.mode == "once" {
        o.run_at_ms = Some(d.run_at_ms);
    }
    if o.mode == "interval" && minutes(d) < 1.0 {
        let detail = "Intervals must be at least 1 minute.";
        return Err(("Invalid interval", detail.into()));
    }
    if o.mode == "webhook" {
        check_webhook(d, &mut o)?;
    }
    let path = o.checkout_path.as_deref().unwrap_or_default();
    if !o.to_bot && o.workspace == "existing_worktree" && blank(path) {
        let detail = "Enter the path of the checkout to run in.";
        return Err(("Checkout path is required", detail.into()));
    }
    Ok(o)
}

fn check_webhook(d: &ScheduleDraft, o: &mut ScheduleOptions) -> Result<(), Refusal> {
    const SETTINGS: &str = "Invalid webhook settings";
    let bad = |f: &ScheduleFilter| blank(&f.path) || (f.op != "exists" && blank(&f.value));
    if let Some(i) = o.filters.iter().position(bad) {
        let n = i + 1;
        let detail = format!("Filter {n} needs a path and, except for exists, a value.");
        return Err(("Invalid filter", detail));
    }
    let whole = |s: &str, least: i64, most: i64, detail: &str| match swift::trim_spaces(s) {
        "" => Ok(None),
        t => match t.parse::<i64>() {
            Ok(n) if (least..=most).contains(&n) => Ok(Some(n)),
            _ => Err((SETTINGS, detail.to_string())),
        },
    };
    o.max_delivery_age_minutes = whole(
        &d.max_age,
        1,
        1440,
        "Enter whole minutes from 1 to 1440, or leave it blank.",
    )?;
    o.coalesce_window_secs = whole(
        &d.coalesce_window,
        10,
        3600,
        "The coalesce window must be whole seconds from 10 to 3600, or blank.",
    )?;
    let keys = [&o.replay_key, &o.coalesce_key];
    if keys.iter().any(|k| !blank(k) && !k.contains("{{")) {
        let detail = "Each dedupe key must contain a valid request placeholder.";
        return Err((SETTINGS, detail.into()));
    }
    let no_secret = o.signature.is_none() && blank(&d.signature_secret);
    if d.require_signature && (blank(&d.signature_header) || no_secret) {
        let detail = "Enter the signature header and secret.";
        return Err(("Signing secret is required", detail.into()));
    }
    Ok(())
}

/// Checks the form, then gives what to send. `task`: the one that is edited.
#[uniffi::export]
pub fn schedule_check(draft: ScheduleDraft, task: Option<ScheduledTaskView>) -> ScheduleCheck {
    let d = draft;
    let o = match check(&d) {
        Ok(o) => o,
        Err((title, detail)) => {
            let title = title.into();
            return ScheduleCheck::Refused {
                problem: ScheduleProblem { title, detail },
            };
        }
    };
    let made = |prefix: &str, n: usize| {
        let id = uuid::Uuid::new_v4().simple().to_string();
        format!("{prefix}_{}", &id[..n])
    };
    let id = task
        .as_ref()
        .map_or_else(|| made("sch", 8), |t| t.id.clone());
    let old = task.and_then(|t| swift::json_object(&t.json));
    let old = old.unwrap_or_default();
    let kept = |key: &str| old.get(key).filter(|v| !v.is_null()).cloned();
    let interval = match o.mode.as_str() {
        "interval" => ((minutes(&d) * 60.0) as i64).max(60),
        _ => 0,
    };
    let webhook = o.mode == "webhook";
    let mut body = Map::new();
    for (key, value) in [
        ("id", Some(json!(id))),
        ("project_id", Some(json!(d.project_id))),
        ("title", Some(json!(swift::trim(&d.title)))),
        ("prompt", Some(json!(swift::trim(&d.prompt)))),
        ("provider_instance_id", Some(json!(d.provider_instance_id))),
        ("runtime_mode", kept("runtime_mode").or(Some(json!("auto")))),
        ("interval_secs", Some(json!(interval))),
        ("enabled", Some(json!(d.enabled))),
        (
            "webhook_token",
            kept("webhook_token").or_else(|| Some(json!(made("whk", 24)))),
        ),
        ("run_count", kept("run_count").or(Some(json!(0)))),
        ("cron_expr", Some(json!(webhook.then_some("webhook")))),
        ("last_run_at_ms", kept("last_run_at_ms")),
        ("last_thread_id", kept("last_thread_id")),
    ] {
        if let Some(value) = value {
            body.insert(key.into(), value);
        }
    }
    let (signs, had) = (webhook && d.require_signature, o.signature.is_some());
    let signature = json!({"header": swift::trim_spaces(&d.signature_header),
        "encoding": d.signature_encoding, "prefix": d.signature_prefix,
        "secret": d.signature_secret});
    let sends = signs && (!blank(&d.signature_secret) || !had);
    ScheduleCheck::Ready {
        save: ScheduleSave {
            id,
            options_json: o.json(),
            task_json: Value::Object(body).to_string(),
            signature_json: sends.then(|| signature.to_string()),
            removes_signature: !signs && had,
        },
    }
}

/// "Could not save scheduled task", with what the machine said.
#[uniffi::export]
pub fn schedule_save_failure(body: String) -> ScheduleProblem {
    ScheduleProblem {
        title: "Could not save scheduled task".into(),
        detail: refusal(&body, "The environment did not answer."),
    }
}

/// Written from the Swift form: it has no Swift tests.
#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::clock::utc;

    fn task(changes: Value) -> ScheduledTaskView {
        let mut t = json!({"id": "sch_1", "project_id": "p", "title": "Check", "prompt": "Look",
            "provider_instance_id": "claude", "runtime_mode": "ask", "interval_secs": 300,
            "enabled": true, "webhook_token": "whk_1", "run_count": 0});
        for (k, v) in changes.as_object().unwrap() {
            t[k] = v.clone();
        }
        scheduled_tasks(json!([t]).to_string()).unwrap().remove(0)
    }

    fn saved(d: ScheduleDraft, t: Option<ScheduledTaskView>) -> ScheduleSave {
        match schedule_check(d, t) {
            ScheduleCheck::Ready { save } => save,
            ScheduleCheck::Refused { problem } => panic!("{problem:?}"),
        }
    }

    fn draft(mode: &str) -> ScheduleDraft {
        let o = schedule_options(None, None);
        let mut d = schedule_draft(None, o, "p".into(), "claude".into(), 0);
        (d.title, d.prompt) = (" Check ".into(), "Look".into());
        schedule_draft_mode(d, mode.into())
    }

    #[test]
    fn a_line_says_when_a_task_runs() {
        // A Thursday, 10:00.
        let clock = utc(2026, 12, 24, 10, 0);
        let line = |t: Value, o: Value| {
            let t = task(t);
            let o = schedule_options((!o.is_null()).then(|| o.to_string()), Some(t.clone()));
            schedule_status_line(t, o, clock, "App".into())
        };
        let none = Value::Null;
        assert_eq!(
            line(json!({}), none.clone()),
            "Every 5 min · Next run in 5 min · App"
        );
        let ran =
            json!({"run_count": 2, "interval_secs": 45, "last_run_at_ms": clock.now_ms - 90_000});
        assert_eq!(
            line(ran, none.clone()),
            "Every 45 sec · Next run in less than a minute · 2 runs · App"
        );
        assert_eq!(
            line(json!({"enabled": false}), none.clone()),
            "Every 5 min · Paused · App"
        );
        assert_eq!(
            line(json!({"cron_expr": "webhook"}), none),
            "On webhook · Listening · App"
        );
        let at = |days: Value, time: &str| json!({"mode": "fixed_time", "timeOfDay": time, "weekdays": days});
        assert_eq!(
            line(json!({}), at(json!([0, 1, 2, 3, 4, 5, 6]), "09:00")),
            "Daily at 09:00 · Next run in 23 h · App"
        );
        assert_eq!(
            line(json!({"run_count": 1}), at(json!([1, 2, 3, 4, 5]), "10:30")),
            "Weekdays at 10:30 · Next run in 30 min · 1 run · App"
        );
        assert_eq!(
            line(json!({}), at(json!([0, 1]), "10:00")),
            "Mon, Sun at 10:00 · Next run in 3 d · App"
        );
        // The same day and hour next week.
        assert_eq!(
            line(json!({}), at(json!([4]), "10:00")),
            "Thu at 10:00 · Next run in 7 d · App"
        );
        let once = json!({"mode": "once", "runAtMs": clock.now_ms + 7_200_000});
        assert_eq!(
            line(json!({}), once.clone()),
            "Once, Dec 24, 2026 at 12:00 · Next run in 2 h · App"
        );
        let done = json!({"last_run_at_ms": clock.now_ms + 7_200_000});
        assert_eq!(
            line(done, once),
            "Once, Dec 24, 2026 at 12:00 · Not scheduled · App"
        );
    }

    #[test]
    fn options_keep_their_defaults() {
        let new = schedule_options(None, None);
        assert_eq!((&*new.mode, &*new.workspace), ("fixed_time", "worktree"));
        let old = schedule_options(None, Some(task(json!({}))));
        assert_eq!((&*old.mode, &*old.workspace), ("interval", "root"));
        let hook = task(json!({"cron_expr": "webhook"}));
        let read = schedule_options(Some("{}".into()), Some(hook));
        assert_eq!((&*read.mode, read.weekdays.len()), ("interval", 7));
        let bot = json!({"destination": {"kind": "bot", "botId": "b1"}, "weekdays": [1]});
        let bot = schedule_options(Some(bot.to_string()), Some(task(json!({}))));
        assert_eq!((bot.to_bot, bot.bot_id.as_deref()), (true, Some("b1")));
        let again = schedule_options(Some(bot.json()), Some(task(json!({}))));
        assert_eq!(again, bot);
        assert!(!bot.json().contains("null"));
    }

    #[test]
    fn a_new_task_is_saved() {
        let s = saved(draft("fixed_time"), None);
        let t: Value = serde_json::from_str(&s.task_json).unwrap();
        assert!(s.id.starts_with("sch_") && s.id.len() == 12);
        assert_eq!(
            (&t["title"], &t["interval_secs"]),
            (&json!("Check"), &json!(0))
        );
        assert!(t["cron_expr"].is_null() && t.get("last_thread_id").is_none());
        assert_eq!(t["webhook_token"].as_str().unwrap().len(), 28);
        serde_json::from_str::<fondation_protocol::ScheduledTask>(&s.task_json).unwrap();
        let mut d = draft("interval");
        d.interval_minutes = "1.5".into();
        let t: Value = serde_json::from_str(&saved(d, None).task_json).unwrap();
        assert_eq!(t["interval_secs"], 90);
    }

    #[test]
    fn an_edited_task_keeps_what_the_form_does_not_show() {
        let t = task(json!({"last_thread_id": "thr", "run_count": 3, "interval_secs": 90}));
        let o = schedule_options(None, Some(t.clone()));
        let d = schedule_draft(Some(t.clone()), o, String::new(), String::new(), 0);
        assert_eq!(d.interval_minutes, "1.5");
        let s = saved(d, Some(t));
        let v: Value = serde_json::from_str(&s.task_json).unwrap();
        assert_eq!(v["runtime_mode"], "ask");
        assert_eq!(
            (&v["last_thread_id"], &v["run_count"]),
            (&json!("thr"), &json!(3))
        );
        assert_eq!(
            (v["webhook_token"].as_str(), &*s.id),
            (Some("whk_1"), "sch_1")
        );
    }

    #[test]
    fn the_form_is_checked_in_order() {
        let with = |mode: &str, f: &dyn Fn(&mut ScheduleDraft)| {
            let mut d = draft(mode);
            f(&mut d);
            match schedule_check(d, None) {
                ScheduleCheck::Ready { .. } => panic!("saved"),
                ScheduleCheck::Refused { problem: p } => format!("{}: {}", p.title, p.detail),
            }
        };
        let incomplete = "Scheduled task is incomplete: Add a title, prompt, project, and model.";
        assert_eq!(with("interval", &|d| d.title = " ".into()), incomplete);
        assert_eq!(
            with("interval", &|d| d.provider_instance_id.clear()),
            incomplete
        );
        assert_eq!(
            with("interval", &|d| d.options.to_bot = true),
            "Choose a bot: Pick the bot that receives each run."
        );
        assert_eq!(
            with("interval", &|d| d.interval_minutes = "0.5".into()),
            "Invalid interval: Intervals must be at least 1 minute."
        );
        let filter = |op: &str| ScheduleFilter {
            path: "body.a".into(),
            op: op.into(),
            value: String::new(),
        };
        assert_eq!(
            with("webhook", &|d| d.options.filters =
                vec![filter("exists"), filter("in")]),
            "Invalid filter: Filter 2 needs a path and, except for exists, a value."
        );
        assert!(with("webhook", &|d| d.max_age = "1441".into()).ends_with("leave it blank."));
        assert!(with("webhook", &|d| d.coalesce_window = "9".into()).ends_with("or blank."));
        assert!(with("webhook", &|d| d.options.replay_key = "id".into()).contains("dedupe key"));
        assert_eq!(
            with("webhook", &|d| d.require_signature = true),
            "Signing secret is required: Enter the signature header and secret."
        );
        assert_eq!(
            with("once", &|d| d.options.workspace =
                "existing_worktree".into()),
            "Checkout path is required: Enter the path of the checkout to run in."
        );
    }

    #[test]
    fn a_signature_is_sent_kept_or_removed() {
        let mut d = draft("webhook");
        d.require_signature = true;
        d.signature_secret = "s".into();
        let s = saved(d.clone(), None);
        assert!(s.signature_json.unwrap().contains("x-hub-signature-256"));
        d.options.signature = Some(ScheduleSignature {
            header: "h".into(),
            encoding: "hex".into(),
            prefix: None,
        });
        d.signature_secret.clear();
        let s = saved(d.clone(), None);
        assert!(s.signature_json.is_none() && !s.removes_signature);
        d.require_signature = false;
        assert!(saved(d, None).removes_signature);
    }

    #[test]
    fn a_webhook_gets_a_prompt() {
        let mut d = draft("interval");
        d.prompt = "\n".into();
        assert_eq!(
            schedule_draft_mode(d, "webhook".into()).prompt,
            WEBHOOK_PROMPT
        );
        assert_eq!(draft("webhook").prompt, "Look");
    }
}
