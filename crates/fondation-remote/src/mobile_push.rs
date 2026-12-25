//! Push to the user's phones through the account service: agent activity reaches the mobile
//! app even when it is closed or away from the machine.
//!
//! The daemon watches thread run states (the same transitions as the apps' `NoticeThreadWatcher`)
//! and, when a turn finishes, fails, or waits for an approval or an answer:
//!
//! 1. stays quiet while any app is in use (`notice_presence`: the Mac frontmost and not idle, or a
//!    phone in the foreground): that app shows the notice itself;
//! 2. reads the phones registered with this machine (`notifications.devices.<id>` client KV, written
//!    by `MSNotifier.register`): their event toggles, "Only when a thread needs you", muted projects
//!    and threads, quiet hours, whether they show thread titles, and their account device id;
//! 3. asks the account service (`POST /v1/hosts/me/push`, host credential of Fondation Connect)
//!    to send one alert per group of phones with the same text. The service talks to APNs.
//!
//! Privacy: no conversation content leaves the machine. The text is generic ("Turn finished in
//! <project>") unless the phone chose to show thread titles; a failure message is never sent.
//! A bot's approval card is the one exception: its push names the bot and reads the card's action
//! ("Open TextEdit"), like the app's own notification, so "Go" and "Not now" can be answered from
//! the Lock Screen.
//! The notice key (`finished:<thread>`) becomes the APNs collapse id, so repeats replace each
//! other and the push replaces the local notification with the same key.
//!
//! Live Activities: when a phone registered with Live Activities on, the turn's activity moves
//! to "Needs your answer", back to "Working", and ends ("Finished", "Failed") by push.
//!
//! Off when the machine is not linked to an account or the service has no APNs key (it answers
//! `503 push_not_configured`; the daemon then stops asking for 10 minutes).

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, OnceLock};

use fondation_protocol::{DomainEvent, RunState, ThreadSummary, TurnItemKind};
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::broadcast::error::RecvError;
use tracing::{debug, info, warn};

mod cards;

use cards::{OPEN_CATEGORY, open_request, secret_category, shape_category, without_category};

use crate::notice_presence::PresenceSnapshot;
use crate::{FondationRuntime, cloud_relay, cloud_webhooks, notice_presence, now_ms};

/// Client KV prefix of the phone registrations (`MSNotifier.register`).
pub const REGISTRATION_PREFIX: &str = "notifications.devices.";
/// After `503 push_not_configured`, ask again after this long.
const OFF_RETRY_MS: i64 = 10 * 60 * 1000;
/// An ended Live Activity stays on the Lock Screen this long (same as the local activity).
const ACTIVITY_LINGER_S: i64 = 5 * 60;
/// Seconds between 1970 and 2001: ActivityKit decodes `Date` as seconds since 2001.
const REFERENCE_DATE_OFFSET_S: f64 = 978_307_200.0;
const DEDUPE: usize = 256;

// ── What to say ──

/// One of the notification statuses a phone can follow.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushKind {
    Approval,
    Question,
    Failed,
    Limit,
    /// A request ended with nobody answering it.
    Expired,
    Finished,
}

impl PushKind {
    /// `kind` on the wire (account service).
    pub fn wire(self) -> &'static str {
        match self {
            Self::Approval => "approval",
            Self::Question => "question",
            Self::Failed => "failed",
            Self::Limit => "error",
            Self::Expired => "finished",
            Self::Finished => "finished",
        }
    }

    /// The phone's event toggle (`MobileNoticeEvent` raw value) that governs this kind.
    pub fn event(self) -> &'static str {
        match self {
            Self::Approval | Self::Expired => "approval",
            Self::Question => "question",
            Self::Failed | Self::Limit => "failed",
            Self::Finished => "finished",
        }
    }

    /// Notice key shared with the apps (`NoticeKeys`).
    pub fn key(self, thread: &str) -> String {
        match self {
            Self::Approval | Self::Question => format!("attention:{thread}"),
            Self::Failed => format!("failed:{thread}"),
            Self::Limit => format!("limit:{thread}"),
            Self::Finished | Self::Expired => format!("finished:{thread}"),
        }
    }

    /// Generic text: `(title, body)`. With `thread_title` (the phone chose to show titles) the
    /// thread title becomes the title and the status moves to the body.
    /// `precise`: a more precise status than the kind's own ([`limit_status`]).
    fn text_with(
        self,
        project: &str,
        thread_title: Option<&str>,
        precise: Option<&str>,
    ) -> (String, String) {
        let (generic, status) = match self {
            Self::Approval => ("Approval needed", "Needs your approval"),
            Self::Question => ("Question", "Needs your answer"),
            Self::Failed => ("Turn failed", "Failed"),
            Self::Limit => ("Usage limit reached", "Usage limit reached"),
            Self::Expired => ("Request expired", "Request expired"),
            Self::Finished => ("Turn finished", "Finished"),
        };
        let (generic, status) = precise.map_or((generic, status), |p| (p, p));
        let place = if project.trim().is_empty() {
            "Fondation"
        } else {
            project.trim()
        };
        match thread_title.map(str::trim).filter(|t| !t.is_empty()) {
            Some(t) => (clip(t, 80), format!("{status} in {}", clip(place, 60))),
            None => (format!("{generic} in {}", clip(place, 60)), String::new()),
        }
    }
}

/// How a phone writes a time: its UTC offset (minutes) and whether it reads a 24-hour clock.
type Clock = (i64, bool);

/// "Usage limit until 9:03 PM", at the phone's own time, as the apps' notices say it
/// (`UsageLimitPlan.notice`). None when the reset is unknown or past.
fn limit_status(reset_at_ms: i64, now_ms: i64, (offset, hour24): Clock) -> Option<String> {
    if reset_at_ms <= now_ms {
        return None;
    }
    let local = |ms: i64| chrono::DateTime::from_timestamp_millis(ms + offset * 60_000);
    let (reset, now) = (local(reset_at_ms)?, local(now_ms)?);
    let hour = if hour24 { "%H:%M" } else { "%-I:%M %p" };
    let format = if reset.date_naive() == now.date_naive() {
        hour.to_string()
    } else {
        format!("%b %-d at {hour}")
    };
    Some(format!("Usage limit until {}", reset.format(&format)))
}

fn clip(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        return s.to_string();
    }
    let mut out: String = s.chars().take(max_chars.saturating_sub(1)).collect();
    out.push('…');
    out
}

// ── Bot cards ──

/// The open card of a bot's home thread that an approval push is about.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BotCard {
    pub bot_name: String,
    pub request_id: String,
    /// The card's text: its command, else its title.
    pub text: String,
}

impl BotCard {
    /// Words an approval alert request as the bot: its name as the title, the card text as the
    /// body's first line, the category with "Open" and "Not now", and the card id in `occurrence`
    /// (`card:<request id>`, as `FondationBotNotice.cardOccurrence`), so the phone answers this
    /// card and no other. Other requests (Live Activity updates) stay as they are.
    pub fn shape(&self, req: &mut Value) {
        if req["kind"] != PushKind::Approval.wire() {
            return;
        }
        // A phone that keeps titles hidden gets an empty body from `alert_requests`: it keeps
        // the generic words too, only the category and the card id change.
        let private = req["body"].as_str().is_none_or(str::is_empty);
        let name = if private { "" } else { self.bot_name.trim() };
        let line = if private {
            String::new()
        } else {
            humanize_card_text(self.text.lines().next().unwrap_or("").trim())
        };
        req["title"] = json!(if name.is_empty() {
            "Your bot".to_string()
        } else {
            clip(name, 80)
        });
        req["body"] = json!(if line.is_empty() {
            "Needs your approval".to_string()
        } else {
            clip(&line, 200)
        });
        req["category"] = json!(OPEN_CATEGORY);
        req["occurrence"] = json!(format!("card:{}", self.request_id));
    }
}

/// Plain words for a card, like `BotApprovalText.humanize` in the apps: each Apple bundle id
/// (`com.apple.TextEdit`) becomes its last part (`TextEdit`). Any other bundle id stays whole, so
/// "com.evil.TextEdit" never reads as "TextEdit".
pub fn humanize_card_text(text: &str) -> String {
    text.split(' ')
        .map(|word| {
            let parts: Vec<&str> = word.split('.').collect();
            let plain = parts.len() >= 3
                && parts
                    .iter()
                    .all(|p| !p.is_empty() && p.chars().all(|c| c.is_alphanumeric() || c == '-'))
                && parts[0] == "com"
                && parts[1] == "apple";
            if plain { parts[parts.len() - 1] } else { word }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// The newest open approval card of a thread: its id and its text.
fn open_card(rt: &FondationRuntime, thread_id: &str) -> Option<(String, String)> {
    let state = rt.store.load_orchestrator_state().ok()?;
    state
        .open_requests
        .values()
        .filter(|i| i.thread_id == thread_id)
        .filter_map(|i| match &i.kind {
            TurnItemKind::ApprovalRequest {
                request_id,
                title,
                command,
                decision: None,
                ..
            } => {
                // The title of a secret card says what is asked; its detail lists the values.
                let text = command
                    .as_deref()
                    .filter(|c| !c.trim().is_empty() && secret_category(request_id).is_none())
                    .unwrap_or(title);
                Some((
                    (i.created_at_ms, i.ordinal),
                    request_id.clone(),
                    text.to_string(),
                ))
            }
            _ => None,
        })
        .max_by_key(|(at, _, _)| *at)
        .map(|(_, rid, text)| (rid, text))
}

/// The card of a bot's home thread, None for any other thread.
fn bot_card(
    rt: &FondationRuntime,
    thread_id: &str,
    open: Option<&(String, String)>,
) -> Option<BotCard> {
    let (request_id, text) = open?.clone();
    let bot = rt
        .bots()?
        .store
        .bot_by_home_thread(thread_id)
        .ok()
        .flatten()?;
    Some(BotCard {
        bot_name: bot.name,
        request_id,
        text,
    })
}

/// `RunState` kind, as the apps name it (`RunStateDTO.kind`).
pub fn run_kind(r: &RunState) -> &'static str {
    match r {
        RunState::Idle => "idle",
        RunState::Starting { .. } => "starting",
        RunState::Running { .. } => "running",
        RunState::AwaitingInput { .. } => "awaiting_input",
        RunState::Compacting { .. } => "compacting",
        RunState::PausedUsageLimit { .. } => "paused_usage_limit",
        RunState::AwaitingCheckpoint { .. } => "awaiting_checkpoint",
        RunState::Completed { .. } => "completed",
        RunState::Cancelled { .. } => "cancelled",
        RunState::Failed { .. } => "failed",
    }
}

fn run_id(r: &RunState) -> &str {
    match r {
        RunState::Idle => "",
        RunState::Starting { run_id, .. }
        | RunState::Running { run_id, .. }
        | RunState::AwaitingInput { run_id, .. }
        | RunState::Compacting { run_id, .. }
        | RunState::PausedUsageLimit { run_id, .. }
        | RunState::AwaitingCheckpoint { run_id, .. }
        | RunState::Completed { run_id, .. }
        | RunState::Cancelled { run_id, .. }
        | RunState::Failed { run_id, .. } => run_id,
    }
}

fn started_at_ms(r: &RunState) -> Option<i64> {
    match r {
        RunState::Starting { started_at_ms, .. }
        | RunState::Running { started_at_ms, .. }
        | RunState::AwaitingInput { started_at_ms, .. }
        | RunState::Compacting { started_at_ms, .. }
        | RunState::AwaitingCheckpoint { started_at_ms, .. } => Some(*started_at_ms),
        _ => None,
    }
}

fn is_working(kind: &str) -> bool {
    matches!(
        kind,
        "starting" | "running" | "compacting" | "awaiting_checkpoint"
    )
}

/// The notification a run state change calls for (`NoticeThreadWatcher.draft`).
#[cfg(test)]
pub fn classify(before: &str, t: &ThreadSummary) -> Option<PushKind> {
    classify_for(before, t, false)
}

/// [`classify`], knowing whether `t` is a sub-agent of a coordinator chat (#12): those also
/// say when they finish or fail, since the coordinator does not speak by itself.
pub fn classify_for(before: &str, t: &ThreadSummary, coordinator_child: bool) -> Option<PushKind> {
    let after = run_kind(&t.run_state);
    if before == after {
        return None;
    }
    let awaiting = after == "awaiting_input";
    // Subagents speak up only when they wait for the user; side chats are threads of their own.
    let child = t.parent_thread_id.is_some() && !t.is_side_chat;
    if child && !awaiting && !coordinator_child {
        return None;
    }
    if awaiting {
        let approval =
            t.pending_approvals > 0 && t.pending_request_kind.as_deref() != Some("user_input");
        return Some(if approval {
            PushKind::Approval
        } else {
            PushKind::Question
        });
    }
    match after {
        "paused_usage_limit" => Some(PushKind::Limit),
        "failed" => Some(PushKind::Failed),
        "completed" | "idle" if is_working(before) || before == "awaiting_input" => {
            // The lists say "Expired" for this chat: the push does not call it finished.
            Some(if t.request_expired {
                PushKind::Expired
            } else {
                PushKind::Finished
            })
        }
        _ => None,
    }
}

/// Live Activity change for a run state change: `(event, phase)`.
pub fn activity_change(before: &str, after: &str) -> Option<(&'static str, &'static str)> {
    if before == after {
        return None;
    }
    let was_live = is_working(before) || before == "awaiting_input";
    match after {
        "awaiting_input" => Some(("update", "awaiting_input")),
        k if is_working(k) && before == "awaiting_input" => Some(("update", "running")),
        "completed" | "idle" if was_live => Some(("end", "completed")),
        "failed" if was_live => Some(("end", "failed")),
        "cancelled" if was_live => Some(("end", "idle")),
        _ => None,
    }
}

// ── Who wants it ──

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct QuietHours {
    /// Minutes after local midnight.
    pub start: i64,
    pub end: i64,
    /// The phone's UTC offset when it registered (minutes east of UTC).
    #[serde(default)]
    pub utc_offset_minutes: Option<i64>,
}

impl QuietHours {
    /// True when `now_ms` (UTC) falls in the window, at the phone's offset. Unknown offset: never.
    pub fn contains(&self, now_ms: i64) -> bool {
        let Some(off) = self.utc_offset_minutes else {
            return false;
        };
        let local = ((now_ms / 60_000) + off).rem_euclid(24 * 60);
        let (s, e) = (self.start.rem_euclid(1440), self.end.rem_euclid(1440));
        if s == e {
            false
        } else if s < e {
            local >= s && local < e
        } else {
            local >= s || local < e
        }
    }
}

/// A phone registered with this machine (`notifications.devices.<id>`).
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PhoneRegistration {
    #[serde(default)]
    pub platform: String,
    #[serde(default)]
    pub only_when_needed: bool,
    /// Event toggles that are on; absent means the defaults (all but finished runs).
    #[serde(default)]
    pub events: Option<Vec<String>>,
    #[serde(default)]
    pub muted_projects: Vec<String>,
    #[serde(default)]
    pub muted_threads: Vec<String>,
    #[serde(default)]
    pub quiet_hours: Option<QuietHours>,
    /// The phone's device id in the Fondation account: without it no push can reach it.
    #[serde(default)]
    pub account_device_id: Option<String>,
    /// "Show thread titles" in pushed notifications (off by default).
    #[serde(default)]
    pub push_titles: bool,
    /// Push on for this phone (it has an APNs token and notifications allowed).
    #[serde(default)]
    pub push: bool,
    #[serde(default)]
    pub live_activities: bool,
    /// The phone's UTC offset when it registered (minutes east of UTC).
    #[serde(default)]
    pub utc_offset_minutes: Option<i64>,
    #[serde(default)]
    pub hour24: bool,
}

impl PhoneRegistration {
    pub fn reachable(&self) -> bool {
        self.push
            && self
                .account_device_id
                .as_deref()
                .is_some_and(|d| !d.is_empty() && d.len() <= 128)
    }

    /// Whether this phone wants an alert of `kind` for this thread.
    pub fn wants(&self, kind: PushKind, project_id: &str, thread_id: &str) -> bool {
        if !self.reachable() {
            return false;
        }
        if kind == PushKind::Finished && self.only_when_needed {
            return false;
        }
        let on = match &self.events {
            Some(list) => list.iter().any(|e| e == kind.event()),
            None => kind != PushKind::Finished,
        };
        on && !self.muted_projects.iter().any(|p| p == project_id)
            && !self.muted_threads.iter().any(|t| t == thread_id)
    }

    pub fn quiet(&self, now_ms: i64) -> bool {
        self.quiet_hours
            .as_ref()
            .is_some_and(|q| q.contains(now_ms))
    }
}

/// While any app is in use the user sees the notice there.
pub fn user_present(p: &PresenceSnapshot) -> bool {
    p.devices.iter().any(|d| d.active)
}

/// The alert requests for one event: one per group of phones that get the same text.
pub fn alert_requests(
    kind: PushKind,
    t: &ThreadSummary,
    project_name: &str,
    phones: &[PhoneRegistration],
    now_ms: i64,
) -> Vec<Value> {
    // Phones in different time zones do not read the same reset time.
    let precise = |p: &PhoneRegistration| match &t.run_state {
        RunState::PausedUsageLimit { reset_at_ms, .. } if kind == PushKind::Limit => p
            .utc_offset_minutes
            .and_then(|offset| limit_status(*reset_at_ms, now_ms, (offset, p.hour24))),
        _ => None,
    };
    // Phones that get the same text: shows titles, quiet, precise status.
    type Wording = (bool, bool, Option<String>);
    let mut groups: Vec<(Wording, Vec<String>)> = vec![];
    for p in phones.iter().filter(|p| wants_alert(p, kind, t)) {
        let k = (p.push_titles, p.quiet(now_ms), precise(p));
        let id = p.account_device_id.clone().unwrap_or_default();
        match groups.iter_mut().find(|(g, _)| *g == k) {
            Some((_, ids)) if !ids.contains(&id) => ids.push(id),
            Some(_) => {}
            None => groups.push((k, vec![id])),
        }
    }
    groups
        .into_iter()
        .map(|((titles, silent, precise), devices)| {
            let title = titles.then_some(t.title.as_str());
            let (title, body) = kind.text_with(project_name, title, precise.as_deref());
            json!({
                "kind": kind.wire(),
                "title": title,
                "body": body,
                "thread_id": t.id,
                "notice_key": kind.key(&t.id),
                "occurrence": occurrence(kind, &t.run_state),
                "devices": devices,
                "silent": silent,
            })
        })
        .collect()
}

/// What the alert is about. An approval names its request (`approval:<request id>`, as the
/// phone's own notices do), so Approve / Deny on the notification answer that request.
fn occurrence(kind: PushKind, r: &RunState) -> String {
    match (kind, r) {
        (PushKind::Approval, RunState::AwaitingInput { request_id, .. })
            if !request_id.is_empty() =>
        {
            format!("approval:{request_id}")
        }
        _ => format!("{}:{}", run_kind(r), run_id(r)),
    }
}

fn wants_alert(p: &PhoneRegistration, kind: PushKind, t: &ThreadSummary) -> bool {
    p.wants(kind, &t.project_id, &t.id)
}

/// The Live Activity request for a run state change.
pub fn activity_request(
    thread_id: &str,
    event: &str,
    phase: &str,
    started_at_ms: Option<i64>,
    now_ms: i64,
) -> Value {
    let secs = |ms: i64| ms as f64 / 1000.0 - REFERENCE_DATE_OFFSET_S;
    let mut activity = json!({
        "event": event,
        "content_state": {
            "phase": phase,
            "startedAt": secs(started_at_ms.unwrap_or(now_ms)),
            "updatedAt": secs(now_ms),
        },
    });
    if event == "end" {
        activity["dismiss_at"] = json!(now_ms / 1000 + ACTIVITY_LINGER_S);
    }
    json!({ "kind": "info", "thread_id": thread_id, "activity": activity })
}

// ── Watching threads ──

/// A thread's last run state, as the watcher saw it.
#[derive(Debug, Clone, Default)]
struct Seen {
    kind: &'static str,
    started_at_ms: Option<i64>,
}

/// What one thread update calls for.
#[derive(Debug, Clone, PartialEq)]
pub struct Change {
    pub alert: Option<PushKind>,
    /// `(event, phase, started_at_ms)`.
    pub activity: Option<(&'static str, &'static str, Option<i64>)>,
    /// The request the alert is about, when it is not the one the turn waits for.
    pub request: Option<String>,
}

/// Compares successive run states per thread (pure, unit tested).
#[derive(Debug, Default)]
pub struct Watcher {
    seen: HashMap<String, Seen>,
    sent: VecDeque<String>,
    sent_set: HashSet<String>,
}

impl Watcher {
    /// Records the current states without notifying (the daemon just started).
    pub fn prime(&mut self, threads: &[ThreadSummary]) {
        for t in threads {
            self.seen.insert(
                t.id.clone(),
                Seen {
                    kind: run_kind(&t.run_state),
                    started_at_ms: started_at_ms(&t.run_state),
                },
            );
        }
    }

    pub fn forget(&mut self, thread_id: &str) {
        self.seen.remove(thread_id);
    }

    /// The change a thread update calls for, or None. A thread seen for the first time is only
    /// recorded, except when it already waits for the user.
    #[cfg(test)]
    pub fn update(&mut self, t: &ThreadSummary) -> Option<Change> {
        self.update_for(t, false)
    }

    /// [`Self::update`] for a thread that may be a coordinator's sub-agent ([`classify_for`]).
    pub fn update_for(&mut self, t: &ThreadSummary, coordinator_child: bool) -> Option<Change> {
        let after = run_kind(&t.run_state);
        let prev = self.seen.get(&t.id).cloned();
        let started = started_at_ms(&t.run_state).or(prev.as_ref().and_then(|p| p.started_at_ms));
        self.seen.insert(
            t.id.clone(),
            Seen {
                kind: after,
                started_at_ms: started,
            },
        );
        let before = prev.map(|p| p.kind).unwrap_or("unknown");
        if before == after || t.archived_at_ms.is_some() {
            return None;
        }
        let mut alert = classify_for(before, t, coordinator_child);
        if let Some(k) = alert {
            // The same occurrence never alerts twice (a replayed update, a reconnect).
            let id = format!("{}|{}:{}", k.key(&t.id), after, run_id(&t.run_state));
            if !self.first(id) {
                alert = None;
            } else if let RunState::AwaitingInput { request_id, .. } = &t.run_state
                && !self.first(format!("request|{request_id}"))
            {
                alert = None;
            }
        }
        let activity = activity_change(before, after).map(|(e, p)| (e, p, started));
        (alert.is_some() || activity.is_some()).then_some(Change {
            alert,
            activity,
            request: None,
        })
    }

    /// True the first time `id` is seen.
    fn first(&mut self, id: String) -> bool {
        if !self.sent_set.insert(id.clone()) {
            return false;
        }
        self.sent.push_back(id);
        if self.sent.len() > DEDUPE
            && let Some(old) = self.sent.pop_front()
        {
            self.sent_set.remove(&old);
        }
        true
    }

    /// The alert of a request card that did not change the run state of `t`: another request of a
    /// turn that waits already, or a card outside any turn.
    pub fn request_opened(&mut self, t: &ThreadSummary, card: &TurnItemKind) -> Option<Change> {
        let (kind, id) = open_request(card)?;
        if t.archived_at_ms.is_some() || !self.first(format!("request|{id}")) {
            return None;
        }
        Some(Change {
            alert: Some(kind),
            activity: None,
            request: Some(id.into()),
        })
    }
}

// ── Sending ──

fn off_until() -> &'static Mutex<i64> {
    static O: OnceLock<Mutex<i64>> = OnceLock::new();
    O.get_or_init(Default::default)
}

/// True when this daemon pushes alerts to registered phones: linked to an account whose
/// service has an APNs key. The presence snapshot tells the phones, so they leave background
/// alerts to the push instead of notifying twice.
pub fn alerts_active(rt: &FondationRuntime) -> bool {
    let cfg = cloud_relay::state(rt).config();
    cfg.status == "linked"
        && cfg.host_token.is_some()
        && cloud_webhooks::account_info()["push_configured"].as_bool() == Some(true)
        && *off_until().lock() <= now_ms()
}

/// Phone registrations that a push can reach.
pub fn registrations(rt: &FondationRuntime) -> Vec<PhoneRegistration> {
    rt.store
        .list_kv_prefix(REGISTRATION_PREFIX)
        .unwrap_or_default()
        .into_iter()
        .filter_map(|(_, v)| serde_json::from_value::<PhoneRegistration>(v).ok())
        .filter(|r| r.reachable())
        .collect()
}

/// Every request one change calls for, in order: the Live Activity update first, then one
/// alert per group of phones. No alert while the user is at one of the apps.
pub fn plan(
    t: &ThreadSummary,
    change: &Change,
    phones: &[PhoneRegistration],
    presence: &PresenceSnapshot,
    project: &str,
    now_ms: i64,
) -> Vec<Value> {
    let mut out = vec![];
    if let Some((event, phase, started)) = change.activity
        && phones.iter().any(|p| p.reachable() && p.live_activities)
    {
        out.push(activity_request(&t.id, event, phase, started, now_ms));
    }
    if let Some(kind) = change.alert
        && !user_present(presence)
    {
        let mut alerts = alert_requests(kind, t, project, phones, now_ms);
        if let Some(id) = &change.request {
            for a in &mut alerts {
                a["occurrence"] = json!(format!("{}:{id}", kind.wire()));
            }
        }
        out.extend(alerts);
    }
    out
}

/// `POST /v1/hosts/me/push` with the host credential: `(status, body)`.
pub async fn send_request(
    http: &reqwest::Client,
    account_url: &str,
    host_token: &str,
    body: &Value,
) -> Result<(u16, Value), String> {
    let resp = http
        .post(format!("{account_url}/v1/hosts/me/push"))
        .header("Authorization", format!("Host {host_token}"))
        .timeout(std::time::Duration::from_secs(20))
        .json(body)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    let status = resp.status().as_u16();
    Ok((status, resp.json().await.unwrap_or(Value::Null)))
}

async fn deliver(rt: Arc<FondationRuntime>, t: ThreadSummary, change: Change) {
    let phones = registrations(&rt);
    if phones.is_empty() {
        return;
    }
    let project = rt
        .store
        .list_projects()
        .ok()
        .and_then(|ps| ps.into_iter().find(|p| p.id == t.project_id))
        .map(|p| p.name)
        .unwrap_or_default();
    let presence = notice_presence::current();
    if change.alert.is_some() && user_present(&presence) {
        debug!(thread_id = %t.id, "mobile_push_skipped_user_present");
    }
    // A card in a bot's home thread: worded as the bot, with "Go" and "Not now".
    let open = match change.alert {
        Some(PushKind::Approval) => open_card(&rt, &t.id),
        _ => None,
    };
    let card = bot_card(&rt, &t.id, open.as_ref());
    let st = cloud_relay::state(&rt);
    for mut body in plan(&t, &change, &phones, &presence, &project, now_ms()) {
        if let Some(card) = &card {
            card.shape(&mut body);
        }
        shape_category(&mut body, open.as_ref().map(|(id, _)| id.as_str()));
        let cfg = st.config();
        let Some(token) = cfg.host_token.as_deref() else {
            return;
        };
        if cfg.status != "linked" || *off_until().lock() > now_ms() {
            return;
        }
        let mut sent = send_request(st.http(), &cfg.account_url, token, &body).await;
        if matches!(sent, Ok((400, _))) && body.get("category").is_some() {
            without_category(&mut body);
            sent = send_request(st.http(), &cfg.account_url, token, &body).await;
        }
        match sent {
            Ok((503, _)) => {
                *off_until().lock() = now_ms() + OFF_RETRY_MS;
                info!("mobile_push_not_configured");
                return;
            }
            Ok((200, out)) => {
                info!(thread_id = %t.id, kind = %body["kind"], sent = %out["sent"],
                    activities = %out["activities_sent"], "mobile_push_sent");
            }
            Ok((status, _)) => warn!(status, "mobile_push_refused"),
            Err(e) => warn!(error = %e, "mobile_push_unreachable"),
        }
    }
}

/// `t` is a sub-agent of a chat in coordinator mode (#12). Its pushes name the sub-agent; the
/// phone opens the coordinator chat from them.
fn coordinator_child(rt: &FondationRuntime, t: &ThreadSummary) -> bool {
    if t.link_origin.as_deref() != Some(fondation_orchestrator::DELEGATE_ORIGIN) {
        return false;
    }
    let Some(parent) = t.parent_thread_id.as_deref() else {
        return false;
    };
    rt.store
        .load_orchestrator_state()
        .ok()
        .and_then(|s| s.threads.get(parent).map(|p| !p.mode.is_normal()))
        .unwrap_or(false)
}

/// Starts the watcher (from `serve_http`). Cheap when nothing is linked: each change reads the
/// link state and returns.
pub fn spawn(rt: Arc<FondationRuntime>) {
    let mut rx = rt.events_tx.subscribe();
    tokio::spawn(async move {
        let mut w = Watcher::default();
        if let Ok(s) = rt.store.get_shell_snapshot(rt.descriptor()) {
            w.prime(&s.active_threads);
        }
        loop {
            match rx.recv().await {
                Ok((_, DomainEvent::ThreadUpserted(t))) => {
                    if let Some(change) = w.update_for(&t, coordinator_child(&rt, &t)) {
                        let linked = cloud_relay::state(&rt).config().status == "linked";
                        if linked {
                            tokio::spawn(deliver(Arc::clone(&rt), t, change));
                        }
                    }
                }
                Ok((_, DomainEvent::TurnItemUpserted(i))) if open_request(&i.kind).is_some() => {
                    let state = rt.store.load_orchestrator_state().ok();
                    if let Some(t) = state.and_then(|s| s.threads.get(&i.thread_id).cloned())
                        && let Some(change) = w.request_opened(&t, &i.kind)
                        && cloud_relay::state(&rt).config().status == "linked"
                    {
                        tokio::spawn(deliver(Arc::clone(&rt), t, change));
                    }
                }
                Ok((_, DomainEvent::ThreadDeleted { thread_id })) => w.forget(&thread_id),
                // C14: skipped updates may hold an approval or a finished turn. Compare every
                // active thread with what the watcher last saw, so their pushes still go out
                // (the dedupe set keeps an already sent one from going twice).
                Err(RecvError::Lagged(missed)) => {
                    warn!(missed, "mobile_push_events_lagged_resync");
                    let Ok(shell) = rt.store.get_shell_snapshot(rt.descriptor()) else {
                        continue;
                    };
                    let linked = cloud_relay::state(&rt).config().status == "linked";
                    for t in shell.active_threads {
                        let cc = coordinator_child(&rt, &t);
                        if let Some(change) = w.update_for(&t, cc)
                            && linked
                        {
                            tokio::spawn(deliver(Arc::clone(&rt), t, change));
                        }
                    }
                }
                Ok(_) => {}
                Err(RecvError::Closed) => break,
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::notice_presence::DevicePresence;
    use fondation_protocol::{InteractionMode, RuntimeMode};

    fn thread(id: &str, rs: RunState) -> ThreadSummary {
        let mut t: ThreadSummary = serde_json::from_value(json!({
            "id": id, "project_id": "prj_1", "parent_thread_id": null, "link_origin": null,
            "title": "Fix the login bug", "branch": null, "worktree_path": null,
            "provider_instance_id": "codex", "model_id": null,
            "runtime_mode": serde_json::to_value(RuntimeMode::default()).unwrap(),
            "interaction_mode": serde_json::to_value(InteractionMode::default()).unwrap(),
            "run_state": {"kind": "idle"}, "settled_at_ms": null, "snoozed_until_ms": null,
            "last_seq": 0, "pending_approvals": 0, "diff_added": 0, "diff_removed": 0,
            "updated_at_ms": 0
        }))
        .expect("thread summary");
        t.run_state = rs;
        t
    }

    fn running() -> RunState {
        RunState::Running {
            run_id: "run_1".into(),
            started_at_ms: 1_000,
            pending_steers: vec![],
        }
    }

    fn awaiting() -> RunState {
        RunState::AwaitingInput {
            run_id: "run_1".into(),
            request_id: "req_1".into(),
            started_at_ms: 1_000,
            queued_steers: vec![],
        }
    }

    fn completed() -> RunState {
        RunState::Completed {
            run_id: "run_1".into(),
            duration_ms: 5_000,
        }
    }

    fn phone(id: &str) -> PhoneRegistration {
        PhoneRegistration {
            platform: "ios".into(),
            account_device_id: Some(id.into()),
            push: true,
            events: Some(vec![
                "approval".into(),
                "question".into(),
                "failed".into(),
                "finished".into(),
            ]),
            ..Default::default()
        }
    }

    #[test]
    fn classify_follows_the_app_watcher() {
        let mut t = thread("thr_a", completed());
        assert_eq!(classify("running", &t), Some(PushKind::Finished));
        assert_eq!(classify("awaiting_input", &t), Some(PushKind::Finished));
        assert_eq!(classify("idle", &t), None);
        t.request_expired = true;
        assert_eq!(classify("awaiting_input", &t), Some(PushKind::Expired));
        t.request_expired = false;
        t.run_state = RunState::Cancelled {
            run_id: "run_1".into(),
        };
        assert_eq!(classify("running", &t), None, "the user stopped it");
        t.run_state = awaiting();
        assert_eq!(classify("running", &t), Some(PushKind::Question));
        t.pending_approvals = 1;
        t.pending_request_kind = Some("approval".into());
        assert_eq!(classify("running", &t), Some(PushKind::Approval));
        t.pending_request_kind = Some("user_input".into());
        assert_eq!(classify("running", &t), Some(PushKind::Question));
        t.run_state = RunState::Failed {
            run_id: "run_1".into(),
            code: "x".into(),
            message: "secret stack trace".into(),
            pre_turn_checkpoint_id: None,
        };
        assert_eq!(classify("running", &t), Some(PushKind::Failed));
    }

    #[test]
    fn subagents_only_speak_when_waiting() {
        let mut t = thread("thr_child", completed());
        t.parent_thread_id = Some("thr_parent".into());
        assert_eq!(classify("running", &t), None);
        t.run_state = awaiting();
        assert_eq!(classify("running", &t), Some(PushKind::Question));
        // A coordinator's sub-agent also says when it finishes or fails (#12).
        t.run_state = completed();
        assert_eq!(classify_for("running", &t, true), Some(PushKind::Finished));
        t.run_state = awaiting();
        assert_eq!(classify_for("running", &t, true), Some(PushKind::Question));
        // A side chat is a thread of its own.
        t.is_side_chat = true;
        t.run_state = completed();
        assert_eq!(classify("running", &t), Some(PushKind::Finished));
    }

    #[test]
    fn watcher_primes_dedupes_and_tracks_start() {
        let mut w = Watcher::default();
        w.prime(&[thread("thr_a", running())]);
        // Same state: nothing.
        assert_eq!(w.update(&thread("thr_a", running())), None);
        let c = w.update(&thread("thr_a", awaiting())).unwrap();
        assert_eq!(c.alert, Some(PushKind::Question));
        assert_eq!(c.activity, Some(("update", "awaiting_input", Some(1_000))));
        let c = w.update(&thread("thr_a", running())).unwrap();
        assert_eq!(c.alert, None);
        assert_eq!(c.activity, Some(("update", "running", Some(1_000))));
        let c = w.update(&thread("thr_a", completed())).unwrap();
        assert_eq!(c.alert, Some(PushKind::Finished));
        // The start time survives into the final state, which has none.
        assert_eq!(c.activity, Some(("end", "completed", Some(1_000))));
        // A replay of the same occurrence does not alert again.
        w.update(&thread("thr_a", running()));
        let c = w.update(&thread("thr_a", completed())).unwrap();
        assert_eq!(c.alert, None);
        // A thread first seen in a final state is only recorded.
        assert_eq!(w.update(&thread("thr_new", completed())), None);
    }

    /// Each request alerts once: the second of a turn, and one outside any turn, too.
    #[test]
    fn every_request_alerts_once() {
        let card = |id: &str| TurnItemKind::ApprovalRequest {
            request_id: id.into(),
            title: "Allow".into(),
            command: None,
            hook_digest: None,
            subagent_name: None,
            decision: None,
            preview_path: None,
            preview_target: None,
        };
        let mut w = Watcher::default();
        w.prime(&[thread("thr_a", running()), thread("thr_b", completed())]);
        let mut a = thread("thr_a", awaiting());
        a.pending_approvals = 1;
        assert!(w.update(&a).unwrap().alert.is_some());
        assert_eq!(w.request_opened(&a, &card("req_1")), None);
        a.pending_approvals = 2;
        let change = w.request_opened(&a, &card("req_2")).unwrap();
        assert_eq!(
            (change.alert, change.activity),
            (Some(PushKind::Approval), None)
        );
        let nobody = PresenceSnapshot {
            now_ms: 0,
            stale_ms: 0,
            devices: vec![],
            reads: Default::default(),
            remote_push: false,
        };
        let body = &plan(&a, &change, &[phone("p")], &nobody, "P", 0)[0];
        assert_eq!(body["occurrence"], "approval:req_2");
        assert_eq!(w.request_opened(&a, &card("req_2")), None);
        // The turn goes on to wait for the second one: already told.
        a.run_state = running();
        w.update(&a);
        a.run_state = awaiting();
        assert_eq!(w.update(&a).unwrap().alert, None);

        let mut b = thread("thr_b", completed());
        b.pending_approvals = 1;
        assert!(w.request_opened(&b, &card("secapr_1")).is_some());
        let mut done = card("secapr_2");
        if let TurnItemKind::ApprovalRequest { decision, .. } = &mut done {
            *decision = Some(fondation_protocol::ApprovalDecision::ApproveOnce);
        }
        assert_eq!(w.request_opened(&b, &done), None);
        b.archived_at_ms = Some(1);
        assert_eq!(w.request_opened(&b, &card("secapr_3")), None);
    }

    #[test]
    fn phone_preferences_filter_alerts() {
        let mut p = phone("dev_1");
        assert!(p.wants(PushKind::Finished, "prj_1", "thr_a"));
        p.only_when_needed = true;
        assert!(!p.wants(PushKind::Finished, "prj_1", "thr_a"));
        assert!(p.wants(PushKind::Approval, "prj_1", "thr_a"));
        p.events = Some(vec!["question".into()]);
        assert!(!p.wants(PushKind::Approval, "prj_1", "thr_a"));
        assert!(p.wants(PushKind::Question, "prj_1", "thr_a"));
        p.muted_projects = vec!["prj_1".into()];
        assert!(!p.wants(PushKind::Question, "prj_1", "thr_a"));
        p.muted_projects.clear();
        p.muted_threads = vec!["thr_a".into()];
        assert!(!p.wants(PushKind::Question, "prj_1", "thr_a"));
        // Without an account device id or push token, nothing can reach it.
        let mut q = phone("dev_2");
        q.account_device_id = None;
        assert!(!q.wants(PushKind::Approval, "prj_1", "thr_a"));
        let mut r = phone("dev_3");
        r.push = false;
        assert!(!r.reachable());
        // Defaults when the list is missing: everything but finished runs.
        let mut d = phone("dev_4");
        d.events = None;
        assert!(d.wants(PushKind::Failed, "prj_1", "thr_a"));
        assert!(!d.wants(PushKind::Finished, "prj_1", "thr_a"));
    }

    #[test]
    fn quiet_hours_use_the_phone_offset_and_wrap_midnight() {
        let q = QuietHours {
            start: 22 * 60,
            end: 7 * 60,
            utc_offset_minutes: Some(-8 * 60),
        };
        // 06:30 UTC is 22:30 at UTC-8: quiet. 20:00 UTC is 12:00: not quiet.
        assert!(q.contains(6 * 3_600_000 + 30 * 60_000));
        assert!(!q.contains(20 * 3_600_000));
        // 14:00 UTC is 06:00 local: still quiet (wraps midnight).
        assert!(q.contains(14 * 3_600_000));
        let unknown = QuietHours {
            utc_offset_minutes: None,
            ..q
        };
        assert!(!unknown.contains(6 * 3_600_000 + 30 * 60_000));
    }

    #[test]
    fn alerts_are_generic_unless_titles_are_on_and_group_by_text() {
        let t = thread("thr_a", completed());
        let mut titled = phone("dev_titles");
        titled.push_titles = true;
        let mut quiet = phone("dev_quiet");
        quiet.quiet_hours = Some(QuietHours {
            start: 0,
            end: 1439,
            utc_offset_minutes: Some(0),
        });
        let phones = vec![phone("dev_1"), phone("dev_2"), titled, quiet];
        let reqs = alert_requests(PushKind::Finished, &t, "fondation", &phones, 60_000);
        assert_eq!(reqs.len(), 3);
        let generic = &reqs[0];
        assert_eq!(generic["title"], "Turn finished in fondation");
        assert_eq!(generic["body"], "");
        assert_eq!(generic["devices"], json!(["dev_1", "dev_2"]));
        assert_eq!(generic["notice_key"], "finished:thr_a");
        assert_eq!(generic["occurrence"], "completed:run_1");
        assert_eq!(generic["silent"], false);
        assert_eq!(reqs[1]["title"], "Fix the login bug");
        assert_eq!(reqs[1]["body"], "Finished in fondation");
        assert_eq!(reqs[2]["silent"], true);
        // No request carries the thread title unless asked, and never a failure message.
        let mut failed = thread("thr_b", running());
        failed.run_state = RunState::Failed {
            run_id: "r".into(),
            code: "c".into(),
            message: "token=abc leaked".into(),
            pre_turn_checkpoint_id: None,
        };
        let reqs = alert_requests(PushKind::Failed, &failed, "", &[phone("d")], 0);
        let text = reqs[0].to_string();
        assert!(!text.contains("leaked") && !text.contains("Fix the login bug"));
        assert_eq!(reqs[0]["title"], "Turn failed in Fondation");
    }

    /// Each phone reads the reset at its own time; one that never said its offset gets no time.
    #[test]
    fn a_limit_push_says_until_when() {
        let hour = 3_600_000;
        // 1970-01-10 20:00 UTC, reset two hours later.
        let now = 9 * 24 * hour + 20 * hour;
        let mut t = thread("thr_a", running());
        t.run_state = RunState::PausedUsageLimit {
            run_id: "run_1".into(),
            reset_at_ms: now + 2 * hour + 180_000,
            auto_resume: false,
            snoozed: false,
            delivered_steers: vec![],
        };
        let mut pacific = phone("pacific");
        pacific.utc_offset_minutes = Some(-480);
        let mut paris = phone("paris");
        paris.utc_offset_minutes = Some(180);
        paris.hour24 = true;
        paris.push_titles = true;
        let phones = [pacific, paris, phone("old")];
        let reqs = alert_requests(PushKind::Limit, &t, "fondation", &phones, now);
        assert_eq!(reqs.len(), 3);
        assert_eq!(reqs[0]["title"], "Usage limit until 2:03 PM in fondation");
        // Another day for this phone.
        assert_eq!(reqs[1]["title"], "Fix the login bug");
        assert_eq!(
            reqs[1]["body"],
            "Usage limit until Jan 11 at 01:03 in fondation"
        );
        assert_eq!(reqs[2]["title"], "Usage limit reached in fondation");
        // Reset already past: no time.
        let late = alert_requests(
            PushKind::Limit,
            &t,
            "fondation",
            &phones[..1],
            now + 3 * hour,
        );
        assert_eq!(late[0]["title"], "Usage limit reached in fondation");
    }

    /// Approve / Deny on an approval push answer the request it names, never "the latest open".
    #[test]
    fn approval_pushes_name_their_request() {
        let mut a = thread("thr_a", awaiting());
        a.pending_approvals = 1;
        let reqs = alert_requests(PushKind::Approval, &a, "fondation", &[phone("d")], 0);
        assert_eq!(reqs[0]["occurrence"], "approval:req_1");
        let reqs = alert_requests(PushKind::Question, &a, "fondation", &[phone("d")], 0);
        assert_eq!(reqs[0]["occurrence"], "awaiting_input:run_1");
    }

    #[test]
    fn bot_card_pushes_use_the_bot_category_and_the_card_text() {
        let mut a = thread("thr_bot", awaiting());
        a.pending_approvals = 1;
        let card = BotCard {
            bot_name: " Scout ".into(),
            request_id: "botreq_7".into(),
            text: "Open com.apple.TextEdit with com.evil.TextEdit\nsecond line".into(),
        };
        // Titles hidden (the default): generic words, but the buttons and the card id.
        let mut hidden = alert_requests(PushKind::Approval, &a, "fondation", &[phone("d")], 0);
        card.shape(&mut hidden[0]);
        assert_eq!(hidden[0]["title"], "Your bot");
        assert_eq!(hidden[0]["body"], "Needs your approval");
        assert_eq!(hidden[0]["category"], OPEN_CATEGORY);
        assert_eq!(hidden[0]["occurrence"], "card:botreq_7");
        assert!(!hidden[0].to_string().contains("Scout"));

        let mut titled = phone("d");
        titled.push_titles = true;
        let mut reqs = alert_requests(PushKind::Approval, &a, "fondation", &[titled.clone()], 0);
        assert_eq!(reqs.len(), 1);
        card.shape(&mut reqs[0]);
        let r = &reqs[0];
        assert_eq!(r["kind"], "approval");
        assert_eq!(r["category"], "fondation.approval.open");
        assert_eq!(r["title"], "Scout");
        assert_eq!(r["body"], "Open TextEdit with com.evil.TextEdit");
        assert_eq!(r["occurrence"], "card:botreq_7");
        assert_eq!(r["notice_key"], "attention:thr_bot");
        assert_eq!(r["devices"], json!(["d"]));

        // No name, no text: generic words, same category.
        let bare = BotCard {
            bot_name: "".into(),
            request_id: "botreq_8".into(),
            text: " ".into(),
        };
        let mut reqs = alert_requests(PushKind::Approval, &a, "fondation", &[titled], 0);
        bare.shape(&mut reqs[0]);
        assert_eq!(reqs[0]["title"], "Your bot");
        assert_eq!(reqs[0]["body"], "Needs your approval");

        // A Live Activity update is left alone.
        let mut activity = activity_request("thr_bot", "update", "awaiting_input", None, 0);
        let before = activity.clone();
        card.shape(&mut activity);
        assert_eq!(activity, before);
    }

    /// "Allow for this session" is a button of the shared approval category: the alert of a
    /// secret card never uses it, in a chat, outside a turn, or as a bot.
    #[test]
    fn secret_pushes_never_offer_the_session() {
        let alert = |request_id: &str| {
            let mut a = thread("thr_a", awaiting());
            a.pending_approvals = 1;
            if let RunState::AwaitingInput { request_id: id, .. } = &mut a.run_state {
                *id = request_id.into();
            }
            alert_requests(PushKind::Approval, &a, "fondation", &[phone("d")], 0).remove(0)
        };
        for (id, category) in [
            ("secapr_1", "fondation.approval.secret"),
            ("secapr_unlock_1", "fondation.approval.unlock"),
        ] {
            // In a turn. A newer card of another kind changes nothing.
            let mut req = alert(id);
            shape_category(&mut req, Some("req_2"));
            assert_eq!(req["category"], category);
            assert_eq!(req["occurrence"], format!("approval:{id}"));
            // Outside a turn: the alert names no request, the newest open card says which.
            let mut req = alert("");
            shape_category(&mut req, Some(id));
            assert_eq!(req["category"], category);
            assert_eq!(req["occurrence"], format!("approval:{id}"));
            // In a bot's home thread: worded as the bot, without its "Go".
            let mut req = alert(id);
            let card = BotCard {
                bot_name: "Scout".into(),
                request_id: id.into(),
                text: "FakePass is locked".into(),
            };
            card.shape(&mut req);
            shape_category(&mut req, Some(id));
            assert_eq!(req["category"], category);
            assert_eq!(req["occurrence"], format!("card:{id}"));
            // A service that refuses the category: a notice without any button.
            without_category(&mut req);
            assert_eq!(req["kind"], "info");
            assert_eq!(req.get("category"), None);
        }
    }

    /// A push does not hold the whole request: it offers "Open" and "Not now", in a turn or not.
    #[test]
    fn any_other_approval_push_opens_the_request() {
        let mut a = thread("thr_a", awaiting());
        a.pending_approvals = 1;
        let alert = alert_requests(PushKind::Approval, &a, "fondation", &[phone("d")], 0).remove(0);
        for open in [Some("req_1"), Some("secapr_2"), None] {
            let mut req = alert.clone();
            shape_category(&mut req, open);
            assert_eq!(req["category"], "fondation.approval.open", "{open:?}");
            assert_eq!(req["occurrence"], alert["occurrence"]);
            // A service that refuses the category: a notice without any button.
            without_category(&mut req);
            assert_eq!((&req["kind"], req.get("category")), (&json!("info"), None));
        }
        // An alert that is not an approval keeps the buttons of its kind.
        let mut other = alert.clone();
        other["kind"] = json!("question");
        shape_category(&mut other, None);
        assert_eq!(other.get("category"), None);
    }

    #[test]
    fn card_text_shortens_only_apple_bundle_ids() {
        assert_eq!(
            humanize_card_text("Open com.apple.TextEdit"),
            "Open TextEdit"
        );
        assert_eq!(
            humanize_card_text("Click in com.apple.Safari-Tech"),
            "Click in Safari-Tech"
        );
        assert_eq!(
            humanize_card_text("Open com.evil.TextEdit"),
            "Open com.evil.TextEdit"
        );
        assert_eq!(humanize_card_text("Open com.apple."), "Open com.apple.");
        assert_eq!(
            humanize_card_text("Open com.apple.x/y"),
            "Open com.apple.x/y"
        );
        assert_eq!(humanize_card_text("Type  two  spaces"), "Type  two  spaces");
    }

    #[test]
    fn present_user_silences_alerts() {
        let mut s = PresenceSnapshot {
            now_ms: 0,
            stale_ms: 0,
            devices: vec![],
            reads: Default::default(),
            remote_push: false,
        };
        assert!(!user_present(&s));
        s.devices.push(DevicePresence {
            device_id: "mac".into(),
            platform: "macos".into(),
            active: false,
            viewing_thread_id: None,
            at_ms: 0,
        });
        assert!(!user_present(&s));
        s.devices[0].active = true;
        assert!(user_present(&s));
    }

    #[test]
    fn activity_request_uses_reference_date_and_lingers_after_end() {
        let now = 1_800_000_000_000;
        let v = activity_request("thr_a", "end", "completed", Some(now - 60_000), now);
        let cs = &v["activity"]["content_state"];
        assert_eq!(cs["phase"], "completed");
        let started = cs["startedAt"].as_f64().unwrap();
        assert!((started - (1_800_000_000.0 - 60.0 - REFERENCE_DATE_OFFSET_S)).abs() < 0.001);
        assert_eq!(
            v["activity"]["dismiss_at"],
            1_800_000_000 + ACTIVITY_LINGER_S
        );
        assert_eq!(v["thread_id"], "thr_a");
        let u = activity_request("thr_a", "update", "awaiting_input", None, now);
        assert!(u["activity"].get("dismiss_at").is_none());
    }

    #[test]
    fn registration_decodes_the_phone_payload() {
        let r: PhoneRegistration = serde_json::from_value(json!({
            "platform": "ios", "onlyWhenNeeded": true, "events": ["approval"],
            "mutedProjects": ["p"], "quietHours": {"start": 1320, "end": 420, "timeZone": "America/Los_Angeles", "utcOffsetMinutes": -480},
            "accountDeviceId": "dev_x", "pushTitles": true, "push": true, "liveActivities": true
        }))
        .unwrap();
        assert!(r.reachable() && r.only_when_needed && r.push_titles && r.live_activities);
        assert_eq!(r.quiet_hours.unwrap().utc_offset_minutes, Some(-480));
        // An older registration (no push fields) is kept but not reachable.
        let old: PhoneRegistration =
            serde_json::from_value(json!({"platform": "ios", "onlyWhenNeeded": false})).unwrap();
        assert!(!old.reachable());
    }

    /// End to end on the daemon side: run state updates go through the watcher, the plan and
    /// the HTTP call to a fake account service, with the host credential.
    #[tokio::test]
    async fn fan_out_reaches_the_account_service() {
        use axum::extract::State;
        use axum::http::HeaderMap;
        use axum::routing::post;

        type Got = Arc<Mutex<Vec<(String, Value)>>>;
        let got: Got = Arc::default();
        let app = axum::Router::new()
            .route(
                "/v1/hosts/me/push",
                post(
                    |State(g): State<Got>, h: HeaderMap, axum::Json(v): axum::Json<Value>| async move {
                        let auth = h["authorization"].to_str().unwrap_or("").to_string();
                        g.lock().push((auth, v));
                        axum::Json(json!({"sent": 1, "devices": 1}))
                    },
                ),
            )
            .with_state(Arc::clone(&got));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

        let mut live = phone("dev_phone");
        live.live_activities = true;
        let phones = vec![live, phone("dev_ipad")];
        let away = PresenceSnapshot {
            now_ms: 0,
            stale_ms: 0,
            devices: vec![],
            reads: Default::default(),
            remote_push: false,
        };
        let mut w = Watcher::default();
        w.prime(&[thread("thr_a", running())]);
        let http = reqwest::Client::new();
        let mut a = thread("thr_a", awaiting());
        a.pending_approvals = 1;
        for t in [a, thread("thr_a", completed())] {
            let change = w.update(&t).expect("change");
            for body in plan(&t, &change, &phones, &away, "fondation", 1_800_000_000_000) {
                let (status, _) = send_request(&http, &url, "tok_host", &body).await.unwrap();
                assert_eq!(status, 200);
            }
        }
        let got = got.lock().clone();
        // Approval: activity update + one alert for both phones; finished: activity end + alert.
        assert_eq!(got.len(), 4, "{got:?}");
        assert!(got.iter().all(|(auth, _)| auth == "Host tok_host"));
        assert_eq!(got[0].1["activity"]["event"], "update");
        assert_eq!(got[1].1["kind"], "approval");
        assert_eq!(got[1].1["devices"], json!(["dev_phone", "dev_ipad"]));
        assert_eq!(got[1].1["title"], "Approval needed in fondation");
        assert_eq!(got[2].1["activity"]["event"], "end");
        assert_eq!(got[3].1["notice_key"], "finished:thr_a");

        // The user is at the Mac: the Live Activity still moves, no alert.
        let mut present = away.clone();
        present.devices.push(DevicePresence {
            device_id: "mac".into(),
            platform: "macos".into(),
            active: true,
            viewing_thread_id: None,
            at_ms: 0,
        });
        w.update(&thread("thr_a", running()));
        let change = w.update(&thread("thr_a", completed())).unwrap();
        let bodies = plan(
            &thread("thr_a", completed()),
            &change,
            &phones,
            &present,
            "f",
            0,
        );
        assert_eq!(bodies.len(), 1);
        assert!(bodies[0].get("activity").is_some());
    }
}
