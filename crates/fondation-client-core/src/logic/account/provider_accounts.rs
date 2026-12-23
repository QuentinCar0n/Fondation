//! Several Claude and Codex accounts on one machine (`ProviderAccounts.swift`,
//! `FondationAPI+ProviderAccounts.swift`).

use serde::Deserialize;
use serde_json::{Map, Value, json};

use crate::logic::error::LogicError;
use crate::logic::plan::{CallPlan, body_or_http, is_ok, read, segment};
use crate::logic::swift;
use crate::request::RequestMethod;

/// One usage window, as the limits report reads it.
#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct ProviderAccountUsage {
    pub id: String,
    pub label: String,
    pub used_percent: Option<f64>,
    pub window_minutes: Option<i64>,
    pub resets_at_ms: Option<i64>,
}

/// A shared link the machine could not make: a real file is in its place.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct ProviderAccountProblem {
    pub item: String,
    pub path: String,
    pub issue: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize, uniffi::Record)]
pub struct ProviderAccount {
    pub id: String,
    pub provider: String,
    pub label: String,
    /// `#3b82f6`.
    pub color: Option<String>,
    /// `main`, `managed` or `external`.
    #[serde(default, deserialize_with = "kind")]
    pub kind: String,
    #[serde(default, deserialize_with = "or_default")]
    pub config_dir: String,
    /// Ids of `provider_account_shares`.
    #[serde(default, deserialize_with = "or_default")]
    pub shared: Vec<String>,
    #[serde(default, deserialize_with = "or_default")]
    pub instance_id: String,
    #[serde(default, deserialize_with = "or_default")]
    pub created_at_ms: i64,
    pub last_used_at_ms: Option<i64>,
    #[serde(default, deserialize_with = "or_default")]
    pub signed_in: bool,
    pub plan: Option<String>,
    pub limited_until_ms: Option<i64>,
    #[serde(default, deserialize_with = "or_default")]
    pub usage: Vec<ProviderAccountUsage>,
    pub same_account_as: Option<String>,
    #[serde(default, deserialize_with = "or_default")]
    pub problems: Vec<ProviderAccountProblem>,
}

/// `decodeIfPresent ?? default`: null and absent give the default, another type is an error.
fn or_default<'de, D, T>(d: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Deserialize<'de> + Default,
{
    Ok(Option::<T>::deserialize(d)?.unwrap_or_default())
}

fn kind<'de, D: serde::Deserializer<'de>>(d: D) -> Result<String, D::Error> {
    Ok(Option::<String>::deserialize(d)?.unwrap_or_default())
}

impl ProviderAccount {
    /// The machine skips it until `limited_until_ms`.
    fn is_limited(&self, now_ms: i64) -> bool {
        self.limited_until_ms.is_some_and(|until| until > now_ms)
    }
}

/// `GET /api/accounts`.
#[uniffi::export]
pub fn provider_accounts(json: String) -> Result<Vec<ProviderAccount>, LogicError> {
    let mut list: Vec<ProviderAccount> = read(&json)?;
    for a in &mut list {
        if a.kind.is_empty() {
            a.kind = "managed".into();
        }
        if a.instance_id.is_empty() {
            a.instance_id = a.id.clone();
        }
    }
    Ok(list)
}

/// What an account can share with the main folder, or a color for a new one.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProviderAccountChoice {
    pub id: String,
    pub label: String,
}

fn choices(list: &[(&str, &str)]) -> Vec<ProviderAccountChoice> {
    let choice = |(id, label): &(&str, &str)| ProviderAccountChoice {
        id: (*id).into(),
        label: (*label).into(),
    };
    list.iter().map(choice).collect()
}

/// In the order of the screen.
#[uniffi::export]
pub fn provider_account_shares() -> Vec<ProviderAccountChoice> {
    choices(&[
        ("instructions", "Instructions"),
        ("memory", "Memory and history"),
        ("mcp", "MCP servers"),
        ("skills", "Skills, agents and commands"),
        ("settings", "Settings and hooks"),
    ])
}

const COLORS: [(&str, &str); 8] = [
    ("#3b82f6", "Blue"),
    ("#22c55e", "Green"),
    ("#f59e0b", "Amber"),
    ("#ef4444", "Red"),
    ("#a855f7", "Purple"),
    ("#14b8a6", "Teal"),
    ("#ec4899", "Pink"),
    ("#64748b", "Slate"),
];

/// Colors of a new account; the machine takes the first one not used.
#[uniffi::export]
pub fn provider_account_colors() -> Vec<ProviderAccountChoice> {
    choices(&COLORS)
}

/// What a screen reader says for a color.
#[uniffi::export]
pub fn provider_account_color_name(hex: String) -> String {
    let hex = hex.to_lowercase();
    let found = COLORS.iter().find(|(h, _)| *h == hex);
    found.map_or("Custom color", |(_, name)| name).into()
}

/// A provider the machine has, by its instance.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProviderInstanceName {
    pub instance_id: String,
    pub label: String,
}

/// The account a thread runs on, for its header and the model picker.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ThreadAccount {
    /// "Deleted account" when nothing has it any more.
    pub label: String,
    pub deleted: bool,
    /// The header shows it: the provider has several accounts, or this one was deleted.
    pub shows_badge: bool,
    /// Limited until this time: the picker writes `limited_account_title`, and the account can
    /// still be chosen.
    pub limited_until_ms: Option<i64>,
}

#[uniffi::export]
pub fn thread_account(
    instance_id: String,
    accounts: Vec<ProviderAccount>,
    providers: Vec<ProviderInstanceName>,
    now_ms: i64,
) -> ThreadAccount {
    let provider = providers.into_iter().find(|p| p.instance_id == instance_id);
    let deleted = provider.is_none() && instance_id.starts_with("acc_");
    let account = accounts.iter().find(|a| a.instance_id == instance_id);
    let several = account.is_some_and(|a| {
        let same = accounts.iter().filter(|b| b.provider == a.provider);
        same.count() > 1
    });
    ThreadAccount {
        shows_badge: deleted || several,
        limited_until_ms: account
            .filter(|a| a.is_limited(now_ms))
            .and_then(|a| a.limited_until_ms),
        deleted,
        label: match provider {
            Some(p) => p.label,
            None if deleted => "Deleted account".into(),
            None => instance_id,
        },
    }
}

/// `time`: `limited_until_ms` as the system writes a time of the day.
#[uniffi::export]
pub fn limited_account_title(name: String, time: String) -> String {
    format!("{name} · Limited until {time}")
}

/// The accounts a limited thread can go on with: same provider, signed in, not limited now;
/// those never limited first, then the oldest, as the machine orders them. Nothing when the
/// setting `account_limit_action` is "wait".
#[uniffi::export]
pub fn continue_accounts(
    thread_instance: String,
    accounts: Vec<ProviderAccount>,
    limit_action: Option<String>,
    now_ms: i64,
) -> Vec<ProviderAccount> {
    let from = accounts.iter().find(|a| a.instance_id == thread_instance);
    let Some(provider) = from.map(|a| a.provider.clone()) else {
        return vec![];
    };
    if limit_action.as_deref() == Some("wait") {
        return vec![];
    }
    let mut out: Vec<ProviderAccount> = accounts
        .into_iter()
        .filter(|a| {
            a.provider == provider
                && a.instance_id != thread_instance
                && a.signed_in
                && !a.is_limited(now_ms)
        })
        .collect();
    out.sort_by_key(|a| (a.limited_until_ms.unwrap_or(i64::MIN), a.created_at_ms));
    out
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ProviderAccountCall {
    /// `check` repairs the links and says what it could not repair.
    ReadAll { check: bool },
    Add {
        provider: String,
        label: String,
        color: Option<String>,
        shared: Option<Vec<String>>,
    },
    /// Only what changes. `confirm_reshare`: the user accepted to lose the own copies named by
    /// `ProviderAccountFailure.needs_confirmation`.
    Update {
        id: String,
        label: Option<String>,
        color: Option<String>,
        shared: Option<Vec<String>>,
        confirm_reshare: bool,
    },
    /// Read the providers again afterwards.
    Remove { id: String },
    /// Its answer goes to `provider_login_command`.
    LoginCommand { id: String },
    /// Goes on with a thread stopped by a usage limit.
    ContinueThread {
        thread_id: String,
        account_id: String,
    },
}

/// Read the list again after `Add`, `Update` and `Remove`; a failure keeps the one shown.
#[uniffi::export]
pub fn provider_account_plan(call: ProviderAccountCall) -> CallPlan {
    use ProviderAccountCall::*;
    let fields = |label: Option<String>, color: Option<String>, shared: Option<Vec<String>>| {
        let mut body = Map::new();
        body.extend(label.map(|v| ("label".to_string(), json!(v))));
        body.extend(color.map(|v| ("color".to_string(), json!(v))));
        body.extend(shared.map(|v| ("shared".to_string(), json!(v))));
        body
    };
    let one = |id: &str| format!("/api/accounts/{}", segment(id));
    match call {
        ReadAll { check } => CallPlan::get("/api/accounts").maybe("check", check.then_some("1")),
        Add {
            provider,
            label,
            color,
            shared,
        } => {
            let mut body = fields(Some(label), color, shared);
            body.insert("provider".into(), json!(provider));
            CallPlan::post("/api/accounts", Value::Object(body))
        }
        Update {
            id,
            label,
            color,
            shared,
            confirm_reshare,
        } => {
            let mut body = fields(label, color, shared);
            if confirm_reshare {
                body.insert("confirm_reshare".into(), json!(true));
            }
            CallPlan::new(RequestMethod::Patch, one(&id)).body(Value::Object(body))
        }
        Remove { id } => CallPlan::new(RequestMethod::Delete, one(&id)),
        LoginCommand { id } => CallPlan::post(format!("{}/login", one(&id)), json!({})),
        ContinueThread {
            thread_id,
            account_id,
        } => CallPlan::post(
            format!("/api/threads/{thread_id}/continue-with"),
            json!({ "account_id": account_id }),
        ),
    }
    .seconds(30)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProviderAccountFailure {
    pub text: String,
    /// Shares whose own copy would be replaced: ask the user, then send the update again with
    /// `confirm_reshare`.
    pub needs_confirmation: Vec<String>,
}

/// Why a call was refused; none when it was not.
#[uniffi::export]
pub fn provider_account_failure(status: u16, body: String) -> Option<ProviderAccountFailure> {
    if is_ok(status) {
        return None;
    }
    let o = swift::json_object(&body).unwrap_or_default();
    let text = swift::str_of(&o, "error").or(swift::str_of(&o, "message"));
    let list = o.get("needs_confirmation").cloned().unwrap_or_default();
    Some(ProviderAccountFailure {
        text: text.map_or_else(|| body_or_http(status, &body), Into::into),
        needs_confirmation: serde_json::from_value(list).unwrap_or_default(),
    })
}

/// The command that signs an account in, to run in a terminal of the machine.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ProviderLogin {
    Command { command: String },
    Failed { text: String },
}

#[uniffi::export]
pub fn provider_login_command(status: u16, body: String) -> ProviderLogin {
    if let Some(f) = provider_account_failure(status, body.clone()) {
        return ProviderLogin::Failed { text: f.text };
    }
    let o = swift::json_object(&body).unwrap_or_default();
    match swift::str_of(&o, "command") {
        Some(command) => ProviderLogin::Command {
            command: command.into(),
        },
        None => ProviderLogin::Failed {
            text: "The daemon sent no sign-in command.".into(),
        },
    }
}

/// Whether an argument is `KEY=value` with a value the shell reads as one word: no space, or
/// quoted by single quotes (`'it'\''s'`).
#[uniffi::export]
pub fn is_env_assignment(text: String) -> bool {
    let Some((key, value)) = text.split_once('=') else {
        return false;
    };
    let mut letters = key.chars();
    let starts = letters
        .next()
        .is_some_and(|c| c == '_' || swift::is_letter(c));
    if !starts || !letters.all(|c| c == '_' || swift::is_letter(c) || swift::is_number(c)) {
        return false;
    }
    if !value.starts_with('\'') {
        return !value.contains(char::is_whitespace);
    }
    let mut rest = value;
    loop {
        let Some((_, after)) = rest.strip_prefix('\'').and_then(|r| r.split_once('\'')) else {
            return false;
        };
        if after.is_empty() {
            return true;
        }
        let Some(after) = after.strip_prefix("\\'") else {
            return false;
        };
        if after.is_empty() {
            return true;
        }
        rest = after;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LIST: &str = r##"
    [{"id":"main-claude","provider":"claude","label":"Main","color":null,"kind":"main","config_dir":"/Users/q/.claude",
      "shared":[],"instance_id":"claude-default","created_at_ms":0,"last_used_at_ms":null,"signed_in":true,"plan":"Max",
      "limited_until_ms":null,"usage":[],"same_account_as":null,"problems":[]},
     {"id":"acc_x","provider":"claude","label":"Work","color":"#3b82f6","kind":"managed",
      "config_dir":"/Users/q/.fondation/userdata/accounts/acc_x","shared":["instructions","memory","mcp","skills","settings"],
      "instance_id":"acc_x","created_at_ms":1,"last_used_at_ms":null,"signed_in":true,"plan":"Max",
      "limited_until_ms":null,"usage":[{"id":"five_hour","label":"Session","used_percent":42.0,"window_minutes":300,"resets_at_ms":2}],
      "same_account_as":null,"problems":[{"item":"skills","path":"skills","issue":"real_file_kept"}]},
     {"id":"claude-team","provider":"claude","label":"Team","kind":"external","config_dir":"~/.claude-team",
      "shared":[],"instance_id":"claude-team","created_at_ms":2,"signed_in":false}]"##;

    fn list() -> Vec<ProviderAccount> {
        provider_accounts(LIST.into()).unwrap()
    }
    fn account(id: &str, extra: Value) -> Value {
        let mut a = json!({"id": id, "provider": "claude", "label": id, "signed_in": true});
        a.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        a
    }

    #[test]
    fn decodes_main_managed_and_external() {
        let a = list();
        let kinds: Vec<&str> = a.iter().map(|a| a.kind.as_str()).collect();
        assert_eq!(kinds, ["main", "managed", "external"]);
        assert_eq!(a[1].problems[0].issue, "real_file_kept");
        assert_eq!(a[1].usage[0].used_percent, Some(42.0));
        assert!(a[2].usage.is_empty() && a[2].problems.is_empty() && !a[2].signed_in);
        let small = r#"[{"id":"a","provider":"codex","label":"A","usage":null}]"#;
        let small = &provider_accounts(small.into()).unwrap()[0];
        assert_eq!(
            (small.kind.as_str(), small.instance_id.as_str()),
            ("managed", "a")
        );
        assert!(!small.signed_in);
    }

    fn of(id: &str, accounts: Vec<ProviderAccount>, now_ms: i64) -> ThreadAccount {
        thread_account(id.into(), accounts, vec![], now_ms)
    }

    #[test]
    fn deleted_account_label() {
        let gone = of("acc_gone", vec![], 0);
        assert_eq!(
            (gone.label.as_str(), gone.deleted, gone.shows_badge),
            ("Deleted account", true, true)
        );
        let raw = of("claude-default", vec![], 0);
        assert_eq!(
            (raw.label.as_str(), raw.shows_badge),
            ("claude-default", false)
        );
        let known = ProviderInstanceName {
            instance_id: "acc_x".into(),
            label: "Work".into(),
        };
        let named = thread_account("acc_x".into(), vec![], vec![known], 0);
        assert_eq!((named.label.as_str(), named.deleted), ("Work", false));
    }

    #[test]
    fn badge_shows_only_with_several_accounts_of_the_provider() {
        assert!(of("claude-default", list(), 0).shows_badge);
        assert!(!of("claude-default", list()[..1].to_vec(), 0).shows_badge);
    }

    #[test]
    fn continue_options_skip_limited_signed_out_and_other_provider() {
        let all = json!([
            account("from", json!({"created_at_ms": 0})),
            account(
                "limited",
                json!({"limited_until_ms": 2_000_000, "created_at_ms": 1})
            ),
            account(
                "expired",
                json!({"limited_until_ms": 500_000, "created_at_ms": 5})
            ),
            account("out", json!({"signed_in": false, "created_at_ms": 2})),
            account("cx", json!({"provider": "codex", "created_at_ms": 3})),
            account("ok", json!({"created_at_ms": 4})),
        ]);
        let all = provider_accounts(all.to_string()).unwrap();
        let ids = |from: &str, action: Option<&str>| -> Vec<String> {
            continue_accounts(from.into(), all.clone(), action.map(Into::into), 1_000_000)
                .into_iter()
                .map(|a| a.id)
                .collect()
        };
        assert_eq!(ids("from", None), ["ok", "expired"]);
        assert!(ids("unknown", None).is_empty());
        // Offers show for every setting but "wait".
        assert_eq!(ids("from", Some("switch")).len(), 2);
        assert_eq!(ids("from", Some("offer")).len(), 2);
        assert!(ids("from", Some("wait")).is_empty());
    }

    #[test]
    fn limited_account_header_names_its_reset_time() {
        let all = json!([
            account("a", json!({"limited_until_ms": 2_000_000})),
            account("b", json!({"limited_until_ms": 500_000})),
        ]);
        let all = provider_accounts(all.to_string()).unwrap();
        let until = |id: &str| of(id, all.clone(), 1_000_000).limited_until_ms;
        assert_eq!(until("a"), Some(2_000_000));
        assert_eq!((until("b"), until("none")), (None, None));
        let title = limited_account_title("Work".into(), "3:45 PM".into());
        assert_eq!(title, "Work · Limited until 3:45 PM");
    }

    #[test]
    fn quoted_env_assignment_is_accepted() {
        for ok in [
            "CLAUDE_CONFIG_DIR='/a b/acc_1'",
            "CLAUDE_CONFIG_DIR=/a/acc_1",
            r"CODEX_HOME='/it'\''s/x'",
            "A=",
        ] {
            assert!(is_env_assignment(ok.into()), "{ok}");
        }
        for bad in [
            "CLAUDE_CONFIG_DIR=/a b",
            "CLAUDE_CONFIG_DIR='/a b",
            "--flag",
            "1A=x",
            "A='x'y",
            "=x",
        ] {
            assert!(!is_env_assignment(bad.into()), "{bad}");
        }
    }

    #[test]
    fn a_reshare_asks_first() {
        let refused = r#"{"error":"Own copy","needs_confirmation":["skills"]}"#;
        let f = provider_account_failure(409, refused.into()).unwrap();
        assert_eq!(
            (f.text.as_str(), f.needs_confirmation),
            ("Own copy", vec!["skills".into()])
        );
        let text =
            |status, body: &str| provider_account_failure(status, body.into()).map(|f| f.text);
        assert_eq!(text(500, r#"{"message":"m"}"#).as_deref(), Some("m"));
        assert_eq!(text(500, "plain").as_deref(), Some("plain"));
        assert_eq!(text(500, "").as_deref(), Some("HTTP 500"));
        assert_eq!(text(200, ""), None);
        let update = ProviderAccountCall::Update {
            id: "acc_x".into(),
            label: None,
            color: None,
            shared: Some(vec!["skills".into()]),
            confirm_reshare: true,
        };
        let plan = provider_account_plan(update);
        assert_eq!(
            (plan.method, plan.path.as_str()),
            (RequestMethod::Patch, "/api/accounts/acc_x")
        );
        assert_eq!(
            plan.body.as_deref(),
            Some(r#"{"confirm_reshare":true,"shared":["skills"]}"#)
        );
        let none = provider_login_command(200, "{}".into());
        let text = "The daemon sent no sign-in command.".to_string();
        assert_eq!(none, ProviderLogin::Failed { text });
        assert_eq!(provider_account_color_name("#3B82F6".into()), "Blue");
        assert_eq!(
            provider_account_color_name("#000000".into()),
            "Custom color"
        );
    }
}
