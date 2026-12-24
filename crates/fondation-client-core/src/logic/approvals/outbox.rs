//! Answers sent from a notification (APPLOGIC-002, `ApprovalNotification.swift`,
//! `MobileApprovalOutbox.swift`). The answer is kept first, then sent until the machine confirms
//! it, with one key for every try, and the user always reads what became of it.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::time::Instant;

use super::ItemKind;
use super::verbs::{ApprovalDecisionValue, ApprovalScope, approval_trace};
use crate::cache::now_ms;
use crate::logic::calls::DaemonCalls;
use crate::logic::composer::new_key;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift;

const BUCKET: &str = "approvalOutbox";
/// An older answer is not sent any more: the user is told to open the app.
const MAX_AGE_MS: i64 = 12 * 3600 * 1000;
/// Quick tries after a tap, before the user reads that the answer waits.
const QUICK: Duration = Duration::from_secs(12);
/// Then tries this often while the system leaves the app some time.
pub const BACKGROUND_EVERY_MS: u32 = 4_000;
/// Time to ask of the system for one answer.
pub const BACKGROUND_TIME_MS: u32 = 28_000;

/// A tap on a notification.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NotificationAnswer {
    pub thread_id: String,
    pub request_id: String,
    pub choice: ApprovalScope,
    pub is_bot: bool,
    /// The notification that asked: the result takes its place.
    pub notification_id: String,
    /// Notice to mark read once answered.
    pub notice_key: Option<String>,
    /// What is answered, in short (`approval_short_summary`).
    pub summary: String,
    /// Name of the machine, for the texts.
    pub machine: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Pending {
    /// Also the key of the command: the same answer sent twice counts once.
    id: String,
    thread_id: String,
    request_id: String,
    choice: ApprovalScope,
    is_bot: bool,
    notification_id: String,
    notice_key: Option<String>,
    summary: String,
    machine: String,
    /// Where the thread lives: another machine never gets the answer.
    host: String,
    created_at_ms: i64,
    attempts: u32,
    next_attempt_at_ms: i64,
}

/// What one try gave.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AnswerOutcome {
    /// Taken, or the request already holds this answer.
    Confirmed,
    /// Answered otherwise: nothing was sent.
    AlreadyAnswered,
    /// Refused for good.
    Refused,
    Retry,
}

/// From the status of the command; 0: no answer.
pub fn dispatch_outcome(status: u16) -> AnswerOutcome {
    match status {
        200..300 => AnswerOutcome::Confirmed,
        408 | 429 => AnswerOutcome::Retry,
        400..500 => AnswerOutcome::Refused,
        _ => AnswerOutcome::Retry,
    }
}

/// The request is closed: our own answer landed when its decision is the one we chose.
pub fn closed_outcome(approves: Option<bool>, choice: ApprovalScope) -> AnswerOutcome {
    if approves == Some(choice.approves()) {
        AnswerOutcome::Confirmed
    } else {
        AnswerOutcome::AlreadyAnswered
    }
}

/// Wait before the next try (ms): 2, 5, 10, 20, 30, then 60 s.
fn backoff_ms(attempts: u32) -> i64 {
    match attempts {
        1 => 2_000,
        2 => 5_000,
        3 => 10_000,
        4 => 20_000,
        5 => 30_000,
        _ => 60_000,
    }
}

/// The notification that takes the place of the one that asked, posted quietly.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AnswerResult {
    pub notification_id: String,
    pub thread_id: String,
    pub title: String,
    pub body: String,
    /// Take it away after this time, unless a newer approval uses its id; `None`: it stays.
    pub remove_after_ms: Option<u32>,
    /// Notice to mark read.
    pub read_notice_key: Option<String>,
    /// Mark every notice of the thread read on this device.
    pub read_thread: bool,
    /// The answer is still on its way: call `flush` again, at `next_attempt_at_ms` at the
    /// latest.
    pub waiting: bool,
    /// The raw `kind` of the bot's card that was allowed: it counts towards "Always allow".
    pub allowed_bot_card: Option<String>,
}

enum End {
    Outcome(AnswerOutcome),
    Queued,
    Expired,
}

fn result(a: &Pending, end: End, allowed_bot_card: Option<String>) -> AnswerResult {
    let short = |word: &str| {
        if a.summary.is_empty() {
            word.to_string()
        } else {
            format!("{word} · {}", a.summary)
        }
    };
    let trace = || approval_trace(Some(a.choice), a.summary.clone());
    let m = &a.machine;
    let (title, body, remove_after_ms, answered) = match end {
        End::Outcome(AnswerOutcome::Confirmed) => {
            (trace(), format!("Sent to {m}."), Some(4_000), true)
        }
        End::Outcome(AnswerOutcome::AlreadyAnswered) => (
            short("Already answered"),
            "Nothing was sent.".into(),
            Some(6_000),
            true,
        ),
        End::Outcome(AnswerOutcome::Refused) => (
            short("Not sent"),
            format!("{m} did not take the answer. Open Fondation to answer."),
            None,
            false,
        ),
        End::Outcome(AnswerOutcome::Retry) | End::Queued => (
            trace(),
            format!("Answer will be sent when {m} is back."),
            None,
            false,
        ),
        End::Expired => (
            short("Not sent"),
            format!("{m} stayed out of reach. Open Fondation to answer."),
            None,
            false,
        ),
    };
    let confirmed = remove_after_ms == Some(4_000);
    AnswerResult {
        notification_id: a.notification_id.clone(),
        thread_id: a.thread_id.clone(),
        title,
        body,
        remove_after_ms,
        read_notice_key: a.notice_key.clone().filter(|_| answered),
        read_thread: confirmed,
        waiting: matches!(end, End::Queued),
        allowed_bot_card,
    }
}

/// The answers of the device that wait for a machine. One for the app.
pub struct ApprovalOutbox {
    state: Arc<DeviceState>,
    sending: Mutex<HashSet<String>>,
}

/// Frees the id of a try that ends or is dropped.
struct Sending<'a> {
    outbox: &'a ApprovalOutbox,
    id: String,
}

impl Drop for Sending<'_> {
    fn drop(&mut self) {
        self.outbox.sending().remove(&self.id);
    }
}

impl ApprovalOutbox {
    pub fn new(state: Arc<DeviceState>) -> Self {
        ApprovalOutbox {
            state,
            sending: Mutex::default(),
        }
    }

    fn sending(&self) -> MutexGuard<'_, HashSet<String>> {
        self.sending.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// Oldest first.
    fn items(&self) -> Vec<Pending> {
        let mut all: Vec<Pending> = self
            .state
            .all(BUCKET)
            .into_values()
            .filter_map(|v| serde_json::from_value(v).ok())
            .collect();
        all.sort_by_key(|a| a.created_at_ms);
        all
    }

    fn item(&self, id: &str) -> Option<Pending> {
        serde_json::from_value(self.state.get(BUCKET, id)?).ok()
    }

    fn save(&self, a: &Pending) {
        if let Err(e) = self.state.put(BUCKET, &a.id, json!(a)) {
            tracing::error!("approval outbox: {e}");
        }
    }

    fn remove(&self, id: &str) {
        if let Err(e) = self.state.delete(BUCKET, id) {
            tracing::error!("approval outbox: {e}");
        }
    }

    pub fn is_empty(&self) -> bool {
        self.items().is_empty()
    }

    /// When to call `flush` next (Unix ms); `None` when nothing waits.
    pub fn next_attempt_at_ms(&self) -> Option<i64> {
        self.items().iter().map(|a| a.next_attempt_at_ms).min()
    }

    /// Keeps a tap; a newer one on the same request takes its place.
    fn add(&self, host: &str, a: NotificationAnswer, now: i64) -> Result<Pending, StateError> {
        let new = Pending {
            id: new_key(),
            thread_id: a.thread_id,
            request_id: a.request_id,
            choice: a.choice,
            is_bot: a.is_bot,
            notification_id: a.notification_id,
            notice_key: a.notice_key,
            summary: a.summary,
            machine: a.machine,
            host: host.into(),
            created_at_ms: now,
            attempts: 0,
            next_attempt_at_ms: now,
        };
        let mut changes: Vec<_> = self
            .items()
            .into_iter()
            .filter(|o| o.thread_id == new.thread_id && o.request_id == new.request_id)
            .map(|o| (o.id, None))
            .collect();
        changes.push((new.id.clone(), Some(json!(new))));
        self.state.write(BUCKET, changes)?;
        Ok(new)
    }

    /// A tap on Allow or Not now: kept, then tried for about 12 s. The result to post at once;
    /// when `waiting`, go on with `flush(all_due)` every 4 s while the system leaves time. An
    /// error: the answer is not kept, tell the user to open the app. `None`: nothing to post, a
    /// `flush` meanwhile sent this answer and has its result, or a newer tap took its place.
    pub async fn answer(
        &self,
        calls: &dyn DaemonCalls,
        host: &str,
        answer: NotificationAnswer,
    ) -> Result<Option<AnswerResult>, StateError> {
        let a = self.add(host, answer, now_ms())?;
        let start = Instant::now();
        let mut attempt = 0;
        while start.elapsed() < QUICK {
            if attempt > 0 {
                tokio::time::sleep(Duration::from_millis(1500 * attempt)).await;
            }
            attempt += 1;
            if let Some(done) = self.send(calls, &a.id).await {
                return Ok(Some(done));
            }
            if self.item(&a.id).is_none() {
                return Ok(None);
            }
        }
        let still = self.item(&a.id);
        Ok(still.map(|a| result(&a, End::Queued, None)))
    }

    /// Sends what is due to a machine and answers the results to post. `all_due`: the network is
    /// back, the app woke, or a background refresh runs.
    pub async fn flush(
        &self,
        calls: &dyn DaemonCalls,
        host: &str,
        all_due: bool,
    ) -> Vec<AnswerResult> {
        let now = now_ms();
        let (old, live): (Vec<_>, Vec<_>) = self
            .items()
            .into_iter()
            .partition(|a| now - a.created_at_ms > MAX_AGE_MS);
        let mut out = Vec::new();
        for a in old {
            self.remove(&a.id);
            out.push(result(&a, End::Expired, None));
        }
        for a in live {
            if a.host == host && (all_due || a.next_attempt_at_ms <= now) {
                out.extend(self.send(calls, &a.id).await);
            }
        }
        out
    }

    /// One try. `None`: it is tried again later.
    async fn send(&self, calls: &dyn DaemonCalls, id: &str) -> Option<AnswerResult> {
        if !self.sending().insert(id.into()) {
            return None;
        }
        let _sending = Sending {
            outbox: self,
            id: id.into(),
        };
        // Replaced by a newer tap.
        let a = self.item(id)?;
        let (outcome, card) = attempt(calls, &a).await;
        if outcome == AnswerOutcome::Retry {
            if let Some(mut a) = self.item(id) {
                a.attempts += 1;
                a.next_attempt_at_ms = now_ms() + backoff_ms(a.attempts);
                self.save(&a);
            }
            return None;
        }
        self.remove(id);
        Some(result(&a, End::Outcome(outcome), card))
    }
}

/// Reads the card first: one already decided is not answered again.
async fn attempt(calls: &dyn DaemonCalls, a: &Pending) -> (AnswerOutcome, Option<String>) {
    let path = format!("/api/threads/{}", a.thread_id);
    let page = calls.call("GET", path, None, 6_000).await;
    let items = (page.status == 200)
        .then(|| swift::json_object(&page.body))
        .flatten()
        .and_then(|p| Some(p.get("items")?.as_array()?.clone()));
    let Some(items) = items else {
        return (AnswerOutcome::Retry, None);
    };
    let asked: Vec<(&Value, ItemKind)> = items
        .iter()
        .filter_map(|i| Some((i.get("kind")?, ItemKind::of(i.get("kind")?)?)))
        .filter(|(_, k)| k.str("request_id") == Some(&a.request_id))
        .collect();
    let open = asked
        .iter()
        .find(|(_, k)| k.is("approval_request"))
        .filter(|(_, k)| k.decision().is_none());
    let Some((raw, _)) = open else {
        let decided = asked.first().and_then(|(_, k)| k.decision());
        let approves = decided.and_then(|d| Some(d.scope()?.approves()));
        let outcome = closed_outcome(approves, a.choice);
        let raw = asked.first().map(|(raw, _)| *raw);
        return (outcome, raw.and_then(|r| allowed_card(a, outcome, r)));
    };
    let decision = match a.choice {
        ApprovalScope::Once => ApprovalDecisionValue::ApproveOnce,
        ApprovalScope::Session => ApprovalDecisionValue::ApproveSession,
        ApprovalScope::Decline => ApprovalDecisionValue::Deny { feedback: None },
    };
    let body = json!({
        "idempotency_key": a.id,
        "command": {
            "type": "respond_approval",
            "thread_id": a.thread_id,
            "request_id": a.request_id,
            "decision": decision.to_json(),
        },
    });
    let sent = calls
        .call(
            "POST",
            "/api/dispatch".into(),
            Some(body.to_string()),
            8_000,
        )
        .await;
    let outcome = dispatch_outcome(sent.status);
    (outcome, allowed_card(a, outcome, raw))
}

fn allowed_card(a: &Pending, outcome: AnswerOutcome, raw: &Value) -> Option<String> {
    (a.is_bot && a.choice.approves() && outcome == AnswerOutcome::Confirmed)
        .then(|| raw.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;

    const PAGE: &str = "GET /api/threads/thr_1";
    const DISPATCH: &str = "POST /api/dispatch";
    const HOST: &str = "http://mac";

    fn tap(request: &str, choice: ApprovalScope) -> NotificationAnswer {
        NotificationAnswer {
            thread_id: "thr_1".into(),
            request_id: request.into(),
            choice,
            is_bot: false,
            notification_id: "n1".into(),
            notice_key: Some("attention:thr_1".into()),
            summary: "git push".into(),
            machine: "MacBook Pro".into(),
        }
    }
    fn page(decision: Value) -> String {
        json!({"items": [{"kind": {"type": "other"}}, {"kind":
            {"type":"approval_request","request_id":"req_1","decision":decision}}]})
        .to_string()
    }
    fn outbox() -> (Arc<DeviceState>, ApprovalOutbox) {
        let d = DeviceState::in_memory();
        (d.clone(), ApprovalOutbox::new(d))
    }

    #[test]
    fn outcomes_of_a_status() {
        use AnswerOutcome::*;
        for (status, outcome) in [
            (0, Retry),
            (204, Confirmed),
            (503, Retry),
            (429, Retry),
            (408, Retry),
            (409, Refused),
            (302, Retry),
        ] {
            assert_eq!(dispatch_outcome(status), outcome, "{status}");
        }
    }

    #[test]
    fn closed_request_keeps_our_own_answer() {
        use AnswerOutcome::*;
        assert_eq!(closed_outcome(Some(true), ApprovalScope::Once), Confirmed);
        assert_eq!(
            closed_outcome(Some(false), ApprovalScope::Once),
            AlreadyAnswered
        );
        assert_eq!(
            closed_outcome(None, ApprovalScope::Decline),
            AlreadyAnswered
        );
    }

    #[tokio::test]
    async fn an_answer_is_confirmed_and_clears_its_notice() {
        let (_, o) = outbox();
        let calls = Script::new([
            (PAGE, 200, page(Value::Null)),
            (DISPATCH, 200, String::new()),
        ]);
        let r = o
            .answer(&calls, HOST, tap("req_1", ApprovalScope::Once))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            (r.title.as_str(), r.body.as_str()),
            ("Allowed · git push", "Sent to MacBook Pro.")
        );
        assert_eq!(
            (r.remove_after_ms, r.waiting, r.read_thread),
            (Some(4_000), false, true)
        );
        assert_eq!(r.read_notice_key.as_deref(), Some("attention:thr_1"));
        assert!(o.is_empty());
        let body = calls.bodies.lock().unwrap().pop().unwrap().unwrap();
        serde_json::from_str::<fondation_protocol::CommandEnvelope>(&body).unwrap();
    }

    #[tokio::test]
    async fn a_decided_card_is_not_answered_again() {
        for (decision, choice, title) in [
            (
                json!("approve_session"),
                ApprovalScope::Once,
                "Allowed · git push",
            ),
            (
                json!({"deny":{}}),
                ApprovalScope::Once,
                "Already answered · git push",
            ),
            (
                json!({"deny":{}}),
                ApprovalScope::Decline,
                "Declined · git push",
            ),
        ] {
            let (_, o) = outbox();
            let calls = Script::new([(PAGE, 200, page(decision))]);
            let r = o
                .answer(&calls, HOST, tap("req_1", choice))
                .await
                .unwrap()
                .unwrap();
            assert_eq!(r.title, title);
        }
        // The card is no longer on the page.
        let (_, o) = outbox();
        let calls = Script::new([(PAGE, 200, page(Value::Null))]);
        let r = o
            .answer(&calls, HOST, tap("gone", ApprovalScope::Once))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            (r.body.as_str(), r.remove_after_ms),
            ("Nothing was sent.", Some(6_000))
        );
    }

    #[tokio::test]
    async fn a_refusal_stays_on_screen() {
        let (_, o) = outbox();
        let calls = Script::new([
            (PAGE, 200, page(Value::Null)),
            (DISPATCH, 403, String::new()),
        ]);
        let r = o
            .answer(&calls, HOST, tap("req_1", ApprovalScope::Once))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(r.title, "Not sent · git push");
        assert_eq!((r.remove_after_ms, r.read_notice_key), (None, None));
        assert!(o.is_empty());
    }

    #[tokio::test(start_paused = true)]
    async fn an_answer_that_cannot_leave_waits_and_goes_later() {
        let (d, o) = outbox();
        // Tries at 0, 1.5, 4.5, 9 and 15 s.
        let calls = Script::new(vec![(PAGE, 0, String::new()); 5]);
        let r = o
            .answer(&calls, HOST, tap("req_1", ApprovalScope::Once))
            .await
            .unwrap()
            .unwrap();
        calls.done();
        assert!(r.waiting);
        assert_eq!(r.body, "Answer will be sent when MacBook Pro is back.");
        // After a relaunch, on another machine, then on its own.
        let o = ApprovalOutbox::new(d);
        assert_eq!(o.items()[0].attempts, 5);
        let nobody = Script::new(Vec::<(&str, u16, String)>::new());
        assert!(o.flush(&nobody, "http://other", true).await.is_empty());
        assert!(o.flush(&nobody, HOST, false).await.is_empty());
        let calls = Script::new([
            (PAGE, 200, page(Value::Null)),
            (DISPATCH, 200, String::new()),
        ]);
        let done = o.flush(&calls, HOST, true).await;
        assert_eq!(done[0].title, "Allowed · git push");
        assert_eq!(o.next_attempt_at_ms(), None);
    }

    #[tokio::test]
    async fn queue_keeps_one_answer_per_request_and_backs_off() {
        let (_, o) = outbox();
        o.add(HOST, tap("req_1", ApprovalScope::Once), now_ms())
            .unwrap();
        o.add(HOST, tap("req_1", ApprovalScope::Decline), now_ms())
            .unwrap();
        assert_eq!(o.items().len(), 1);
        assert_eq!(o.items()[0].choice, ApprovalScope::Decline);
        let before = now_ms();
        assert!(
            o.flush(&Script::new([(PAGE, 0, String::new())]), HOST, true)
                .await
                .is_empty()
        );
        assert!(o.next_attempt_at_ms().unwrap() >= before + 2_000);
        assert_eq!(
            [1, 2, 3, 4, 5, 6, 0].map(backoff_ms),
            [2_000, 5_000, 10_000, 20_000, 30_000, 60_000, 60_000]
        );
    }

    #[tokio::test]
    async fn answers_expire_after_twelve_hours() {
        let (_, o) = outbox();
        o.add(
            HOST,
            tap("old", ApprovalScope::Once),
            now_ms() - 13 * 3600 * 1000,
        )
        .unwrap();
        let new = o
            .add(HOST, tap("new", ApprovalScope::Once), now_ms())
            .unwrap();
        let calls = Script::new([(PAGE, 0, String::new())]);
        let r = o.flush(&calls, HOST, false).await;
        assert_eq!(r.len(), 1);
        assert_eq!(
            r[0].body,
            "MacBook Pro stayed out of reach. Open Fondation to answer."
        );
        assert_eq!(o.items()[0].id, new.id);
    }

    /// The machine is back during the tries: the flush sends the answer and posts its end.
    #[tokio::test(start_paused = true)]
    async fn an_answer_the_flush_sent_is_not_said_to_wait() {
        let (_, o) = outbox();
        let none = Script::new(vec![(PAGE, 0, String::new()); 5]);
        let back = Script::new([
            (PAGE, 200, page(Value::Null)),
            (DISPATCH, 200, String::new()),
        ]);
        let flush = async {
            tokio::time::sleep(Duration::from_secs(1)).await;
            o.flush(&back, HOST, true).await
        };
        let answer = o.answer(&none, HOST, tap("req_1", ApprovalScope::Once));
        let (answered, sent) = tokio::join!(answer, flush);
        assert_eq!(sent[0].body, "Sent to MacBook Pro.");
        assert_eq!(answered.unwrap(), None);
    }

    /// K2: a refusal in the words of a newer machine is not "Allowed", nor counted as such.
    #[tokio::test]
    async fn a_decision_of_a_newer_machine_is_not_read_as_ours() {
        let (_, o) = outbox();
        let bot = NotificationAnswer {
            is_bot: true,
            ..tap("req_1", ApprovalScope::Once)
        };
        let calls = Script::new([(PAGE, 200, page(json!("refused_by_policy")))]);
        let r = o.answer(&calls, HOST, bot).await.unwrap().unwrap();
        assert_eq!(r.title, "Already answered · git push");
        assert_eq!(
            (r.body.as_str(), r.allowed_bot_card),
            ("Nothing was sent.", None)
        );
    }

    #[tokio::test]
    async fn an_allowed_bot_card_counts_for_its_app() {
        let (_, o) = outbox();
        let bot = NotificationAnswer {
            is_bot: true,
            ..tap("req_1", ApprovalScope::Once)
        };
        let calls = Script::new([
            (PAGE, 200, page(Value::Null)),
            (DISPATCH, 200, String::new()),
        ]);
        let r = o.answer(&calls, HOST, bot).await.unwrap().unwrap();
        assert!(r.allowed_bot_card.unwrap().contains("req_1"));
    }
}
