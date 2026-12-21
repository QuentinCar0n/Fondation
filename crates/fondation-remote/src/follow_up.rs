//! Queue or Steer, decided by the daemon (#11).
//!
//! A message sent while a turn runs is either steered (the running agent reads it now) or queued
//! (it starts its own turn after this one). [`route`] decides from fixed rules only: when they do
//! not settle it, the message is queued, because a queued message never derails the running task
//! and the one-tap switch in the apps fixes a wrong guess. A small model may later answer the
//! cases the rules leave open: it plugs in through [`FollowUpClassifier`], between the rules and
//! the fallback, without changing callers.

use fondation_protocol::{FollowUpSetting, RunState};
use serde::{Deserialize, Serialize};

/// Mode a client asks for on one message. `auto` (or nothing) follows the shared setting.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RequestedMode {
    #[default]
    Auto,
    Queue,
    Steer,
    /// The other one than `auto` (or the fixed setting) would pick: Cmd+Enter on the Mac.
    Opposite,
}

/// Where the message went.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RoutedMode {
    Queue,
    Steer,
}

/// What made the decision.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DecidedBy {
    /// A fixed rule: the provider, files, the run state or a correction word.
    Rule,
    /// Reserved for the small-model classifier.
    Model,
    /// Nothing decided: the safe default, Queue.
    Fallback,
    /// The user picked it (explicit mode, `queue` / `steer` setting, or a switch).
    User,
}

/// The decision shown next to the message ("Steered" / "Queued" and why).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FollowUpRouting {
    pub mode: RoutedMode,
    pub decided_by: DecidedBy,
    /// Short reason for the label's help text.
    pub reason: String,
}

impl FollowUpRouting {
    fn new(mode: RoutedMode, decided_by: DecidedBy, reason: &str) -> Self {
        Self {
            mode,
            decided_by,
            reason: reason.into(),
        }
    }
}

pub const REASON_ABOUT_TASK: &str = "about the running task";
pub const REASON_NEW_TOPIC: &str = "not clearly about the running task";
pub const REASON_CANNOT_STEER: &str = "this agent can't be steered";
pub const REASON_FILES: &str = "messages with files wait for their own turn";
pub const REASON_NOT_READY: &str = "the turn is not ready to read messages yet";
pub const REASON_PROVIDER_SWITCH: &str = "it goes to another provider";
pub const REASON_AGENT: &str = "sent by an agent";
pub const REASON_YOU_CHOSE: &str = "you chose";

/// What the rules look at. No message text leaves this struct in logs.
#[derive(Debug, Clone)]
pub struct FollowUpInput<'a> {
    pub requested: RequestedMode,
    pub setting: FollowUpSetting,
    pub text: &'a str,
    pub has_attachments: bool,
    pub switches_provider: bool,
    /// Sent by an agent (MCP) or an automation: always queued.
    pub from_agent: bool,
    pub can_steer: bool,
    pub state: &'a RunState,
}

/// Later stage between the rules and the fallback (a small model). None: no opinion.
pub trait FollowUpClassifier {
    fn classify(&self, input: &FollowUpInput<'_>) -> Option<FollowUpRouting>;
}

/// The run reads a steer now (`Running`) or right after its open card (`AwaitingInput`).
pub fn state_takes_steer(state: &RunState) -> bool {
    matches!(
        state,
        RunState::Running { .. } | RunState::AwaitingInput { .. }
    )
}

/// Words at the start of a message that correct or extend the running task, English and French.
const STEER_CUES: &[&str] = &[
    "no", "nope", "stop", "wait", "not that", "instead", "actually", "also", "and", "rather",
    "non", "attends", "pas ça", "pas ca", "aussi", "plutôt", "plutot", "en fait", "au lieu",
];

/// The message opens with a correction or extension cue ("no, ...", "also ...", "attends").
pub fn starts_with_steer_cue(text: &str) -> bool {
    let lower = text.trim_start().to_lowercase();
    STEER_CUES.iter().any(|cue| {
        lower.strip_prefix(cue).is_some_and(|rest| {
            // The cue is a whole word: "no," or "no " or "no" alone, not "notes".
            rest.chars()
                .next()
                .is_none_or(|c| !c.is_alphanumeric() && c != '\'' && c != '’')
        })
    })
}

/// Decides Queue or Steer. Hard limits first (what cannot be steered is queued whatever was
/// asked), then the user's choice, then the cue words, then the classifier, then Queue.
pub fn route(
    input: &FollowUpInput<'_>,
    classifier: Option<&dyn FollowUpClassifier>,
) -> FollowUpRouting {
    use DecidedBy::*;
    use RoutedMode::*;
    if input.requested == RequestedMode::Opposite {
        let usual = route(
            &FollowUpInput {
                requested: RequestedMode::Auto,
                ..input.clone()
            },
            classifier,
        );
        return match (usual.mode, usual.decided_by) {
            (Steer, _) => FollowUpRouting::new(Queue, User, REASON_YOU_CHOSE),
            // A hard limit (agent, provider, files, run state) still holds.
            (Queue, Rule) => usual,
            (Queue, _) => FollowUpRouting::new(Steer, User, REASON_YOU_CHOSE),
        };
    }
    if input.from_agent {
        return FollowUpRouting::new(Queue, Rule, REASON_AGENT);
    }
    let choice = match (input.requested, input.setting) {
        (RequestedMode::Queue, _) => Some(Queue),
        (RequestedMode::Steer, _) => Some(Steer),
        (RequestedMode::Auto | RequestedMode::Opposite, FollowUpSetting::Queue) => Some(Queue),
        (RequestedMode::Auto | RequestedMode::Opposite, FollowUpSetting::Steer) => Some(Steer),
        (
            RequestedMode::Auto | RequestedMode::Opposite,
            FollowUpSetting::Auto | FollowUpSetting::Ask,
        ) => None,
    };
    if choice == Some(Queue) {
        return FollowUpRouting::new(Queue, User, REASON_YOU_CHOSE);
    }
    if !input.can_steer {
        return FollowUpRouting::new(Queue, Rule, REASON_CANNOT_STEER);
    }
    if input.has_attachments {
        return FollowUpRouting::new(Queue, Rule, REASON_FILES);
    }
    if input.switches_provider {
        return FollowUpRouting::new(Queue, Rule, REASON_PROVIDER_SWITCH);
    }
    if !state_takes_steer(input.state) {
        return FollowUpRouting::new(Queue, Rule, REASON_NOT_READY);
    }
    if input.text.trim().is_empty() {
        return FollowUpRouting::new(Queue, Rule, REASON_FILES);
    }
    if choice == Some(Steer) {
        return FollowUpRouting::new(Steer, User, REASON_YOU_CHOSE);
    }
    if starts_with_steer_cue(input.text) {
        return FollowUpRouting::new(Steer, Rule, REASON_ABOUT_TASK);
    }
    if let Some(decided) = classifier.and_then(|c| c.classify(input)) {
        return decided;
    }
    FollowUpRouting::new(Queue, Fallback, REASON_NEW_TOPIC)
}

#[cfg(test)]
#[path = "follow_up_tests.rs"]
mod tests;
