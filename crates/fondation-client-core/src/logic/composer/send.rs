//! Sending a message and creating a thread (`sendTurn` and `createThread` of `FondationAPI`).

use serde_json::{Value, json};

use super::follow_up::{FollowUpRecord, follow_up_record};
use super::{TurnAttachment, new_key, new_run_id, new_thread_id};
use crate::logic::calls::{Answer, DaemonCalls};
use crate::logic::failures::{GENERIC, dispatch_failure_text};
use crate::logic::models::routing::TurnOptions;
use crate::logic::swift;

const TIMEOUT_MS: u64 = 60_000;

/// A message on its way. The run id and the key stay the same on every try: the machine runs the
/// message once even when an answer was lost.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct OutgoingTurn {
    pub thread_id: String,
    pub text: String,
    pub attachments: Vec<TurnAttachment>,
    /// Another provider than the thread's hands the thread over.
    pub provider: Option<String>,
    pub model: Option<String>,
    pub runtime_mode: Option<String>,
    pub interaction_mode: Option<String>,
    pub options: TurnOptions,
    /// Made when `None`. To send a message again after a failure, pass the ids its
    /// `TurnSendResult` gave back, while the text is the same: the machine then runs it once.
    pub run_id: Option<String>,
    pub idempotency_key: Option<String>,
    /// During a turn: `queue` or `steer`, chosen for this message. `None`: the machine decides.
    #[uniffi(default = None)]
    pub follow_up: Option<String>,
}

/// The thread the message goes to, as the app knows it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TargetThread {
    pub provider_instance_id: String,
    /// `run_state.kind`.
    pub run_kind: String,
}

/// Whether a run works: a message is then steered or queued.
#[uniffi::export]
pub fn is_run_working(run_kind: String) -> bool {
    matches!(
        run_kind.as_str(),
        "starting" | "running" | "compacting" | "awaiting_checkpoint"
    )
}

/// What became of a message.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct TurnSendResult {
    /// Status of the machine; 0 when it did not answer, or when there was nothing to send.
    pub status: u16,
    /// The text to show; `None` when the message was taken.
    pub failure: Option<String>,
    /// How a message sent during a turn was routed. Label it unless it started a turn.
    pub follow_up: Option<FollowUpRecord>,
    /// The ids this try used, for the same message sent again (`OutgoingTurn`).
    #[uniffi(default = None)]
    pub run_id: Option<String>,
    #[uniffi(default = None)]
    pub idempotency_key: Option<String>,
}

/// Start of the key of a message that took the follow-up route. The key of a try says which
/// route it took, so that the next try asks at the same door.
const FOLLOW_UP: &str = "fu_";

/// A message on its way for the first time, or again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Try {
    First,
    /// The machine may have it already, or the thread may have started to work: the message goes
    /// under its own key first, and behind the running turn only when the machine says "busy".
    Again,
}

async fn dispatch(calls: &dyn DaemonCalls, key: &str, command: Value) -> Answer {
    let body = json!({ "idempotency_key": key, "command": command }).to_string();
    calls
        .call("POST", "/api/dispatch".into(), Some(body), TIMEOUT_MS)
        .await
}

/// Tries again twice on a lost answer or a server error, with the same key.
async fn dispatch_reporting(
    calls: &dyn DaemonCalls,
    key: Option<String>,
    command: Value,
) -> TurnSendResult {
    let key = key.unwrap_or_else(new_key);
    let mut answer = dispatch(calls, &key, command.clone()).await;
    for wait in [800, 1600] {
        if !matches!(answer.status, 0 | 500..) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(wait)).await;
        answer = dispatch(calls, &key, command.clone()).await;
    }
    TurnSendResult {
        status: answer.status,
        failure: dispatch_failure_text(answer.status, answer.body),
        ..Default::default()
    }
}

/// The refusal of a turn for a thread that works (`OrchestratorError::ThreadBusy`).
fn is_busy(r: &TurnSendResult) -> bool {
    let said = r.failure.as_deref();
    r.status == 400 && said.is_some_and(|f| f.starts_with("thread is busy"))
}

fn delivered(record: Option<FollowUpRecord>) -> TurnSendResult {
    TurnSendResult {
        status: 200,
        follow_up: record,
        ..Default::default()
    }
}

/// The id of a follow-up: the first 12 characters of a UUID, its dash included, as in Swift.
fn new_follow_up_key() -> String {
    format!("{FOLLOW_UP}{}", &uuid::Uuid::new_v4().to_string()[..12])
}

/// `None`: a daemon without the route.
async fn send_follow_up(
    calls: &dyn DaemonCalls,
    turn: &OutgoingTurn,
    id: &str,
) -> Option<TurnSendResult> {
    let body = json!({
        "client_msg_id": id,
        "text": turn.text,
        "mode": turn.follow_up.as_deref().unwrap_or("auto"),
        "attachments": turn.attachments,
    });
    let path = format!("/api/threads/{}/followup", turn.thread_id);
    let a = calls
        .call("POST", path, Some(body.to_string()), TIMEOUT_MS)
        .await;
    if matches!(a.status, 404 | 405) {
        return None;
    }
    let record = a.ok().then(|| follow_up_record(a.body.clone())).flatten();
    if record.is_some() {
        return Some(delivered(record));
    }
    Some(TurnSendResult {
        // No answer, or none that says what became of the message: the machine may have it.
        status: if a.ok() { 0 } else { a.status },
        failure: Some(if a.body.is_empty() {
            "Couldn't send the message".into()
        } else {
            a.body
        }),
        ..Default::default()
    })
}

/// The machine queues the message, or steers it into the run. `key`: that of the follow-up `id`,
/// so a message the follow-up route took already is not run again.
async fn queue_or_steer(
    calls: &dyn DaemonCalls,
    turn: &OutgoingTurn,
    id: &str,
    steer: bool,
) -> TurnSendResult {
    let command = if steer {
        json!({
            "type": "steer_run",
            "thread_id": turn.thread_id,
            "steer_id": format!("str_{id}"),
            "text": turn.text,
            "decline_pending_request": false,
        })
    } else {
        json!({
            "type": "queue_turn",
            "thread_id": turn.thread_id,
            "run_id": id,
            "text": turn.text,
            "attachments": turn.attachments,
        })
    };
    // The key the daemon itself gives a follow-up.
    dispatch_reporting(calls, Some(format!("followup_{id}")), command).await
}

/// A follow-up whose first try got no answer. The routes the machine keeps say whether it has
/// it; else the message goes under the key of the first try.
async fn follow_up_again(
    calls: &dyn DaemonCalls,
    turn: &OutgoingTurn,
    id: &str,
    working: bool,
) -> TurnSendResult {
    let path = format!("/api/threads/{}/followups", turn.thread_id);
    let a = calls.call("GET", path, None, TIMEOUT_MS).await;
    if matches!(a.status, 0 | 500..) {
        return TurnSendResult {
            status: a.status,
            failure: dispatch_failure_text(a.status, String::new()),
            ..Default::default()
        };
    }
    let records: Vec<FollowUpRecord> = serde_json::from_str(&a.body).unwrap_or_default();
    if let Some(r) = records.into_iter().find(|r| r.client_msg_id == id) {
        return delivered(Some(r));
    }
    let steer =
        working && turn.attachments.is_empty() && turn.follow_up.as_deref() == Some("steer");
    queue_or_steer(calls, turn, id, steer).await
}

/// Sends a message. During a turn the machine steers or queues it; a message with files or to
/// another provider goes as a turn, which it queues behind the running one. Load the thread
/// again afterwards.
pub async fn send_turn(
    calls: &dyn DaemonCalls,
    turn: OutgoingTurn,
    target: Option<TargetThread>,
) -> TurnSendResult {
    let again = turn.idempotency_key.is_some();
    let how = if again { Try::Again } else { Try::First };
    send_turn_as(calls, turn, target, how, &|_| ()).await
}

/// `send_turn`. `new_key` hears the key of the message when its route changes it, before the
/// request leaves: who keeps the message on the disk writes it there.
pub(crate) async fn send_turn_as(
    calls: &dyn DaemonCalls,
    turn: OutgoingTurn,
    target: Option<TargetThread>,
    how: Try,
    new_key_heard: &(dyn Fn(&str) + Send + Sync),
) -> TurnSendResult {
    if swift::trim(&turn.text).is_empty() && turn.attachments.is_empty() {
        return TurnSendResult::default();
    }
    let run_id = turn.run_id.clone().unwrap_or_else(new_run_id);
    let key = turn.idempotency_key.clone().unwrap_or_else(new_key);
    let ids = |r: TurnSendResult, key: String| TurnSendResult {
        run_id: Some(run_id.clone()),
        idempotency_key: Some(key),
        ..r
    };
    let working = target
        .as_ref()
        .is_some_and(|t| is_run_working(t.run_kind.clone()));
    if key.starts_with(FOLLOW_UP) {
        let r = follow_up_again(calls, &turn, &key, working).await;
        return ids(r, key);
    }
    let provider = turn.provider.as_deref().filter(|p| !p.is_empty());
    let switches = provider
        .is_some_and(|p| Some(p) != target.as_ref().map(|t| t.provider_instance_id.as_str()));
    let follow_up = || async {
        let id = new_follow_up_key();
        new_key_heard(&id);
        if let Some(r) = send_follow_up(calls, &turn, &id).await {
            return Some(ids(r, id));
        }
        // An older daemon. A message with files goes as a turn, which it queues itself.
        if turn.attachments.is_empty() {
            let r = queue_or_steer(calls, &turn, &id, true).await;
            return Some(ids(r, id));
        }
        new_key_heard(&key);
        None
    };
    if how == Try::First
        && working
        && !switches
        && let Some(r) = follow_up().await
    {
        return r;
    }
    let command = json!({
        "type": "send_turn",
        "thread_id": turn.thread_id,
        "run_id": run_id,
        "text": turn.text,
        "attachments": turn.attachments,
        "model_id": turn.model,
        "provider_instance_id": turn.provider,
        "runtime_mode": turn.runtime_mode,
        "interaction_mode": turn.interaction_mode,
        "model_options": turn.options.to_json(),
    });
    let r = dispatch_reporting(calls, Some(key.clone()), command).await;
    // A receipt would have answered: the machine never had this message.
    if how == Try::Again
        && is_busy(&r)
        && let Some(r) = follow_up().await
    {
        return r;
    }
    ids(r, key)
}

/// A thread to create. Leave the ids out the first time; to send the create again, pass the ones
/// of the first try, so that a lost answer does not make a second thread.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NewThread {
    pub project_id: String,
    pub title: String,
    /// `claude-default` when `None`.
    pub provider: Option<String>,
    pub model: Option<String>,
    /// `auto` when `None`.
    pub runtime_mode: Option<String>,
    /// `default` when `None`.
    pub interaction_mode: Option<String>,
    pub use_worktree: bool,
    pub base_branch: Option<String>,
    pub is_side_chat: bool,
    pub parent_thread_id: Option<String>,
    pub thread_id: Option<String>,
    pub idempotency_key: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NewThreadResult {
    /// The thread that exists: send its message there. With the key of an earlier try, it is the
    /// thread of that try.
    pub thread_id: String,
    pub idempotency_key: String,
    pub status: u16,
    /// Why it was refused: do not open the thread.
    pub failure: Option<String>,
}

pub async fn create_thread(calls: &dyn DaemonCalls, new: NewThread) -> NewThreadResult {
    let thread_id = new.thread_id.unwrap_or_else(new_thread_id);
    let key = new.idempotency_key.unwrap_or_else(new_key);
    let command = json!({
        "type": "create_thread",
        "thread_id": thread_id,
        "project_id": new.project_id,
        "title": new.title,
        "provider_instance_id": new.provider.unwrap_or_else(|| "claude-default".into()),
        "model_id": new.model,
        "runtime_mode": new.runtime_mode.unwrap_or_else(|| "auto".into()),
        "interaction_mode": new.interaction_mode.unwrap_or_else(|| "default".into()),
        "use_worktree": new.use_worktree,
        "base_branch": new.base_branch,
        "parent_thread_id": new.parent_thread_id,
        "link_origin": null,
        "is_side_chat": new.is_side_chat,
    });
    let a = dispatch(calls, &key, command).await;
    // The receipt names the thread of the first create under this key.
    let named = serde_json::from_str::<Value>(&a.body).ok();
    let named = named
        .filter(|_| a.ok())
        .and_then(|r| r["thread_id"].as_str().map(String::from));
    let thread_id = named.unwrap_or(thread_id);
    let text = swift::trim(&a.body);
    NewThreadResult {
        failure: (!a.ok()).then(|| {
            if text.is_empty() || a.status == 0 {
                GENERIC.into()
            } else {
                text.into()
            }
        }),
        thread_id,
        idempotency_key: key,
        status: a.status,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::logic::calls::testing::Script;

    const FOLLOW: &str = "POST /api/threads/t/followup";
    const DISPATCH: &str = "POST /api/dispatch";

    fn turn(text: &str) -> OutgoingTurn {
        OutgoingTurn {
            thread_id: "t".into(),
            text: text.into(),
            ..Default::default()
        }
    }
    fn working() -> Option<TargetThread> {
        Some(TargetThread {
            provider_instance_id: "claude-default".into(),
            run_kind: "running".into(),
        })
    }
    fn file() -> TurnAttachment {
        TurnAttachment {
            hash_blake3: "h".into(),
            filename: "f".into(),
            mime: "m".into(),
            size_bytes: 1,
        }
    }
    fn commands(s: &Script) -> Vec<Value> {
        s.bodies
            .lock()
            .unwrap()
            .iter()
            .map(|b| serde_json::from_str(b.as_deref().unwrap()).unwrap())
            .collect()
    }

    #[tokio::test]
    async fn an_idle_thread_gets_a_turn() {
        let calls = Script::new([(DISPATCH, 200, String::new())]);
        let t = OutgoingTurn {
            run_id: Some("run_1".into()),
            idempotency_key: Some("k_1".into()),
            provider: Some("other".into()),
            options: TurnOptions {
                effort: Some("high".into()),
                ..Default::default()
            },
            ..turn("Hi")
        };
        let r = send_turn(&calls, t, None).await;
        assert_eq!((r.status, r.failure), (200, None));
        let sent = &commands(&calls)[0];
        assert_eq!(sent["idempotency_key"], "k_1");
        let c = &sent["command"];
        assert_eq!(
            (&c["type"], &c["run_id"]),
            (&json!("send_turn"), &json!("run_1"))
        );
        assert_eq!(c["provider_instance_id"], "other");
        assert_eq!(c["model_options"], json!({"reasoning_effort": "high"}));
        assert_eq!(c["model_id"], Value::Null);
        // The daemon reads this command.
        serde_json::from_value::<fondation_protocol::CommandEnvelope>(sent.clone()).unwrap();
    }

    #[tokio::test]
    async fn nothing_to_send_calls_nobody() {
        let calls = Script::new(Vec::<(&str, u16, String)>::new());
        assert_eq!(
            send_turn(&calls, turn(" \n"), None).await,
            TurnSendResult::default()
        );
    }

    #[tokio::test]
    async fn a_working_thread_routes_the_message() {
        let calls = Script::new([(
            FOLLOW,
            200,
            r#"{"client_msg_id":"fu_1","mode":"queue"}"#.to_string(),
        )]);
        let r = send_turn(&calls, turn("Hi"), working()).await;
        assert_eq!(
            (r.status, r.follow_up.unwrap().mode.as_str()),
            (200, "queue")
        );
        // "Steer now" for this message only.
        for (choice, mode) in [(None, "auto"), (Some("steer".to_string()), "steer")] {
            let calls = Script::new([(
                FOLLOW,
                200,
                r#"{"client_msg_id":"fu_1","mode":"steer"}"#.to_string(),
            )]);
            let t = OutgoingTurn {
                follow_up: choice,
                ..turn("Hi")
            };
            send_turn(&calls, t, working()).await;
            assert_eq!(commands(&calls)[0]["mode"], mode);
        }
        let calls = Script::new([(FOLLOW, 0, String::new())]);
        let r = send_turn(&calls, turn("Hi"), working()).await;
        // The machine may have it: the ids of this try go with the next one.
        assert_eq!(
            (r.status, r.failure.as_deref()),
            (0, Some("Couldn't send the message"))
        );
        let id = r.idempotency_key.unwrap();
        assert_eq!(commands(&calls)[0]["client_msg_id"], id);
    }

    #[tokio::test]
    async fn an_older_daemon_gets_a_steer() {
        let calls = Script::new([(FOLLOW, 404, String::new()), (DISPATCH, 200, String::new())]);
        send_turn(&calls, turn("Hi"), working()).await;
        let sent = &commands(&calls)[1];
        assert_eq!(sent["command"]["type"], "steer_run");
        serde_json::from_value::<fondation_protocol::CommandEnvelope>(sent.clone()).unwrap();
    }

    /// `aMessageWithAttachmentsToAWorkingThreadIsATurnNotASteer`, on a daemon without the route.
    #[tokio::test]
    async fn a_message_with_attachments_to_a_working_thread_is_a_turn_not_a_steer() {
        let calls = Script::new([(FOLLOW, 405, String::new()), (DISPATCH, 200, String::new())]);
        let t = OutgoingTurn {
            attachments: vec![file()],
            ..turn("")
        };
        send_turn(&calls, t, working()).await;
        let c = &commands(&calls)[1]["command"];
        assert_eq!(
            (&c["type"], &c["attachments"][0]["hash_blake3"]),
            (&json!("send_turn"), &json!("h"))
        );
    }

    #[tokio::test]
    async fn another_provider_is_a_turn_queued_behind_the_run() {
        let calls = Script::new([(DISPATCH, 200, String::new())]);
        let t = OutgoingTurn {
            provider: Some("codex-default".into()),
            ..turn("Hi")
        };
        send_turn(&calls, t, working()).await;
        calls.done();
        assert_eq!(commands(&calls)[0]["command"]["type"], "send_turn");
    }

    #[tokio::test(start_paused = true)]
    async fn a_lost_answer_is_tried_again_with_the_same_key() {
        let calls = Script::new([
            (DISPATCH, 0, String::new()),
            (DISPATCH, 503, String::new()),
            (DISPATCH, 200, String::new()),
        ]);
        let r = send_turn(&calls, turn("Hi"), None).await;
        assert_eq!((r.status, r.failure), (200, None));
        let sent = commands(&calls);
        assert!(sent.iter().all(|c| *c == sent[0]));
        let calls = Script::new([(DISPATCH, 409, "Busy".to_string())]);
        let r = send_turn(&calls, turn("Hi"), None).await;
        assert_eq!((r.status, r.failure.as_deref()), (409, Some("Busy")));
    }

    /// I4: three lost answers, then the user sends the same text again.
    #[tokio::test(start_paused = true)]
    async fn the_same_message_sent_again_keeps_the_ids_it_was_given_back() {
        let lost = Script::new([0, 0, 0].map(|s| (DISPATCH, s, String::new())));
        let first = send_turn(&lost, turn("Hi"), None).await;
        assert!(first.run_id.is_some() && first.idempotency_key.is_some());
        let again = OutgoingTurn {
            run_id: first.run_id,
            idempotency_key: first.idempotency_key,
            ..turn("Hi")
        };
        // The thread works by now, on this message.
        let calls = Script::new([(DISPATCH, 200, String::new())]);
        let r = send_turn(&calls, again, working()).await;
        assert_eq!((r.status, r.failure), (200, None));
        assert_eq!(commands(&calls)[0], commands(&lost)[0]);
    }

    fn new_thread() -> NewThread {
        NewThread {
            project_id: "p".into(),
            title: "T".into(),
            provider: None,
            model: None,
            runtime_mode: None,
            interaction_mode: None,
            use_worktree: false,
            base_branch: None,
            is_side_chat: false,
            parent_thread_id: None,
            thread_id: None,
            idempotency_key: None,
        }
    }

    /// The answer of the first create was lost and its id with it: the receipt names the thread.
    #[tokio::test]
    async fn the_thread_is_the_one_the_receipt_names() {
        let receipt = r#"{"idempotency_key":"k","committed_seq":1,"thread_id":"thr_first"}"#;
        let calls = Script::new([(DISPATCH, 200, receipt.to_string())]);
        let again = NewThread {
            idempotency_key: Some("k".into()),
            ..new_thread()
        };
        assert_eq!(create_thread(&calls, again).await.thread_id, "thr_first");
    }

    #[tokio::test]
    async fn a_retried_create_keeps_its_thread_id_and_key() {
        let calls = Script::new([
            (DISPATCH, 0, "x".to_string()),
            (DISPATCH, 200, String::new()),
        ]);
        let first = create_thread(&calls, new_thread()).await;
        assert_eq!(first.failure.as_deref(), Some(GENERIC));
        let again = NewThread {
            thread_id: Some(first.thread_id.clone()),
            idempotency_key: Some(first.idempotency_key.clone()),
            ..new_thread()
        };
        let second = create_thread(&calls, again).await;
        assert_eq!((second.failure, second.thread_id), (None, first.thread_id));
        let sent = commands(&calls);
        assert_eq!(sent[0], sent[1]);
        assert_eq!(sent[0]["command"]["provider_instance_id"], "claude-default");
        serde_json::from_value::<fondation_protocol::CommandEnvelope>(sent[0].clone()).unwrap();
        let calls = Script::new([(DISPATCH, 400, " No project \n".to_string())]);
        let r = create_thread(&calls, new_thread()).await;
        assert_eq!(r.failure.as_deref(), Some("No project"));
    }
}
