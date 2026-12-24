//! Follow-up messages: a message sent while a turn runs is either queued (it starts its own turn
//! after this one) or steered (the running agent reads it now). `follow_up_mode` in the server
//! settings says who picks, shared by the Mac and the iPhone (#11).

use serde::{Deserialize, Serialize};

use crate::{AssetRef, InteractionMode, OrchestrationCommand, RuntimeMode, TurnModelOptions};

/// `follow_up_mode`: how a message sent during a running turn is routed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FollowUpSetting {
    /// The daemon decides from fixed rules; when unsure the message is queued.
    #[default]
    Auto,
    /// The app lets the user choose on each send (iPhone menu, Mac setting plus Cmd+Enter).
    Ask,
    /// Every follow-up waits for its own turn.
    Queue,
    /// Every follow-up is read by the running agent when it can be.
    Steer,
}

/// What the composer showed when a message was sent during a turn. The message runs with these
/// choices once its own turn starts. A choice that is absent keeps the one of the chat.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnChoices {
    /// On a waiting message: only when it differs from the provider the chat has at its turn. A
    /// provider switch made while a turn runs starts there, with the context handoff.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_instance_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runtime_mode: Option<RuntimeMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interaction_mode: Option<InteractionMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_options: Option<TurnModelOptions>,
}

impl TurnChoices {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }

    /// The turn of a message sent with these choices.
    pub fn send_turn(
        self,
        thread_id: String,
        run_id: String,
        text: String,
        attachments: Vec<AssetRef>,
        sender: Option<QueuedSender>,
    ) -> OrchestrationCommand {
        OrchestrationCommand::SendTurn {
            thread_id,
            run_id,
            text,
            attachments,
            model_id: self.model_id,
            provider_instance_id: self.provider_instance_id,
            runtime_mode: self.runtime_mode,
            interaction_mode: self.interaction_mode,
            model_options: self.model_options,
            sender,
        }
    }
}

/// A message that waits for its own turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueuedTurn {
    pub run_id: String,
    pub text: String,
    pub attachments: Vec<AssetRef>,
    pub queued_at_ms: i64,
    /// Who queued it when not the user: the app itself, an agent or an automation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sender: Option<QueuedSender>,
    #[serde(flatten)]
    pub choices: TurnChoices,
}

/// Sender of a queued message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueuedSender {
    /// `app` ("Sent by Fondation"), `agent` (title of the sending thread) or `automation` (task title).
    pub attribution: String,
    /// Thread or task title shown next to the icon; empty falls back to "Agent" / "Automation".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// `senderThreadId` / `linkedSender.threadId`: the thread that sent it ("Open thread").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    /// `scheduledTaskId`: the automation that sent it ("Open automation").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_id: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Rows written before the choices existed, and commands of apps that do not send them.
    #[test]
    fn choices_are_optional_and_flat() {
        let old = serde_json::json!({
            "run_id": "r", "text": "x", "attachments": [], "queued_at_ms": 1,
            "provider_instance_id": "codex", "model_id": "m"
        });
        let row: QueuedTurn =
            rmp_serde::from_slice(&rmp_serde::to_vec_named(&old).unwrap()).unwrap();
        assert_eq!(row.choices.provider_instance_id.as_deref(), Some("codex"));
        assert_eq!(row.choices.model_id.as_deref(), Some("m"));
        assert_eq!(row.choices.runtime_mode, None);

        let cmd = |v| serde_json::from_value::<OrchestrationCommand>(v).unwrap();
        for old in [
            serde_json::json!({"type": "queue_turn", "thread_id": "t", "run_id": "r", "text": "x",
                "attachments": []}),
            serde_json::json!({"type": "steer_run", "thread_id": "t", "steer_id": "s",
                "text": "x", "decline_pending_request": false}),
        ] {
            assert!(matches!(
                cmd(old),
                OrchestrationCommand::QueueTurn { choices, .. }
                | OrchestrationCommand::SteerRun { choices, .. } if choices.is_empty()
            ));
        }

        let new = serde_json::json!({
            "type": "queue_turn", "thread_id": "t", "run_id": "r", "text": "x", "attachments": [],
            "runtime_mode": "supervised", "interaction_mode": "plan", "model_id": "m",
            "provider_instance_id": null, "model_options": {"reasoning_effort": "high"}
        });
        let OrchestrationCommand::QueueTurn { choices, .. } = cmd(new) else {
            panic!("not a queue_turn");
        };
        assert_eq!(choices.runtime_mode, Some(RuntimeMode::Supervised));
        let row = QueuedTurn {
            run_id: "r".into(),
            text: "x".into(),
            attachments: vec![],
            queued_at_ms: 1,
            sender: None,
            choices,
        };
        let stored = rmp_serde::to_vec_named(&row).unwrap();
        assert_eq!(rmp_serde::from_slice::<QueuedTurn>(&stored).unwrap(), row);
        assert_eq!(
            serde_json::to_value(&row).unwrap()["interaction_mode"],
            "plan"
        );
    }
}
