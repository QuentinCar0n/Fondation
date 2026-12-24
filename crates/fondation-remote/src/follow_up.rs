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
pub const REASON_CORRECTS_WAITING: &str = "it corrects a message that still waits";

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
    /// The last message of the person still waits in the queue.
    pub last_message_waits: bool,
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

/// Words that stop the running task: about it even when another message waits.
const STOP_CUES: &[&str] = &[
    "stop", "wait", "hold on", "arrête", "arrete", "arrêtez", "arretez", "attends", "attendez",
    "attend",
];

/// Words at the start of a message that correct or extend the running task, English and French.
const STEER_CUES: &[&str] = &[
    "no", "nope", "not that", "instead", "actually", "also", "and", "rather", "but", "don't",
    "dont", "do not", "non", "pas ça", "pas ca", "aussi", "plutôt", "plutot", "en fait", "au lieu",
    "et", "mais", "ne",
];

/// A word said before the cue ("euh, non").
const FILLERS: &[&str] = &[
    "euh", "heu", "uh", "um", "hm", "hmm", "oh", "ah", "ok", "okay", "hey", "bon", "oops", "oups",
    "sorry", "pardon",
];

/// Openings that say "not now", whatever cue word they start with.
const LATER_PHRASES: &[&str] = &[
    "no rush",
    "no hurry",
    "non urgent",
    "non-urgent",
    "not urgent",
    "pas urgent",
];

/// Words that, right after a cue, put the message off ("and tomorrow remind me").
const LATER_WORDS: &[&str] = &["later", "tomorrow", "plus tard", "demain"];

/// What follows the first of `words` that opens `text` as a whole word: "no," or "no " or "no"
/// alone, not "notes".
fn after_word<'a>(text: &'a str, words: &[&str]) -> Option<&'a str> {
    words.iter().find_map(|w| {
        let rest = text.strip_prefix(w)?;
        rest.chars()
            .next()
            .is_none_or(|c| !c.is_alphanumeric() && c != '\'')
            .then(|| rest.trim_start_matches(|c: char| !c.is_alphanumeric()))
    })
}

/// What a message says to the running task, from its first words.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Cue {
    /// "stop", "attends".
    Stop,
    /// "no, ...", "also ...", "mais ...".
    Correction,
}

fn cue(text: &str) -> Option<Cue> {
    let lower = own_words(text).to_lowercase().replace('’', "'");
    let start = after_word(&lower, FILLERS).unwrap_or(&lower);
    if after_word(start, LATER_PHRASES).is_some() {
        return None;
    }
    if after_word(start, STOP_CUES).is_some() {
        return Some(Cue::Stop);
    }
    // "N'utilise pas ce fichier": the elided "ne" has no space after it.
    if start.starts_with("n'") {
        return Some(Cue::Correction);
    }
    let rest = after_word(start, STEER_CUES)?;
    after_word(rest, LATER_WORDS)
        .is_none()
        .then_some(Cue::Correction)
}

/// The words of the person: `text` without the quotes and context links the apps put first (the
/// quoted lines of the Mac, the links of the iPhone). A quote sent with a comment and no text:
/// the comment.
fn own_words(text: &str) -> String {
    let mut rest = text.trim_start();
    let mut comment = None;
    loop {
        if rest.starts_with('>') {
            rest = rest.split_once('\n').map_or("", |(_, r)| r).trim_start();
        } else if rest.starts_with(crate::screens_extras::CITATION_LINK_PREFIX)
            || (rest.starts_with("[Context: ") && is_context_link(rest))
        {
            // The name of a chip may hold a bracket: the link ends after its address.
            let address = rest.find("](").unwrap_or(0);
            let Some(end) = rest[address..].find(')').map(|at| address + at) else {
                break;
            };
            let (link, after) = (&rest[..end], &rest[end + 1..]);
            comment = crate::screens_extras::citation_comment(link).or(comment);
            rest = after.trim_start();
        } else {
            break;
        }
    }
    match comment {
        Some(c) if rest.is_empty() => c.trim_start().to_string(),
        _ => rest.to_string(),
    }
}

/// The link that opens `text` is a context chip, not a link the person wrote.
fn is_context_link(text: &str) -> bool {
    text.find(crate::screens_extras::CONTEXT_HREF)
        .is_some_and(|at| !text[..at].contains('\n'))
}

/// The message answers a passage of the agent.
fn has_quote(text: &str) -> bool {
    let t = text.trim_start();
    t.starts_with('>') || t.contains(crate::screens_extras::CITATION_LINK_PREFIX)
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
        return match usual.mode {
            Steer => FollowUpRouting::new(Queue, User, REASON_YOU_CHOSE),
            // The hard limits (agent, provider, files, run state) still hold.
            Queue => route(
                &FollowUpInput {
                    requested: RequestedMode::Steer,
                    ..input.clone()
                },
                classifier,
            ),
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
    match cue(input.text) {
        Some(Cue::Correction) if input.last_message_waits && !has_quote(input.text) => {
            return FollowUpRouting::new(Queue, Rule, REASON_CORRECTS_WAITING);
        }
        Some(_) => return FollowUpRouting::new(Steer, Rule, REASON_ABOUT_TASK),
        None => {}
    }
    if let Some(decided) = classifier.and_then(|c| c.classify(input)) {
        return decided;
    }
    FollowUpRouting::new(Queue, Fallback, REASON_NEW_TOPIC)
}

/// The turn starts and cannot read a message yet: where the message goes once it can, when that
/// is not the queue.
pub fn route_once_running(input: &FollowUpInput<'_>) -> Option<FollowUpRouting> {
    let RunState::Starting {
        run_id,
        started_at_ms,
        ..
    } = input.state
    else {
        return None;
    };
    let running = RunState::Running {
        run_id: run_id.clone(),
        started_at_ms: *started_at_ms,
        pending_steers: vec![],
    };
    let then = route(
        &FollowUpInput {
            state: &running,
            ..input.clone()
        },
        None,
    );
    (then.mode == RoutedMode::Steer).then_some(then)
}

#[cfg(test)]
#[path = "follow_up_tests.rs"]
mod tests;
