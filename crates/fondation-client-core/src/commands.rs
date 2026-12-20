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
        Some(l) => l.chars().take(TITLE_MAX).collect(),
        None => "New thread".into(),
    }
}

fn send_turn(thread_id: String, run_id: String, text: String) -> OrchestrationCommand {
    OrchestrationCommand::SendTurn {
        thread_id,
        run_id,
        text,
        attachments: Vec::new(),
        model_id: None,
        provider_instance_id: None,
        runtime_mode: None,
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

#[uniffi::export]
impl FondationClient {
    /// Sends a message to a thread. Returns the id of the run it starts.
    pub async fn send_message(
        &self,
        thread_id: String,
        text: String,
    ) -> Result<String, ClientError> {
        let run_id = new_id("run");
        self.dispatch(send_turn(thread_id, run_id.clone(), text))
            .await?;
        Ok(run_id)
    }

    /// Creates a thread in `project_id` on a provider instance and sends `text` as its first
    /// message. Returns the thread id.
    pub async fn create_thread(
        &self,
        project_id: String,
        provider_instance_id: String,
        text: String,
    ) -> Result<String, ClientError> {
        let thread_id = new_id("thr");
        self.dispatch(OrchestrationCommand::CreateThread {
            thread_id: thread_id.clone(),
            project_id,
            title: title_of(&text),
            provider_instance_id,
            model_id: None,
            runtime_mode: RuntimeMode::default(),
            interaction_mode: InteractionMode::default(),
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        })
        .await?;
        self.dispatch(send_turn(thread_id.clone(), new_id("run"), text))
            .await?;
        Ok(thread_id)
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
            reason: "user".into(),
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
                message: "invalid command".into(),
            })?;
        self.dispatch(command).await
    }
}

impl FondationClient {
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
        let transport = crate::client::lock(&self.transport)
            .clone()
            .ok_or_else(|| ClientError::Network {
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
                .map(|_| ())
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
    }

    #[test]
    fn approve_maps_to_approve_once() {
        assert_eq!(decision(true), ApprovalDecision::ApproveOnce);
        assert_eq!(decision(false), ApprovalDecision::Deny { feedback: None });
    }
}
