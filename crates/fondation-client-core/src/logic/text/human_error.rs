//! Human errors first (`HumanError.swift`, `FondationErrorText.swift`): a clear title, the cause
//! in one line, the raw text kept for "Details". One mapping from the daemon's error codes.

use crate::logic::machine_words::{machine_word, words};
use serde_json::{Map, Value};

use crate::logic::swift;

/// An error as the user reads it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HumanError {
    /// `Sign in to Claude`, `This chat's folder is missing`.
    pub title: String,
    /// What happened, in one line.
    pub cause: String,
    /// The raw text; `None` when it says nothing more than the cause.
    pub details: Option<String>,
    /// Trying the same thing again can work (network, limits, busy servers).
    pub retryable: bool,
}

/// Longest cause, in characters.
const CAUSE_MAX: usize = 160;
/// `RestartResume.code`.
pub const RESTARTED_CODE: &str = "daemon_restarted";
const THE_AGENT: &str = "The agent";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    SignIn,
    UsageLimit,
    RateLimit,
    Overloaded,
    Network,
    ThreadDirMissing,
    WorktreeFailed,
    SessionMissing,
    ModelUnavailable,
    ContextTooLong,
    NeedsUpdate,
    Stopped,
    NoOutput,
    Interrupted,
    Restarted,
    Verification,
    ProviderMissing,
    Forbidden,
    NotFound,
    Generic,
}

impl Kind {
    fn of(code: &str) -> Kind {
        match code {
            "auth" | "provider_auth" | "unauthorized" | "sign_in" | "missing_api_key"
            | "token_refused" => Kind::SignIn,
            "usage_limit"
            | "paused_usage_limit"
            | "quota"
            | "monthly_limit"
            | "run_quota"
            | "subscription_sharing_usage_limit_exceeded" => Kind::UsageLimit,
            "rate_limit" => Kind::RateLimit,
            "overloaded" => Kind::Overloaded,
            "network" | "timeout" | "handshake_timeout" => Kind::Network,
            "thread_dir_missing" | "thr_missing" => Kind::ThreadDirMissing,
            "worktree_failed" => Kind::WorktreeFailed,
            "session_missing" | "resume_target_not_found" => Kind::SessionMissing,
            "model_not_found" | "model_vendor_mismatch" => Kind::ModelUnavailable,
            "context_window_exceeded" => Kind::ContextTooLong,
            "cli_option" | "permission_tool" => Kind::NeedsUpdate,
            "provider_exited" | "killed" | "crash_early" | "crash_partial" => Kind::Stopped,
            "provider_no_output" => Kind::NoOutput,
            "interrupted" => Kind::Interrupted,
            RESTARTED_CODE => Kind::Restarted,
            "provider_verification" => Kind::Verification,
            "provider_not_found" => Kind::ProviderMissing,
            "forbidden" => Kind::Forbidden,
            "not_found" => Kind::NotFound,
            _ => Kind::Generic,
        }
    }

    fn title(self, name: &str) -> String {
        match self {
            Kind::SignIn if name == THE_AGENT => "Sign in needed".into(),
            Kind::SignIn => format!("Sign in to {name}"),
            Kind::UsageLimit => format!("{name} usage limit reached"),
            Kind::RateLimit => format!("{name} is rate limited"),
            Kind::Overloaded => format!("{name} is busy"),
            Kind::Network => format!("{name} can't reach its servers"),
            Kind::ThreadDirMissing => "This chat's folder is missing".into(),
            Kind::WorktreeFailed => "Couldn't prepare the worktree".into(),
            Kind::SessionMissing => "Previous session not found".into(),
            Kind::ModelUnavailable => "Model not available".into(),
            Kind::ContextTooLong => "This chat is too long for the model".into(),
            Kind::NeedsUpdate => format!("{name} needs an update"),
            Kind::Stopped => format!("{name} stopped before finishing"),
            Kind::NoOutput => format!("{name} stopped answering"),
            Kind::Interrupted => "Turn interrupted".into(),
            Kind::Restarted => "Interrupted by restart".into(),
            Kind::Verification => "Account needs verification".into(),
            Kind::ProviderMissing => "Account not found".into(),
            Kind::Forbidden => "Not allowed on this connection".into(),
            Kind::NotFound => "Not found".into(),
            Kind::Generic => format!("{name} couldn't respond"),
        }
    }

    fn fallback_cause(self, name: &str) -> String {
        match self {
            Kind::SignIn => {
                return format!(
                    "{name} isn't signed in on this {mac}.",
                    mac = machine_word(None)
                );
            }
            Kind::UsageLimit => "Try again later.",
            Kind::RateLimit => "Too many requests. Try again in a minute.",
            Kind::Overloaded => "The provider's servers are overloaded. Try again in a minute.",
            Kind::Network => return words("Check the Mac's network connection."),
            Kind::ThreadDirMissing => {
                "The folder was moved or deleted. Restore it or move the chat to another project."
            }
            Kind::WorktreeFailed => "Git couldn't create the worktree for this chat.",
            Kind::SessionMissing => "Send again to start a new session.",
            Kind::ModelUnavailable => "Pick another model for this account.",
            Kind::ContextTooLong => "Start a new chat or compact this one.",
            Kind::NeedsUpdate => "Update the agent's command line tool, then try again.",
            Kind::Stopped => "The agent stopped without finishing the turn.",
            Kind::NoOutput => "The agent sent nothing for too long.",
            Kind::Interrupted => "The turn was stopped.",
            Kind::Restarted => "Fondation restarted while this turn was running.",
            Kind::Verification => "Verify the account, then try again.",
            Kind::ProviderMissing => "This chat's account no longer exists. Pick another one.",
            Kind::Forbidden => "This device isn't allowed to do that.",
            Kind::NotFound => "It may have been deleted.",
            Kind::Generic => "It stopped without giving a reason.",
        }
        .into()
    }

    fn retryable(self) -> bool {
        !matches!(
            self,
            Kind::ThreadDirMissing
                | Kind::ModelUnavailable
                | Kind::NeedsUpdate
                | Kind::ProviderMissing
                | Kind::Forbidden
                | Kind::NotFound
                | Kind::ContextTooLong
        )
    }
}

/// `Replay (Deterministic)` gives `Replay`; nothing gives `The agent`.
#[uniffi::export]
pub fn short_agent_name(agent: Option<String>) -> String {
    let agent = agent.unwrap_or_default();
    let mut s = swift::trim(&agent);
    if let Some(open) = s.find('(').filter(|i| *i > 0) {
        s = swift::trim_spaces(&s[..open]);
    }
    if s.is_empty() { THE_AGENT } else { s }.into()
}

/// The error of a failed turn or a refused request, from the daemon's `code` and `message`.
/// `agent`: the label of the provider.
#[uniffi::export]
pub fn describe_error(
    code: Option<String>,
    message: Option<String>,
    detail: Option<String>,
    agent: Option<String>,
) -> HumanError {
    let kind = Kind::of(&swift::trim(&code.unwrap_or_default()).to_lowercase());
    let message = message.unwrap_or_default();
    let raw = swift::trim(&message);
    let name = short_agent_name(agent);
    let cause = error_cause(raw.into()).unwrap_or_else(|| kind.fallback_cause(&name));
    let detail = detail.unwrap_or_default();
    let details: Vec<&str> = [raw, swift::trim(&detail)]
        .into_iter()
        .enumerate()
        .filter(|(i, t)| !t.is_empty() && (*i > 0 || *t != cause))
        .map(|(_, t)| t)
        .collect();
    HumanError {
        title: kind.title(&name),
        details: (!details.is_empty()).then(|| details.join("\n\n")),
        cause,
        retryable: kind.retryable(),
    }
}

/// The title alone, for lists and banners.
#[uniffi::export]
pub fn error_title(code: Option<String>, agent: Option<String>) -> String {
    Kind::of(&code.unwrap_or_default().to_lowercase()).title(&short_agent_name(agent))
}

/// One readable line out of a raw message: the `message` of a JSON body, else its HTTP status,
/// else the first line of plain text.
#[uniffi::export]
pub fn error_cause(raw: String) -> Option<String> {
    let text = swift::trim(&raw);
    if text.is_empty() {
        return None;
    }
    let body = match (text.find('{'), text.rfind('}')) {
        (Some(a), Some(b)) if a < b => swift::json_object(&text[a..=b]),
        _ => None,
    };
    let Some(body) = body else {
        return Some(one_line(text));
    };
    if let Some(m) = json_message(&body) {
        return Some(one_line(m));
    }
    Some(match json_status(&body).or_else(|| http_status(text)) {
        Some(s) => format!("The provider returned an error ({s})."),
        None => "The provider returned an error.".into(),
    })
}

fn json_message(o: &Map<String, Value>) -> Option<&str> {
    let text = |o: &'_ Map<String, Value>, k: &str| -> Option<String> {
        let s = swift::trim(o.get(k)?.as_str()?);
        (!s.is_empty()).then(|| s.to_string())
    };
    // The keys are looked up first, then borrowed, so that one closure serves both levels.
    let pick = |o: &Map<String, Value>, keys: &[&'static str]| {
        keys.iter().copied().find(|k| text(o, k).is_some())
    };
    if let Some(Value::Object(nested)) = o.get("error")
        && let Some(k) = pick(nested, &["message", "detail"])
    {
        return nested[k].as_str().map(swift::trim);
    }
    pick(o, &["message", "error", "detail"]).and_then(|k| o[k].as_str().map(swift::trim))
}

fn json_status(o: &Map<String, Value>) -> Option<i64> {
    ["status", "status_code", "statusCode", "http_status"]
        .iter()
        .filter_map(|k| swift::as_int(o.get(*k)?))
        .find(|n| (400..600).contains(n))
        .or_else(|| json_status(o.get("error")?.as_object()?))
}

/// A 4xx or 5xx status written as a word of the text (`API Error: 500 {...}`).
fn http_status(text: &str) -> Option<i64> {
    text.split(|c: char| !(c.is_alphanumeric() || c == '_'))
        .find(|w| {
            w.len() == 3 && w.starts_with(['4', '5']) && w.bytes().all(|b| b.is_ascii_digit())
        })
        .and_then(|w| w.parse().ok())
}

/// First non-empty line, cut at 160 characters.
fn one_line(s: &str) -> String {
    let line = swift::lines(s)
        .map(swift::trim_spaces)
        .find(|l| !l.is_empty())
        .unwrap_or_default();
    if swift::count(line) <= CAUSE_MAX {
        return line.into();
    }
    format!(
        "{}…",
        swift::trim_spaces(swift::prefix(line, CAUSE_MAX - 1))
    )
}

/// Why a request to the machine failed, as the platform's network stack reports it. Each app
/// maps its own exceptions to these.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum NetworkFailure {
    /// No network, lost connection, data not allowed, roaming off.
    DeviceOffline,
    /// Host not found, refused or silent.
    NotAnswering,
    /// TLS, certificate or authentication refused.
    SecureLink,
    /// The answer is not HTTP, or was cut.
    BadAnswer,
    /// The answer came but does not decode.
    UnknownFormat,
}

/// Another failure keeps the platform's own text.
#[uniffi::export]
pub fn network_failure_text(failure: NetworkFailure) -> String {
    let text = match failure {
        NetworkFailure::DeviceOffline => "This device is offline. Check Wi-Fi or mobile data.",
        NetworkFailure::NotAnswering => {
            "Your Mac isn't answering. Check that it's awake and that Fondation is open."
        }
        NetworkFailure::SecureLink => {
            "The secure link to your Mac failed. Pair this device again in Settings."
        }
        NetworkFailure::BadAnswer => {
            "Your Mac sent an answer this app can't read. Try again, or update Fondation on both devices."
        }
        NetworkFailure::UnknownFormat => {
            "Your Mac sent an answer this app can't read. Update Fondation on both devices."
        }
    };
    words(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn title(code: Option<&str>, agent: Option<&str>) -> String {
        error_title(code.map(Into::into), agent.map(Into::into))
    }
    fn describe(
        code: Option<&str>,
        message: Option<&str>,
        detail: Option<&str>,
        agent: Option<&str>,
    ) -> HumanError {
        let s = |v: Option<&str>| v.map(String::from);
        describe_error(s(code), s(message), s(detail), s(agent))
    }

    #[test]
    fn known_codes_have_human_titles() {
        for (code, agent, text) in [
            ("thread_dir_missing", None, "This chat's folder is missing"),
            ("auth", Some("Claude"), "Sign in to Claude"),
            ("provider_auth", Some("Codex"), "Sign in to Codex"),
            ("auth", None, "Sign in needed"),
            ("rate_limit", Some("Claude"), "Claude is rate limited"),
            ("usage_limit", Some("Codex"), "Codex usage limit reached"),
            ("overloaded", Some("Claude"), "Claude is busy"),
            ("network", Some("Claude"), "Claude can't reach its servers"),
            ("model_not_found", None, "Model not available"),
            ("cli_option", Some("Claude"), "Claude needs an update"),
            (
                "provider_exited",
                Some("Codex"),
                "Codex stopped before finishing",
            ),
            (RESTARTED_CODE, None, "Interrupted by restart"),
            (
                "context_window_exceeded",
                None,
                "This chat is too long for the model",
            ),
        ] {
            assert_eq!(title(Some(code), agent), text);
        }
    }

    #[test]
    fn unknown_codes_fall_back_to_couldnt_respond() {
        assert_eq!(
            title(Some("provider_error"), Some("Claude")),
            "Claude couldn't respond"
        );
        assert_eq!(title(None, None), "The agent couldn't respond");
        assert_eq!(title(Some("AUTH"), Some("Claude")), "Sign in to Claude");
    }

    #[test]
    fn provider_label_loses_its_parenthesis() {
        for (label, name) in [
            (Some("Replay (Deterministic)"), "Replay"),
            (Some("Claude Work"), "Claude Work"),
            (Some("(odd)"), "(odd)"),
            (None, "The agent"),
            (Some("  "), "The agent"),
        ] {
            assert_eq!(short_agent_name(label.map(Into::into)), name);
        }
    }

    #[test]
    fn json_body_gives_its_message_and_stays_in_details() {
        let raw = r#"{"type":"error","error":{"type":"overloaded_error","message":"The provider is overloaded. Try again in a moment.","details":{"hint":"This is the full error body"}}}"#;
        let e = describe(
            Some("replay_failure"),
            Some(raw),
            None,
            Some("Replay (Deterministic)"),
        );
        assert_eq!(e.title, "Replay couldn't respond");
        assert_eq!(
            e.cause,
            "The provider is overloaded. Try again in a moment."
        );
        assert_eq!(e.details.as_deref(), Some(raw));
    }

    #[test]
    fn json_without_message_gives_the_http_status() {
        for (raw, text) in [
            (
                r#"{"status":500,"body":"x"}"#,
                "The provider returned an error (500).",
            ),
            (
                r#"{"error":{"statusCode":429}}"#,
                "The provider returned an error (429).",
            ),
            (
                r#"API Error: 502 {"type":"error"}"#,
                "The provider returned an error (502).",
            ),
            (r#"Codex: {"foo":1}"#, "The provider returned an error."),
            (r#"{"foo":1}"#, "The provider returned an error."),
            (r#"{"error":"Thread not found"}"#, "Thread not found"),
            (r#"{"error":{"detail":" D "},"message":"M"}"#, "D"),
        ] {
            assert_eq!(error_cause(raw.into()).as_deref(), Some(text), "{raw}");
        }
    }

    #[test]
    fn plain_text_keeps_its_first_line_cut() {
        assert_eq!(
            error_cause("  \nFirst line\nsecond".into()).as_deref(),
            Some("First line")
        );
        assert_eq!(error_cause("".into()), None);
        let cut = error_cause("a".repeat(400)).unwrap();
        assert_eq!(swift::count(&cut), CAUSE_MAX);
        assert!(cut.ends_with('…'));
    }

    #[test]
    fn daemon_message_is_the_cause_and_detail_stays_for_details() {
        let text = "The thread's folder /tmp/x no longer exists. Restore it or move the thread to another project, then send the message again.";
        let e = describe(Some("thread_dir_missing"), Some(text), None, None);
        assert_eq!(e.title, "This chat's folder is missing");
        assert!(
            e.cause
                .starts_with("The thread's folder /tmp/x no longer exists.")
        );
        assert_eq!((e.details, e.retryable), (None, false));
        let e = describe(
            Some("auth"),
            Some("Not signed in."),
            Some("Exit code: 1"),
            Some("Claude"),
        );
        assert_eq!(e.cause, "Not signed in.");
        assert_eq!(e.details.as_deref(), Some("Exit code: 1"));
    }

    #[test]
    fn empty_message_uses_the_codes_own_cause() {
        for (code, message, agent, cause) in [
            (
                Some("network"),
                Some(""),
                Some("Claude"),
                "Check the Mac's network connection.",
            ),
            (
                Some("rate_limit"),
                None,
                None,
                "Too many requests. Try again in a minute.",
            ),
            (
                Some("auth"),
                None,
                Some("Codex"),
                "Codex isn't signed in on this Mac.",
            ),
            (None, None, None, "It stopped without giving a reason."),
        ] {
            let e = describe(code, message, None, agent);
            assert_eq!((e.cause.as_str(), e.retryable), (cause, true));
        }
    }

    /// Written from `FondationErrorText.swift`.
    #[test]
    fn network_failures_say_what_to_check() {
        assert!(
            network_failure_text(NetworkFailure::DeviceOffline)
                .starts_with("This device is offline.")
        );
        assert_ne!(
            network_failure_text(NetworkFailure::BadAnswer),
            network_failure_text(NetworkFailure::UnknownFormat)
        );
    }
}
