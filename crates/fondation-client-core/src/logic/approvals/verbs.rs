//! The one approval vocabulary (`ApprovalVerbs.swift`, `ApprovalCard.swift`): cards,
//! notifications and widgets take their words, symbols and scopes from here.

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::logic::swift;

/// Who asks.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ApprovalSubject {
    /// A command or a file change in a thread.
    Command,
    /// A bot acting on the machine.
    Bot,
}

/// What the machine receives.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum ApprovalScope {
    Once,
    Session,
    Decline,
}

impl ApprovalScope {
    /// Decision of `/child-approvals/{id}`.
    pub fn child_decision(self) -> &'static str {
        match self {
            ApprovalScope::Once => "accept",
            ApprovalScope::Session => "acceptForSession",
            ApprovalScope::Decline => "decline",
        }
    }

    /// The machine's word for the decision, also the end-to-end marker of an answered line.
    pub fn decision(self) -> &'static str {
        match self {
            ApprovalScope::Once => "approve_once",
            ApprovalScope::Session => "approve_session",
            ApprovalScope::Decline => "decline",
        }
    }

    pub fn approves(self) -> bool {
        self != ApprovalScope::Decline
    }

    pub(crate) fn outcome(self) -> &'static str {
        match self {
            ApprovalScope::Once => "Allowed",
            ApprovalScope::Session => "Allowed for this session",
            ApprovalScope::Decline => "Declined",
        }
    }
}

/// Reads `once`, `session`, `deny` or `decline`, in any case.
#[uniffi::export]
pub fn approval_scope(mode: String) -> Option<ApprovalScope> {
    match mode.to_lowercase().as_str() {
        "once" => Some(ApprovalScope::Once),
        "session" => Some(ApprovalScope::Session),
        "deny" | "decline" => Some(ApprovalScope::Decline),
        _ => None,
    }
}

/// The decision of an answered request.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ApprovalDecisionValue {
    ApproveOnce,
    ApproveSession,
    Deny {
        feedback: Option<String>,
    },
    /// A word of a newer machine. It reads as answered, never as allowed, and is never sent.
    Unknown,
}

impl ApprovalDecisionValue {
    pub fn of(v: &Value) -> Option<Self> {
        match v {
            Value::String(s) => Some(match s.as_str() {
                "approve_session" => Self::ApproveSession,
                "deny" => Self::Deny { feedback: None },
                "approve_once" => Self::ApproveOnce,
                _ => Self::Unknown,
            }),
            Value::Object(o) if !o.contains_key("deny") => Some(Self::Unknown),
            Value::Object(o) => Some(Self::Deny {
                feedback: o
                    .get("deny")
                    .and_then(|d| d.get("feedback")?.as_str())
                    .map(Into::into),
            }),
            _ => None,
        }
    }

    pub fn to_json(&self) -> Value {
        match self {
            Self::ApproveOnce => json!("approve_once"),
            Self::ApproveSession => json!("approve_session"),
            Self::Deny { feedback } => json!({ "deny": { "feedback": feedback } }),
            // No machine takes it: the send fails where the user sees it.
            Self::Unknown => Value::Null,
        }
    }

    /// `None`: a word this version does not know.
    pub fn scope(&self) -> Option<ApprovalScope> {
        match self {
            Self::ApproveOnce => Some(ApprovalScope::Once),
            Self::ApproveSession => Some(ApprovalScope::Session),
            Self::Deny { .. } => Some(ApprovalScope::Decline),
            Self::Unknown => None,
        }
    }

    fn note(&self) -> Option<&str> {
        match self {
            Self::Deny { feedback } => feedback.as_deref().map(swift::trim_spaces),
            _ => None,
        }
    }

    /// Nobody answered in time: on the wire it is a decline with a note of the machine.
    fn expired(&self) -> bool {
        self.note()
            .is_some_and(|n| n == "timeout" || n.starts_with("Expired"))
    }

    /// The run stopped before an answer.
    fn stopped(&self) -> bool {
        self.note() == Some("stopped")
    }
}

/// How an answered request reads: `None` for one that closed without a decision.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ApprovalOutcome {
    /// `Allowed`, `Allowed for this session`, `Declined`, `Expired`, `Stopped`, or `Answered`
    /// for a decision this version does not know.
    pub word: String,
    /// `checkmark`, `xmark`, `clock`, `stop` or `info.circle` (SF Symbols of the Apple apps).
    pub symbol: String,
    /// The machine's word, for the end-to-end marker; empty without a known decision.
    pub decision: String,
}

#[uniffi::export]
pub fn approval_outcome(decision: Option<ApprovalDecisionValue>) -> ApprovalOutcome {
    let d = decision.as_ref();
    let stopped = d.is_some_and(|d| d.stopped());
    let scope = d
        .filter(|d| !d.stopped() && !d.expired())
        .and_then(|d| d.scope());
    let (word, symbol) = match scope {
        _ if stopped => ("Stopped", "stop"),
        _ if d == Some(&ApprovalDecisionValue::Unknown) => ("Answered", "info.circle"),
        None => ("Expired", "clock"),
        Some(s @ ApprovalScope::Decline) => (s.outcome(), "xmark"),
        Some(s) => (s.outcome(), "checkmark"),
    };
    ApprovalOutcome {
        word: word.into(),
        symbol: symbol.into(),
        decision: d
            .and_then(|d| d.scope())
            .map_or("", ApprovalScope::decision)
            .into(),
    }
}

/// The gray line of an answer: `Allowed for this session · git push`.
#[uniffi::export]
pub fn approval_trace(scope: Option<ApprovalScope>, action: String) -> String {
    let word = scope.map_or("Expired", ApprovalScope::outcome);
    match swift::trim(&action) {
        "" => word.into(),
        a => format!("{word} · {a}"),
    }
}

/// One verb a person answers with.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ApprovalVerb {
    Allow,
    NotNow,
    AllowOnce,
    AllowSession,
    AlwaysAllowApp,
    DeclineWithNote,
}

impl ApprovalVerb {
    /// The same for a thread and for a bot.
    pub fn scope(self) -> ApprovalScope {
        match self {
            Self::Allow | Self::AllowOnce => ApprovalScope::Once,
            Self::AllowSession | Self::AlwaysAllowApp => ApprovalScope::Session,
            Self::NotNow | Self::DeclineWithNote => ApprovalScope::Decline,
        }
    }
}

/// A button or a menu line.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ApprovalChoice {
    pub verb: ApprovalVerb,
    pub scope: ApprovalScope,
    pub title: String,
    pub symbol: String,
    /// For a screen reader.
    pub hint: String,
}

fn choice(verb: ApprovalVerb, app: Option<&str>) -> ApprovalChoice {
    use ApprovalVerb::*;
    let (title, symbol) = match verb {
        Allow => ("Allow".to_string(), "checkmark"),
        NotNow => ("Not now".into(), "xmark"),
        AllowOnce => ("Allow once".into(), "checkmark"),
        AllowSession => ("Allow for this session".into(), "checkmark.circle"),
        AlwaysAllowApp => (
            match swift::trim(app.unwrap_or_default()) {
                "" => "Always allow this app".into(),
                app => format!("Always allow {app}"),
            },
            "checkmark.seal",
        ),
        DeclineWithNote => ("Decline with a note…".into(), "text.bubble"),
    };
    let hint = match (verb.scope(), verb) {
        (ApprovalScope::Once, _) => "Allows this action once",
        (_, AlwaysAllowApp) => "Allows this app from now on",
        (ApprovalScope::Session, _) => "Allows this action and the rest of the task",
        (_, DeclineWithNote) => "Declines and tells the agent why",
        _ => "Declines this action",
    };
    ApprovalChoice {
        verb,
        scope: verb.scope(),
        title,
        symbol: symbol.into(),
        hint: hint.into(),
    }
}

/// What a card offers.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ApprovalChoices {
    /// The two buttons, the secondary one first.
    pub buttons: Vec<ApprovalChoice>,
    /// The "More options" menu, in order.
    pub more: Vec<ApprovalChoice>,
}

/// `app_name`: the app of a bot's card not yet always allowed. `allows_note`: the endpoint takes
/// a note.
#[uniffi::export]
pub fn approval_choices(
    subject: ApprovalSubject,
    app_name: Option<String>,
    allows_note: bool,
) -> ApprovalChoices {
    use ApprovalVerb::*;
    let app = app_name.as_deref().filter(|a| !a.is_empty());
    let always = subject == ApprovalSubject::Bot && app.is_some();
    ApprovalChoices {
        buttons: vec![choice(NotNow, None), choice(Allow, None)],
        more: [
            Some(AllowOnce),
            Some(AllowSession),
            always.then_some(AlwaysAllowApp),
            allows_note.then_some(DeclineWithNote),
        ]
        .into_iter()
        .flatten()
        .map(|v| choice(v, app))
        .collect(),
    }
}

/// Fixed words around the verbs.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ApprovalWords {
    pub header: String,
    pub more_options: String,
    pub cannot_respond: String,
    pub cannot_answer: String,
    pub note_title: String,
    pub note_prompt: String,
    pub note_placeholder: String,
    pub note_send: String,
    pub cancel: String,
}

pub const HEADER: &str = "Needs your OK";
pub const CANNOT_RESPOND: &str = "This connection cannot respond to approvals.";

#[uniffi::export]
pub fn approval_words() -> ApprovalWords {
    ApprovalWords {
        header: HEADER.into(),
        more_options: "More options".into(),
        cannot_respond: CANNOT_RESPOND.into(),
        cannot_answer: "This connection cannot submit answers.".into(),
        note_title: "Decline with a note".into(),
        note_prompt: "Tell the agent what to do instead.".into(),
        note_placeholder: "Note".into(),
        note_send: "Decline".into(),
        cancel: "Cancel".into(),
    }
}

/// The decision a verb sends. The note goes only with a decline, trimmed, when it is not empty.
#[uniffi::export]
pub fn approval_answer(verb: ApprovalVerb, note: Option<String>) -> ApprovalDecisionValue {
    match verb.scope() {
        ApprovalScope::Once => ApprovalDecisionValue::ApproveOnce,
        ApprovalScope::Session => ApprovalDecisionValue::ApproveSession,
        ApprovalScope::Decline => ApprovalDecisionValue::Deny {
            feedback: note
                .map(|n| swift::trim(&n).to_string())
                .filter(|n| !n.is_empty()),
        },
    }
}

/// The `respond_approval` command, for `/api/dispatch`.
#[uniffi::export]
pub fn respond_approval_command(
    thread_id: String,
    request_id: String,
    decision: ApprovalDecisionValue,
) -> String {
    json!({
        "type": "respond_approval",
        "thread_id": thread_id,
        "request_id": request_id,
        "decision": decision.to_json(),
    })
    .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allow_means_once_for_every_subject() {
        for (verb, scope) in [
            (ApprovalVerb::Allow, ApprovalScope::Once),
            (ApprovalVerb::NotNow, ApprovalScope::Decline),
            (ApprovalVerb::DeclineWithNote, ApprovalScope::Decline),
            (ApprovalVerb::AllowOnce, ApprovalScope::Once),
            (ApprovalVerb::AllowSession, ApprovalScope::Session),
            (ApprovalVerb::AlwaysAllowApp, ApprovalScope::Session),
        ] {
            assert_eq!(verb.scope(), scope);
        }
    }

    fn titles(list: &[ApprovalChoice]) -> Vec<&str> {
        list.iter().map(|c| c.title.as_str()).collect()
    }
    fn more(subject: ApprovalSubject, app: Option<&str>, note: bool) -> ApprovalChoices {
        approval_choices(subject, app.map(Into::into), note)
    }

    #[test]
    fn titles_and_more_menu() {
        let c = more(ApprovalSubject::Bot, Some("TextEdit"), true);
        assert_eq!(titles(&c.buttons), ["Not now", "Allow"]);
        assert_eq!(
            titles(&c.more),
            [
                "Allow once",
                "Allow for this session",
                "Always allow TextEdit",
                "Decline with a note…"
            ]
        );
        assert_eq!(c.more[2].hint, "Allows this app from now on");
        assert_eq!(c.more[3].hint, "Declines and tells the agent why");
        for (subject, app) in [
            (ApprovalSubject::Command, Some("TextEdit")),
            (ApprovalSubject::Bot, None),
        ] {
            assert_eq!(
                titles(&more(subject, app, true).more),
                [
                    "Allow once",
                    "Allow for this session",
                    "Decline with a note…"
                ]
            );
        }
        assert_eq!(more(ApprovalSubject::Command, None, false).more.len(), 2);
        assert_eq!(
            choice(ApprovalVerb::AlwaysAllowApp, Some(" ")).title,
            "Always allow this app"
        );
        assert_eq!(approval_words().header, "Needs your OK");
    }

    #[test]
    fn wire_values() {
        let all = [
            ApprovalScope::Once,
            ApprovalScope::Session,
            ApprovalScope::Decline,
        ];
        assert_eq!(
            all.map(ApprovalScope::decision),
            ["approve_once", "approve_session", "decline"]
        );
        assert_eq!(
            all.map(ApprovalScope::child_decision),
            ["accept", "acceptForSession", "decline"]
        );
        assert_eq!(approval_scope("Deny".into()), Some(ApprovalScope::Decline));
        assert_eq!(
            approval_scope("session".into()),
            Some(ApprovalScope::Session)
        );
        assert_eq!(approval_scope("bogus".into()), None);
        assert_eq!(all.map(ApprovalScope::approves), [true, true, false]);
        let read = |s: &str| ApprovalDecisionValue::of(&serde_json::from_str(s).unwrap());
        let deny = |f: Option<&str>| {
            Some(ApprovalDecisionValue::Deny {
                feedback: f.map(Into::into),
            })
        };
        assert_eq!(
            read(r#""approve_once""#),
            Some(ApprovalDecisionValue::ApproveOnce)
        );
        for newer in [r#""refused_by_policy""#, r#"{"later":{}}"#] {
            assert_eq!(read(newer), Some(ApprovalDecisionValue::Unknown));
        }
        assert_eq!(read(r#""deny""#), deny(None));
        assert_eq!(read(r#"{"deny":{"feedback":"no"}}"#), deny(Some("no")));
        assert_eq!(read(r#"{"deny":{}}"#), deny(None));
        assert_eq!(read("null"), None);
    }

    /// The daemon reads what is sent.
    #[test]
    fn the_command_is_the_protocols() {
        for verb in [
            ApprovalVerb::Allow,
            ApprovalVerb::AllowSession,
            ApprovalVerb::NotNow,
        ] {
            let json =
                respond_approval_command("t".into(), "r".into(), approval_answer(verb, None));
            serde_json::from_str::<fondation_protocol::OrchestrationCommand>(&json).unwrap();
        }
        // A word nobody knows approves nothing: the machine refuses the command.
        let unknown = ApprovalDecisionValue::Unknown;
        let json = respond_approval_command("t".into(), "r".into(), unknown);
        assert!(serde_json::from_str::<fondation_protocol::OrchestrationCommand>(&json).is_err());
    }

    #[test]
    fn outcome_and_trace() {
        use ApprovalScope::*;
        assert_eq!(
            approval_trace(Some(Session), "git push".into()),
            "Allowed for this session · git push"
        );
        assert_eq!(approval_trace(Some(Once), "  ".into()), "Allowed");
        assert_eq!(approval_trace(Some(Decline), String::new()), "Declined");
        assert_eq!(approval_trace(None, String::new()), "Expired");
    }

    #[test]
    fn unanswered_request_reads_expired() {
        let deny = |f: Option<&str>| {
            Some(ApprovalDecisionValue::Deny {
                feedback: f.map(Into::into),
            })
        };
        for (decision, word, symbol, wire) in [
            (
                deny(Some("Expired: the agent no longer waits for this answer.")),
                "Expired",
                "clock",
                "decline",
            ),
            (deny(Some("timeout")), "Expired", "clock", "decline"),
            (deny(Some("stopped")), "Stopped", "stop", "decline"),
            (deny(None), "Declined", "xmark", "decline"),
            (deny(Some("use staging")), "Declined", "xmark", "decline"),
            (None, "Expired", "clock", ""),
            (
                Some(ApprovalDecisionValue::Unknown),
                "Answered",
                "info.circle",
                "",
            ),
            (
                Some(ApprovalDecisionValue::ApproveOnce),
                "Allowed",
                "checkmark",
                "approve_once",
            ),
            (
                Some(ApprovalDecisionValue::ApproveSession),
                "Allowed for this session",
                "checkmark",
                "approve_session",
            ),
        ] {
            let o = approval_outcome(decision);
            assert_eq!(
                (o.word.as_str(), o.symbol.as_str(), o.decision.as_str()),
                (word, symbol, wire)
            );
        }
    }

    #[test]
    fn answer_keeps_note_only_when_declining() {
        let deny = |f: Option<&str>| ApprovalDecisionValue::Deny {
            feedback: f.map(Into::into),
        };
        let answer = |v, n: &str| approval_answer(v, Some(n.into()));
        assert_eq!(
            answer(ApprovalVerb::DeclineWithNote, "  use main  "),
            deny(Some("use main"))
        );
        assert_eq!(answer(ApprovalVerb::DeclineWithNote, "  "), deny(None));
        assert_eq!(
            answer(ApprovalVerb::Allow, "x"),
            ApprovalDecisionValue::ApproveOnce
        );
    }
}
