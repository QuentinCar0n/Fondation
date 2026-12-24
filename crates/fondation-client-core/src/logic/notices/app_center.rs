//! Answers of the actionable notices (`AppNoticeCenter.swift`) and their shared sources
//! (`AppNoticeSources.swift`). The banner, the inbox, a system notification and Settings all
//! answer through here: an answer runs once, then the notice leaves every surface.
//!
//! The app keeps the code that runs an action. It calls `begin_answer`, asks the owner when a
//! reason comes back, runs the action, and says how it went with `finish_answer`.

use crate::logic::machine_words::machine_word;
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;

use super::app_notice::{
    ALWAYS_ALLOW, APPROVE, AppNotice, AppNoticeKind, AppNoticeSource, AppNoticeState, Book, DENY,
    PostResult, RETRY, action_of_button, app_notice_id,
};
use super::center::SystemNotice;
use crate::logic::calls::DaemonCalls;

/// Poll the devices of the account this often, while signed in and approved.
pub const ACCOUNT_POLL_MS: u32 = 15_000;
/// A connection lost for less than this is not worth a notice.
pub const CONNECTION_LOST_MS: u32 = 4_000;

/// What the app does after a change.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct AppNoticeEffects {
    /// Show this system notification, and vibrate.
    pub deliver: Option<SystemNotice>,
    /// Take these system notifications back.
    pub withdraw: Vec<String>,
    /// The user answered from a system notification before the notice came: answer now.
    pub early_action: Option<String>,
    /// Call `expire` then (Unix ms).
    pub next_expiry_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum AnswerStep {
    /// Answered already, being answered, or gone.
    Nothing,
    /// Nothing to run: the notice only closes.
    Closed { effects: AppNoticeEffects },
    /// Run the action, then `finish_answer`. With `confirm`, first ask the owner ("... to <confirm>");
    /// refused: `answer_not_confirmed`, and run nothing.
    Run { confirm: Option<String> },
}

/// What a click on a system notification does.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum SystemResponse {
    Nothing,
    /// Bring the app to the front with the inbox open.
    OpenInbox,
    Answer {
        action: String,
    },
}

#[derive(Default)]
struct Inner {
    book: Book,
    /// Notices whose action the app can run.
    handled: HashSet<String>,
    answering: HashSet<String>,
    errors: HashMap<String, String>,
    early: HashMap<String, String>,
}

impl Inner {
    fn effects(&self) -> AppNoticeEffects {
        AppNoticeEffects {
            next_expiry_ms: self.book.next_expiry(),
            ..Default::default()
        }
    }

    fn finish(&mut self, ids: Vec<String>) -> AppNoticeEffects {
        for id in &ids {
            self.handled.remove(id);
            self.errors.remove(id);
        }
        AppNoticeEffects {
            withdraw: ids,
            ..self.effects()
        }
    }

    fn resolve(
        &mut self,
        id: &str,
        state: AppNoticeState,
        outcome: Option<&str>,
        now: i64,
    ) -> AppNoticeEffects {
        if self.book.resolve(id, state, outcome, now) {
            self.finish(vec![id.into()])
        } else {
            self.effects()
        }
    }
}

/// The actionable notices of the app. Nothing is kept on disk: the sources post again.
#[derive(Default, uniffi::Object)]
pub struct AppNoticeCenter {
    inner: Mutex<Inner>,
}

impl AppNoticeCenter {
    fn inner(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl AppNoticeCenter {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    /// Notices that wait, newest first.
    pub fn pending(&self) -> Vec<AppNotice> {
        self.inner().book.list(true)
    }

    /// Answered or expired, newest first by when they ended.
    pub fn recent(&self) -> Vec<AppNotice> {
        self.inner().book.list(false)
    }

    /// Oldest first: the first one shows.
    pub fn banners(&self) -> Vec<AppNotice> {
        self.inner().book.banners()
    }

    /// The badge of the bell. `open_requests`: length of `NoticeCenter::open_requests`.
    pub fn needs_you_count(&self, open_requests: u32) -> u32 {
        let inner = self.inner();
        let waiting = inner.book.notices.iter().filter(|n| n.needs_answer());
        waiting.count() as u32 + open_requests
    }

    /// Why the last answer of a notice did not go through.
    pub fn answer_error(&self, id: &str) -> Option<String> {
        self.inner().errors.get(id).cloned()
    }

    pub fn is_answering(&self, id: &str) -> bool {
        self.inner().answering.contains(id)
    }

    /// Posts or refreshes a notice. `runs_actions`: the app has something to run for its buttons.
    pub fn post(&self, notice: AppNotice, runs_actions: bool) -> AppNoticeEffects {
        let mut inner = self.inner();
        let id = notice.id.clone();
        let deliver = (notice.alert && notice.pending()).then(|| notice.system());
        let result = inner.book.post(notice);
        if runs_actions && inner.book.is_pending(&id) {
            inner.handled.insert(id.clone());
        }
        AppNoticeEffects {
            deliver: deliver.filter(|_| result == PostResult::New),
            early_action: inner.early.remove(&id),
            ..inner.effects()
        }
    }

    /// The request ended without an answer here.
    pub fn withdraw(&self, id: &str, expired: bool, now_ms: i64) -> AppNoticeEffects {
        let state = if expired {
            AppNoticeState::Expired
        } else {
            AppNoticeState::Resolved
        };
        self.inner().resolve(id, state, None, now_ms)
    }

    /// Answered by another path with this action: Recent says what was chosen.
    pub fn resolve(&self, id: &str, outcome: &str, now_ms: i64) -> AppNoticeEffects {
        self.inner()
            .resolve(id, AppNoticeState::Resolved, Some(outcome), now_ms)
    }

    pub fn begin_answer(&self, id: &str, action: &str, now_ms: i64) -> AnswerStep {
        let mut inner = self.inner();
        let Some(n) = inner.book.notice(id).filter(|n| n.pending()) else {
            return AnswerStep::Nothing;
        };
        let confirm = owner_confirmation_reason(n.kind, action, n.source.clone());
        if inner.answering.contains(id) {
            return AnswerStep::Nothing;
        }
        if !inner.handled.contains(id) {
            let state = AppNoticeState::Resolved;
            let effects = inner.resolve(id, state, Some(action), now_ms);
            return AnswerStep::Closed { effects };
        }
        inner.answering.insert(id.into());
        inner.errors.remove(id);
        AnswerStep::Run { confirm }
    }

    pub fn answer_not_confirmed(&self, id: &str) {
        let mut inner = self.inner();
        inner.answering.remove(id);
        let text = "Not confirmed. Nothing was sent.";
        inner.errors.insert(id.into(), text.into());
    }

    /// `went_through`: the notice resolves. Otherwise it stays, with an error, except after Retry:
    /// that one closes when the condition clears.
    pub fn finish_answer(
        &self,
        id: &str,
        action: &str,
        went_through: bool,
        now_ms: i64,
    ) -> AppNoticeEffects {
        let mut inner = self.inner();
        inner.answering.remove(id);
        if went_through {
            return inner.resolve(id, AppNoticeState::Resolved, Some(action), now_ms);
        }
        if inner.book.is_pending(id) && action != RETRY {
            let text = "That did not go through. Try again.";
            inner.errors.insert(id.into(), text.into());
        }
        inner.effects()
    }

    /// Whether a button of Settings must answer through the notice (`begin_answer`). Otherwise
    /// it runs its own call, after `owner_confirmation_reason`.
    pub fn answers_through_notice(&self, id: &str) -> bool {
        let inner = self.inner();
        inner.book.is_pending(id) && inner.handled.contains(id)
    }

    /// `button`: identifier of the button, `None` for a plain click. A notification that was
    /// swiped away calls nothing. An answer to a notice not posted yet waits for it.
    pub fn system_response(&self, id: &str, button: Option<String>) -> SystemResponse {
        let mut inner = self.inner();
        let action = button.as_deref().and_then(action_of_button);
        match action {
            None | Some(ALWAYS_ALLOW) => SystemResponse::OpenInbox,
            Some(action) if inner.book.notice(id).is_none() => {
                inner.early.insert(id.into(), action.into());
                SystemResponse::Nothing
            }
            Some(action) => SystemResponse::Answer {
                action: action.into(),
            },
        }
    }

    pub fn expire(&self, now_ms: i64) -> AppNoticeEffects {
        let mut inner = self.inner();
        let gone = inner.book.expire(now_ms);
        inner.finish(gone)
    }

    /// Closes the banner; the notice stays in the inbox.
    pub fn hide_banner(&self, id: &str) {
        self.inner().book.hide_banner(id);
    }

    /// Removes one recent notice, or all of them with `None`.
    pub fn remove_recent(&self, id: Option<String>) {
        self.inner().book.remove_recent(id.as_deref());
    }
}

/// Why an answer needs the owner's confirmation; `None` when it does not.
#[uniffi::export]
pub fn owner_confirmation_reason(
    kind: AppNoticeKind,
    action: &str,
    source: Option<String>,
) -> Option<String> {
    let who = source
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "this device".into());
    match (action, kind) {
        (ALWAYS_ALLOW, _) => Some(format!(
            "always allow {who} to control this {mac}",
            mac = machine_word(None)
        )),
        (APPROVE, AppNoticeKind::DeviceApproval) => {
            Some(format!("approve {who} on your Fondation account"))
        }
        (APPROVE, AppNoticeKind::PairingRequest) => Some(format!(
            "approve {who} to connect to this {mac}",
            mac = machine_word(None)
        )),
        _ => None,
    }
}

/// A device that waits to join the account.
#[uniffi::export]
pub fn account_device_notice(
    device_id: &str,
    name: String,
    approval_code: &str,
    created_at_ms: i64,
) -> AppNotice {
    AppNotice {
        body: format!("Approve only if it shows code {approval_code}."),
        ..AppNotice::new(
            app_notice_id(AppNoticeSource::AccountDevice, device_id),
            AppNoticeKind::DeviceApproval,
            format!("{name} wants to join your Fondation account"),
            created_at_ms,
        )
    }
    .from(name)
}

/// The connection to the machine, lost for `CONNECTION_LOST_MS`. Back: `withdraw` its id.
#[uniffi::export]
pub fn connection_lost_notice(machine: String, now_ms: i64) -> AppNotice {
    AppNotice {
        body: "Fondation reconnects on its own.".into(),
        alert: false,
        ..AppNotice::new(
            app_notice_id(AppNoticeSource::Connection, "current"),
            AppNoticeKind::Connection,
            format!("{machine} is unreachable"),
            now_ms,
        )
    }
    .from(machine)
}

impl AppNotice {
    fn from(self, source: String) -> Self {
        AppNotice {
            source: Some(source),
            ..self
        }
    }
}

#[derive(Deserialize)]
struct PairRequest {
    id: String,
    device: String,
    verification_code: String,
    remaining_ms: i64,
}

#[derive(Deserialize)]
struct PairList {
    requests: Vec<PairRequest>,
}

/// The notices of an answer of `GET /api/pair/requests` (long poll, else every 3 s); `None` when
/// it is not readable. Withdraw the ones posted before that are not in it.
#[uniffi::export]
pub fn pair_request_notices(
    answer_json: &str,
    machine: &str,
    now_ms: i64,
) -> Option<Vec<AppNotice>> {
    let list: PairList = serde_json::from_str(answer_json).ok()?;
    let notice = |r: PairRequest| {
        AppNotice {
            body: format!("Approve only if it shows code {}.", r.verification_code),
            expires_at_ms: Some(now_ms + r.remaining_ms.max(1_000)),
            ..AppNotice::new(
                app_notice_id(AppNoticeSource::PairRequest, &r.id),
                AppNoticeKind::PairingRequest,
                format!("{} wants to connect to {machine}", r.device),
                now_ms,
            )
        }
        .from(r.device)
    };
    Some(list.requests.into_iter().map(notice).collect())
}

/// Answers a pair request. False when it did not go through.
pub async fn decide_pair(calls: &dyn DaemonCalls, request_id: &str, action: &str) -> bool {
    if action != APPROVE && action != DENY {
        return false;
    }
    let path = format!("/api/pair/requests/{request_id}/{action}");
    calls.call("POST", path, None, 60_000).await.status == 200
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;

    const RUN: AnswerStep = AnswerStep::Run { confirm: None };

    fn notice(id: &str, kind: AppNoticeKind) -> AppNotice {
        AppNotice::new(id, kind, "x", 0)
    }

    #[test]
    fn answer_resolves_everywhere_once() {
        let c = AppNoticeCenter::new();
        let e = c.post(notice("bot:1", AppNoticeKind::BotApproval), true);
        assert_eq!(e.deliver.unwrap().id, "bot:1");
        assert_eq!((c.needs_you_count(0), c.needs_you_count(2)), (1, 3));
        assert_eq!(c.begin_answer("bot:1", "approve", 1), RUN);
        // Two surfaces tapped together.
        assert_eq!(c.begin_answer("bot:1", "deny", 1), AnswerStep::Nothing);
        assert!(c.is_answering("bot:1"));
        assert_eq!(
            c.finish_answer("bot:1", "approve", true, 2).withdraw,
            ["bot:1"]
        );
        assert_eq!(c.begin_answer("bot:1", "deny", 3), AnswerStep::Nothing);
        assert_eq!(c.needs_you_count(0), 0);
        assert_eq!(c.recent()[0].outcome.as_deref(), Some("approve"));
    }

    #[test]
    fn failed_answer_stays_pending_with_error() {
        let c = AppNoticeCenter::new();
        c.post(notice("pair:1", AppNoticeKind::PairingRequest), true);
        let confirm = Some("approve this device to connect to this Mac".into());
        assert_eq!(
            c.begin_answer("pair:1", "approve", 0),
            AnswerStep::Run { confirm }
        );
        c.finish_answer("pair:1", "approve", false, 0);
        assert_eq!(c.pending().len(), 1);
        assert_eq!(
            c.answer_error("pair:1").as_deref(),
            Some("That did not go through. Try again.")
        );
        c.begin_answer("pair:1", "approve", 0);
        assert_eq!(c.answer_error("pair:1"), None);
        c.answer_not_confirmed("pair:1");
        assert_eq!(
            c.answer_error("pair:1").as_deref(),
            Some("Not confirmed. Nothing was sent.")
        );
        assert!(!c.is_answering("pair:1"));
    }

    #[test]
    fn retry_is_not_a_failure() {
        let c = AppNoticeCenter::new();
        let e = c.post(connection_lost_notice("Studio".into(), 0), true);
        assert_eq!(e.deliver, None);
        assert_eq!(c.begin_answer("connection:current", "retry", 0), RUN);
        c.finish_answer("connection:current", "retry", false, 0);
        assert_eq!(
            (c.answer_error("connection:current"), c.pending().len()),
            (None, 1)
        );
        c.withdraw("connection:current", false, 5);
        let label = super::super::app_notice::app_notice_outcome(&c.recent()[0]);
        assert_eq!(label.as_deref(), Some("Back online"));
    }

    #[test]
    fn system_response_before_post_runs_on_post() {
        let c = AppNoticeCenter::new();
        let deny = || Some("fondation.notice.action.deny".to_string());
        assert_eq!(
            c.system_response("device:9", deny()),
            SystemResponse::Nothing
        );
        let e = c.post(notice("device:9", AppNoticeKind::DeviceApproval), true);
        assert_eq!(e.early_action.as_deref(), Some("deny"));
        let answer = SystemResponse::Answer {
            action: "deny".into(),
        };
        assert_eq!(c.system_response("device:9", deny()), answer);
        assert_eq!(
            c.post(notice("device:9", AppNoticeKind::DeviceApproval), true)
                .early_action,
            None
        );
    }

    #[test]
    fn plain_tap_and_always_allow_open_the_inbox() {
        let c = AppNoticeCenter::new();
        c.post(
            notice("desktop:1", AppNoticeKind::RemoteDesktopConsent),
            true,
        );
        for button in [
            None,
            Some("fondation.notice.action.alwaysAllow".to_string()),
        ] {
            assert_eq!(
                c.system_response("desktop:1", button),
                SystemResponse::OpenInbox
            );
        }
        assert_eq!(c.pending().len(), 1);
    }

    #[test]
    fn withdraw_by_the_source() {
        let c = AppNoticeCenter::new();
        c.post(notice("pair:2", AppNoticeKind::PairingRequest), true);
        assert_eq!(c.withdraw("pair:2", false, 0).withdraw, ["pair:2"]);
        assert!(c.withdraw("pair:2", false, 0).withdraw.is_empty());
        assert!(c.pending().is_empty());
    }

    #[test]
    fn settings_answer_goes_through_the_notice() {
        let c = AppNoticeCenter::new();
        c.post(notice("device:3", AppNoticeKind::DeviceApproval), true);
        assert!(c.answers_through_notice("device:3"));
        assert!(!c.answers_through_notice("device:4"));
        c.resolve("device:3", "approve", 0);
        assert!(!c.answers_through_notice("device:3"));
    }

    #[test]
    fn a_notice_without_code_only_closes() {
        let c = AppNoticeCenter::new();
        c.post(notice("run:1", AppNoticeKind::RunFinished), false);
        assert!(matches!(
            c.begin_answer("run:1", "open", 0),
            AnswerStep::Closed { .. }
        ));
        assert!(c.pending().is_empty());
    }

    #[test]
    fn owner_confirms_devices_and_always_allow() {
        let r = |k, a: &str| owner_confirmation_reason(k, a, Some("Pixel".into()));
        use AppNoticeKind::*;
        assert_eq!(
            r(RemoteDesktopConsent, "alwaysAllow").as_deref(),
            Some("always allow Pixel to control this Mac")
        );
        assert_eq!(
            r(DeviceApproval, "approve").as_deref(),
            Some("approve Pixel on your Fondation account")
        );
        assert_eq!(
            (r(DeviceApproval, "deny"), r(BotApproval, "approve")),
            (None, None)
        );
    }

    #[tokio::test]
    async fn pair_requests_become_notices() {
        let json = r#"{"requests":[{"id":"r1","device":"Pixel 9","verification_code":"120-554","remaining_ms":90000},
            {"id":"r2","device":"Tab","verification_code":"1","remaining_ms":-5}]}"#;
        let n = pair_request_notices(json, "Studio", 1_000).unwrap();
        assert_eq!(
            (n[0].id.as_str(), n[0].title.as_str()),
            ("pair:r1", "Pixel 9 wants to connect to Studio")
        );
        assert_eq!(n[0].body, "Approve only if it shows code 120-554.");
        assert_eq!(
            (n[0].expires_at_ms, n[1].expires_at_ms),
            (Some(91_000), Some(2_000))
        );
        assert_eq!(pair_request_notices("no", "Studio", 0), None);
        let c = AppNoticeCenter::new();
        assert_eq!(c.post(n[1].clone(), true).next_expiry_ms, Some(2_000));
        assert_eq!(c.expire(2_000).withdraw, ["pair:r2"]);

        let calls = Script::new([
            ("POST /api/pair/requests/r1/approve", 200, String::new()),
            ("POST /api/pair/requests/r1/deny", 404, String::new()),
        ]);
        assert!(decide_pair(&calls, "r1", "approve").await);
        assert!(!decide_pair(&calls, "r1", "deny").await);
        assert!(!decide_pair(&calls, "r1", "open").await);
        calls.done();
        let d = account_device_notice("d1", "iPad".into(), "482-913", 5);
        assert_eq!(
            (d.id.as_str(), d.source.as_deref()),
            ("device:d1", Some("iPad"))
        );
        assert_eq!(d.title, "iPad wants to join your Fondation account");
    }
}
