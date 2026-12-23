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
    /// Made when `None`.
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
        follow_up: None,
    }
}

/// `None`: a daemon without the route.
async fn send_follow_up(calls: &dyn DaemonCalls, turn: &OutgoingTurn) -> Option<TurnSendResult> {
    let id = uuid::Uuid::new_v4().to_string();
    let body = json!({
        // The first 12 characters of a UUID, its dash included, as in Swift.
        "client_msg_id": format!("fu_{}", &id[..12]),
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
    Some(match record {
        Some(r) => TurnSendResult {
            status: 200,
            failure: None,
            follow_up: Some(r),
        },
        None => TurnSendResult {
            // Swift reports every failure of this route as a refusal, a lost answer too: the
            // message has another id at each try, so the outbox must not send it again.
            status: 409,
            failure: Some(if a.body.is_empty() {
                "Couldn't send the message".into()
            } else {
                a.body
            }),
            follow_up: None,
        },
    })
}

/// Sends a message. During a turn the machine steers or queues it; a message with files or to
/// another provider goes as a turn, which it queues behind the running one. Load the thread
/// again afterwards.
pub async fn send_turn(
    calls: &dyn DaemonCalls,
    turn: OutgoingTurn,
    target: Option<TargetThread>,
) -> TurnSendResult {
    if swift::trim(&turn.text).is_empty() && turn.attachments.is_empty() {
        return TurnSendResult::default();
    }
    let working = target
        .as_ref()
        .is_some_and(|t| is_run_working(t.run_kind.clone()));
    let provider = turn.provider.as_deref().filter(|p| !p.is_empty());
    let switches = provider
        .is_some_and(|p| Some(p) != target.as_ref().map(|t| t.provider_instance_id.as_str()));
    if working && !switches {
        if let Some(r) = send_follow_up(calls, &turn).await {
            return r;
        }
        if turn.attachments.is_empty() {
            let command = json!({
                "type": "steer_run",
                "thread_id": turn.thread_id,
                "steer_id": super::short_id("str"),
                "text": turn.text,
                "decline_pending_request": false,
            });
            return dispatch_reporting(calls, turn.idempotency_key, command).await;
        }
    }
    let command = json!({
        "type": "send_turn",
        "thread_id": turn.thread_id,
        "run_id": turn.run_id.unwrap_or_else(new_run_id),
        "text": turn.text,
        "attachments": turn.attachments,
        "model_id": turn.model,
        "provider_instance_id": turn.provider,
        "runtime_mode": turn.runtime_mode,
        "interaction_mode": turn.interaction_mode,
        "model_options": turn.options.to_json(),
    });
    dispatch_reporting(calls, turn.idempotency_key, command).await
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
        assert_eq!(
            (r.status, r.failure.as_deref()),
            (409, Some("Couldn't send the message"))
        );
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
