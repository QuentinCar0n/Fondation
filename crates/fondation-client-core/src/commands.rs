//! Typed commands: POST `/api/dispatch` with `{ "idempotency_key": "k_<uuid>", "command": .. }`.
//!
//! The daemon takes ids from the client (`thread_id`, `run_id`), so they are generated here.
//! Answers to questions are never logged.

use fondation_protocol::{
    ApprovalDecision, CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode,
};

use crate::client::FondationClient;
use crate::error::ClientError;

/// Longest generated thread title, in characters.
const TITLE_MAX: usize = 60;

/// The one place idempotency keys are made. A retry of a call must reuse the key of the first
/// attempt (see `dispatch_with_key`).
fn new_key() -> String {
    format!("k_{}", uuid::Uuid::new_v4())
}

fn new_id(prefix: &str) -> String {
    format!("{prefix}_{}", uuid::Uuid::new_v4())
}

/// First line of the message, cut at `TITLE_MAX` characters.
fn title_of(text: &str) -> String {
    let line = text.lines().map(str::trim).find(|l| !l.is_empty());
    match line {
        Some(l) => crate::logic::swift::prefix(l, TITLE_MAX).into(),
        None => "New thread".into(),
    }
}

fn send_turn(
    thread_id: String,
    run_id: String,
    text: String,
    model_id: Option<String>,
    runtime_mode: Option<RuntimeMode>,
) -> OrchestrationCommand {
    OrchestrationCommand::SendTurn {
        thread_id,
        run_id,
        text,
        attachments: Vec::new(),
        model_id,
        provider_instance_id: None,
        runtime_mode,
        interaction_mode: None,
        model_options: None,
        sender: None,
    }
}

fn decision(approve: bool) -> ApprovalDecision {
    if approve {
        ApprovalDecision::ApproveOnce
    } else {
        ApprovalDecision::Deny { feedback: None }
    }
}

/// Options of a message. Ids left out are generated; pass the values of an earlier receipt to
/// retry a call whose answer was lost: the daemon then dedupes it.
#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct SendOptions {
    #[uniffi(default = None)]
    pub run_id: Option<String>,
    #[uniffi(default = None)]
    pub idempotency_key: Option<String>,
    #[uniffi(default = None)]
    pub model_id: Option<String>,
    /// "supervised", "auto_accept_edits", "auto" or "full_access". Unknown: "supervised".
    /// Left out: a new thread gets "auto", a message to an existing thread keeps the thread's
    /// own mode (it never raises it).
    #[uniffi(default = None)]
    pub runtime_mode: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SendReceipt {
    pub run_id: String,
    pub idempotency_key: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct CreatedThread {
    pub thread_id: String,
    pub run_id: String,
    pub idempotency_key: String,
}

/// The wire value of a picked mode, like `RuntimeModes.validated` of the Apple apps: one of the
/// four modes unchanged, anything else "supervised" (never more access than asked).
fn mode_of(picked: &str) -> RuntimeMode {
    match picked {
        "supervised" => RuntimeMode::Supervised,
        "auto_accept_edits" => RuntimeMode::AutoAcceptEdits,
        "auto" => RuntimeMode::Auto,
        "full_access" => RuntimeMode::FullAccess,
        _ => RuntimeMode::Supervised,
    }
}

type Dispatched<'a> =
    std::pin::Pin<Box<dyn std::future::Future<Output = Result<Receipt, ClientError>> + Send + 'a>>;

/// What the daemon answers to a command. A key it already ran gets the receipt of the first time.
#[derive(Debug, Clone, Default, serde::Deserialize)]
struct Receipt {
    #[serde(default)]
    thread_id: Option<String>,
}

/// Creates the thread (key `<key>:create`), then sends the first turn (key `<key>`). A failure of
/// the second step is `PartialCreate`. `dispatch` is the transport, injected for tests.
///
/// The message goes to the thread the receipt names: when the answer of an earlier create was
/// lost, that is the thread which exists, not the one named here.
async fn create_then_send<'a>(
    dispatch: impl Fn(String, OrchestrationCommand) -> Dispatched<'a>,
    project_id: String,
    provider_instance_id: String,
    text: String,
    thread_id: Option<String>,
    options: SendOptions,
) -> Result<CreatedThread, ClientError> {
    let thread_id = thread_id.unwrap_or_else(|| new_id("thr"));
    let run_id = options.run_id.unwrap_or_else(|| new_id("run"));
    let key = options.idempotency_key.unwrap_or_else(new_key);
    let receipt = dispatch(
        format!("{key}:create"),
        OrchestrationCommand::CreateThread {
            thread_id: thread_id.clone(),
            project_id,
            title: title_of(&text),
            provider_instance_id,
            model_id: options.model_id.clone(),
            runtime_mode: options
                .runtime_mode
                .as_deref()
                .map_or(RuntimeMode::Auto, mode_of),
            interaction_mode: InteractionMode::default(),
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    )
    .await?;
    let thread_id = receipt.thread_id.unwrap_or(thread_id);
    let turn = send_turn(
        thread_id.clone(),
        run_id.clone(),
        text,
        options.model_id,
        options.runtime_mode.as_deref().map(mode_of),
    );
    dispatch(key.clone(), turn)
        .await
        .map_err(|e| ClientError::PartialCreate {
            thread_id: thread_id.clone(),
            run_id: run_id.clone(),
            idempotency_key: key.clone(),
            detail: e.to_string(),
        })?;
    Ok(CreatedThread {
        thread_id,
        run_id,
        idempotency_key: key,
    })
}

#[uniffi::export]
impl FondationClient {
    /// Sends a message to a thread. To retry after an error, pass the receipt values (or the
    /// ids you chose) in `options`: the daemon runs the message once.
    ///
    /// A thread whose run is still open answers `Server { code: 400 }` ("thread is busy"): wait
    /// until it is idle, or retry later with the same receipt.
    pub async fn send_message(
        &self,
        thread_id: String,
        text: String,
        options: SendOptions,
    ) -> Result<SendReceipt, ClientError> {
        let run_id = options.run_id.unwrap_or_else(|| new_id("run"));
        let key = options.idempotency_key.unwrap_or_else(new_key);
        let turn = send_turn(
            thread_id,
            run_id.clone(),
            text,
            options.model_id,
            options.runtime_mode.as_deref().map(mode_of),
        );
        self.dispatch_with_key(key.clone(), turn).await?;
        Ok(SendReceipt {
            run_id,
            idempotency_key: key,
        })
    }

    /// Creates a thread in `project_id` and sends `text` as its first message. `thread_id` and
    /// `options` ids are generated when absent; pass them back to retry. When the thread exists
    /// but the message failed: `PartialCreate`, then retry with `send_message` on that thread.
    pub async fn create_thread(
        &self,
        project_id: String,
        provider_instance_id: String,
        text: String,
        thread_id: Option<String>,
        options: SendOptions,
    ) -> Result<CreatedThread, ClientError> {
        create_then_send(
            |key, command| Box::pin(self.dispatch_owned(key, command)),
            project_id,
            provider_instance_id,
            text,
            thread_id,
            options,
        )
        .await
    }

    /// Approves (once) or denies a pending approval request.
    pub async fn answer_approval(
        &self,
        thread_id: String,
        request_id: String,
        approve: bool,
    ) -> Result<(), ClientError> {
        self.dispatch(OrchestrationCommand::RespondApproval {
            thread_id,
            request_id,
            decision: decision(approve),
        })
        .await
    }

    /// Answers a pending question of the agent with free text. Not for secret requests.
    pub async fn answer_question(
        &self,
        thread_id: String,
        request_id: String,
        text: String,
    ) -> Result<(), ClientError> {
        self.dispatch(OrchestrationCommand::RespondUserInput {
            thread_id,
            request_id,
            answer: text,
            attachments: Vec::new(),
            answers: Default::default(),
        })
        .await
    }

    /// Stops the run of a thread.
    pub async fn interrupt(&self, thread_id: String) -> Result<(), ClientError> {
        self.dispatch(OrchestrationCommand::CancelRun {
            thread_id,
            reason: "user_stop".into(),
        })
        .await
    }

    /// Writes the daemon's client KV entry `key` (`PUT /api/kv/{key}`), as the iPhone app's
    /// `putKV` does. `value_json` must be a JSON document; the daemon keeps it as is. Keys are
    /// what the daemon accepts: 1 to 64 ASCII letters, digits, `.`, `_` or `-`.
    pub async fn put_kv(&self, key: String, value_json: String) -> Result<(), ClientError> {
        if !valid_kv_key(&key) {
            return Err(ClientError::Server {
                code: 400,
                detail: "invalid key".into(),
            });
        }
        // The parse error is not echoed: it may quote the value.
        let value: serde_json::Value =
            serde_json::from_str(&value_json).map_err(|_| ClientError::Server {
                code: 400,
                detail: "invalid JSON value".into(),
            })?;
        let transport = crate::client::lock(&self.transport)
            .clone()
            .ok_or_else(|| ClientError::InvalidState {
                detail: "not attached".into(),
            })?;
        self.authed(async move {
            transport
                .put_json::<serde_json::Value>(&format!("/api/kv/{key}"), &value)
                .await
                .map(|_| ())
        })
        .await
    }

    /// Door for commands without a typed call yet. The JSON must be an `OrchestrationCommand`;
    /// otherwise `Server { code: 400 }` and nothing is sent.
    pub async fn dispatch_json(&self, command_json: String) -> Result<(), ClientError> {
        // The parse error is not echoed: serde quotes the offending value, which may be a secret.
        let command: OrchestrationCommand =
            serde_json::from_str(&command_json).map_err(|_| ClientError::Server {
                code: 400,
                detail: "invalid command".into(),
            })?;
        self.dispatch(command).await
    }
}

/// The daemon's rule for `/api/kv/{key}` (`valid_kv_key` in fondation-remote), checked here so
/// a key never reshapes the request path.
fn valid_kv_key(key: &str) -> bool {
    !key.is_empty()
        && key.len() <= 64
        && key != "server"
        && key
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.')
}

impl FondationClient {
    /// `dispatch_receipt` for `create_then_send`.
    fn dispatch_owned(
        &self,
        key: String,
        command: OrchestrationCommand,
    ) -> impl std::future::Future<Output = Result<Receipt, ClientError>> + Send + '_ {
        self.dispatch_receipt(key, command)
    }

    /// Sends `command` under a fresh idempotency key.
    pub(crate) async fn dispatch(&self, command: OrchestrationCommand) -> Result<(), ClientError> {
        self.dispatch_with_key(new_key(), command).await
    }

    /// Sends `command` under `key`. A retry after a `Network` error passes the same key, so the
    /// daemon does not run the command twice.
    pub(crate) async fn dispatch_with_key(
        &self,
        key: String,
        command: OrchestrationCommand,
    ) -> Result<(), ClientError> {
        self.dispatch_receipt(key, command).await.map(|_| ())
    }

    async fn dispatch_receipt(
        &self,
        key: String,
        command: OrchestrationCommand,
    ) -> Result<Receipt, ClientError> {
        let transport = crate::client::lock(&self.transport)
            .clone()
            .ok_or_else(|| ClientError::InvalidState {
                detail: "not attached".into(),
            })?;
        let body = serde_json::to_value(CommandEnvelope {
            idempotency_key: key,
            command,
        })
        .map_err(|e| ClientError::Network {
            detail: format!("command: {e}"),
        })?;
        self.authed(async move {
            transport
                .post_json::<serde_json::Value>("/api/dispatch", &body)
                .await
                // The command ran: an answer of another shape is no failure.
                .map(|v| serde_json::from_value(v).unwrap_or_default())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn kv_keys_follow_the_daemon_rule() {
        assert!(valid_kv_key(
            "notifications.devices.0b6f3a52-4f7e-4f2c-9d55-2c1e5d6a7b8c"
        ));
        for bad in ["", "server", "a/b", "a b", "../x", "é", &"k".repeat(65)] {
            assert!(!valid_kv_key(bad), "{bad}");
        }
    }

    #[test]
    fn keys_are_k_uuid_and_unique() {
        let (a, b) = (new_key(), new_key());
        assert_ne!(a, b);
        assert!(a.starts_with("k_"));
        assert!(uuid::Uuid::parse_str(&a[2..]).is_ok());
    }

    #[test]
    fn titles_are_short_and_never_empty() {
        assert_eq!(title_of("  \n hello\nworld"), "hello");
        assert_eq!(title_of(""), "New thread");
        assert_eq!(title_of(&"é".repeat(100)).chars().count(), TITLE_MAX);
        // An emoji of several scalars is one character: never cut in two.
        assert_eq!(title_of(&"🇫🇷".repeat(70)), "🇫🇷".repeat(TITLE_MAX));
    }

    #[test]
    fn modes_follow_the_apple_apps() {
        assert_eq!(mode_of("auto_accept_edits"), RuntimeMode::AutoAcceptEdits);
        assert_eq!(mode_of("full_access"), RuntimeMode::FullAccess);
        assert_eq!(mode_of("auto"), RuntimeMode::Auto);
        assert_eq!(mode_of("bogus"), RuntimeMode::Supervised);
        assert_eq!(mode_of(""), RuntimeMode::Supervised);
    }

    fn net() -> ClientError {
        ClientError::Network {
            detail: "down".into(),
        }
    }

    /// Runs `create_then_send` on a recorder that fails from the `fail_at`-th call on.
    fn run_create(
        fail_at: usize,
        options: SendOptions,
    ) -> (
        Result<CreatedThread, ClientError>,
        Vec<(String, OrchestrationCommand)>,
    ) {
        let log = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let l = log.clone();
        let dispatch = move |key: String, c: OrchestrationCommand| -> Dispatched<'static> {
            let n = {
                let mut g = l.lock().unwrap();
                g.push((key, c));
                g.len()
            };
            Box::pin(async move {
                if n >= fail_at {
                    Err(net())
                } else {
                    Ok(Receipt::default())
                }
            })
        };
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        let out = rt.block_on(create_then_send(
            dispatch,
            "p".into(),
            "replay".into(),
            "hi".into(),
            None,
            options,
        ));
        let calls = log.lock().unwrap().clone();
        (out, calls)
    }

    #[test]
    fn a_failed_first_message_is_a_partial_create_with_the_thread_id() {
        let (out, calls) = run_create(2, SendOptions::default());
        let Err(ClientError::PartialCreate {
            thread_id,
            run_id,
            idempotency_key,
            ..
        }) = out
        else {
            panic!("{out:?}");
        };
        // The values to retry with are the ones the failed SendTurn carried.
        assert!(
            matches!(&calls[1].1, OrchestrationCommand::SendTurn { run_id: r, .. } if *r == run_id)
        );
        assert_eq!(calls[1].0, idempotency_key);
        assert_eq!(calls.len(), 2);
        assert!(
            matches!(&calls[0].1, OrchestrationCommand::CreateThread { thread_id: t, .. } if *t == thread_id)
        );
        assert!(
            matches!(&calls[1].1, OrchestrationCommand::SendTurn { thread_id: t, .. } if *t == thread_id)
        );
    }

    #[test]
    fn the_message_goes_to_the_thread_the_receipt_names() {
        let seen = std::sync::Mutex::new(Vec::new());
        let dispatch = |_: String, c: OrchestrationCommand| -> Dispatched<'_> {
            if let OrchestrationCommand::SendTurn { thread_id, .. } = c {
                seen.lock().unwrap().push(thread_id);
            }
            let thread_id = Some("thr_first".into());
            Box::pin(std::future::ready(Ok(Receipt { thread_id })))
        };
        let (p, d, t) = ("p".into(), "replay".into(), "hi".into());
        let made = create_then_send(dispatch, p, d, t, None, SendOptions::default());
        let made = futures_util::FutureExt::now_or_never(made).unwrap();
        assert_eq!(made.unwrap().thread_id, "thr_first");
        assert_eq!(*seen.lock().unwrap(), ["thr_first"]);
    }

    #[test]
    fn a_failed_create_is_a_plain_error_and_keys_are_derived() {
        let (out, calls) = run_create(1, SendOptions::default());
        assert!(matches!(out, Err(ClientError::Network { .. })));
        assert_eq!(calls.len(), 1);
        let opts = SendOptions {
            idempotency_key: Some("k_x".into()),
            run_id: Some("run_x".into()),
            ..Default::default()
        };
        let (out, calls) = run_create(99, opts);
        let made = out.unwrap();
        assert_eq!(
            (made.run_id.as_str(), made.idempotency_key.as_str()),
            ("run_x", "k_x")
        );
        assert_eq!(calls[0].0, "k_x:create");
        assert_eq!(calls[1].0, "k_x");
    }

    #[test]
    fn new_threads_default_to_auto_and_unknown_modes_to_supervised() {
        let mode = |o: SendOptions| match run_create(99, o).1.remove(0).1 {
            OrchestrationCommand::CreateThread { runtime_mode, .. } => runtime_mode,
            _ => unreachable!(),
        };
        assert_eq!(mode(SendOptions::default()), RuntimeMode::Auto);
        let odd = SendOptions {
            runtime_mode: Some("???".into()),
            ..Default::default()
        };
        assert_eq!(mode(odd), RuntimeMode::Supervised);
    }

    #[test]
    fn approve_maps_to_approve_once() {
        assert_eq!(decision(true), ApprovalDecision::ApproveOnce);
        assert_eq!(decision(false), ApprovalDecision::Deny { feedback: None });
    }
}
