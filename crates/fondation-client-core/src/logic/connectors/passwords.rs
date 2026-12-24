//! The secrets of the machine: Fondation's vault, OnePass and 1Password. The machine gives states
//! and counts only, never a value.

use super::settings::count_items;
use crate::logic::calls::Answer;
use crate::logic::fields::Fields;
use crate::logic::machine_words::words;
use crate::logic::swift;

/// A secret of the vault. Its value never leaves the machine.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct VaultSecret {
    pub name: String,
    pub description: String,
    pub created_ms: i64,
    pub last_used_ms: Option<i64>,
}

/// One source of the passwords.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PasswordSource {
    /// `vault`, `onepass` or `onepassword`.
    pub id: String,
    pub title: String,
    pub enabled: bool,
    pub status: String,
    pub status_label: String,
    pub items: Option<u32>,
    pub vaults: Option<u32>,
    pub message: Option<String>,
    pub checked_ms: Option<i64>,
    pub cli_installed: Option<bool>,
    pub brew_installed: Option<bool>,
    /// The row: "12 items · Connected", or the state.
    pub line: String,
    /// What to do to get it working.
    pub steps: Vec<String>,
    /// What agents can call.
    pub agent_tools: String,
}

impl PasswordSource {
    pub(crate) fn is_connected(&self) -> bool {
        self.status == "connected"
    }
}

/// The result of "Test".
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PasswordTest {
    pub status: String,
    /// "Connected · 1 vault · 3 items".
    pub summary: String,
    pub message: Option<String>,
}

fn line(enabled: bool, status: &str, label: &str, items: Option<u32>) -> String {
    match (status, items) {
        ("setup", _) => "Set up".into(),
        ("connected" | "unchecked", _) if !enabled => "Off".into(),
        ("connected", Some(n)) if enabled => format!("{} · {label}", count_items(n)),
        _ => label.into(),
    }
}

fn steps(id: &str, status: &str) -> Vec<String> {
    const CLI: [&str; 4] = [
        "Install the 1Password CLI: brew install --cask 1password-cli (or use the button below).",
        "Open 1Password > Settings > Developer.",
        "Turn on \"Integrate with 1Password CLI\".",
        "Press Test: 1Password asks you to unlock with Touch ID.",
    ];
    let steps: &[&str] = match (id, status) {
        ("onepass", "not_installed") => &[
            "Install OnePass in /Applications.",
            "Open OnePass and unlock it.",
            "Come back and turn OnePass on.",
        ],
        ("onepass", "approve") => &[
            "Open OnePass on this Mac.",
            "Approve \"fondationd\" in the pairing prompt (Touch ID).",
            "Press Test again.",
        ],
        ("onepass", "locked") => &["Unlock OnePass on this Mac.", "Press Test again."],
        ("onepassword", "cli_missing") => &CLI,
        ("onepassword", "integration_off") => &CLI[1..],
        ("onepassword", "locked") => &[
            "Unlock 1Password (Touch ID) when it asks.",
            "Press Test again.",
        ],
        _ => &[],
    };
    steps.iter().map(|s| words(*s)).collect()
}

fn source(f: Fields) -> Option<PasswordSource> {
    let count = |key: &str| f.int(key).and_then(|n| u32::try_from(n).ok());
    let (id, enabled) = (f.text("id")?, f.flag("enabled")?);
    let (status, label) = (f.text("status")?, f.text("status_label")?);
    let items = count("items");
    Some(PasswordSource {
        title: f.text("title")?,
        items,
        vaults: count("vaults"),
        message: f.text("message"),
        checked_ms: f.int("checked_ms"),
        cli_installed: f.flag("cli_installed"),
        brew_installed: f.flag("brew_installed"),
        line: line(enabled, &status, &label, items),
        steps: steps(&id, &status),
        agent_tools: match id.as_str() {
            "vault" => "secret_list (names only), secret_get (after your approval)",
            "onepass" => {
                "OnePass's own MCP tools (mcp__onepass__…): list_items and search_items (names only), run_with_secrets, fill_template, reveal_secret (each use approved in OnePass)"
            }
            "onepassword" => {
                "onepassword_list (names only), onepassword_get (after your approval in Fondation)"
            }
            _ => "",
        }
        .into(),
        id,
        enabled,
        status,
        status_label: label,
    })
}

/// The error of an answer: `error` of the body, else a sentence.
fn error(answer: &Answer) -> String {
    let o = swift::json_object(&answer.body).unwrap_or_default();
    match Fields(&o).text("error") {
        Some(text) => text,
        None => "The host did not answer.".into(),
    }
}

pub(crate) fn parse_sources(answer: &Answer) -> Result<Vec<PasswordSource>, String> {
    let list = swift::json_object(&answer.body)
        .filter(|_| answer.status == 200)
        .and_then(|o| Fields(&o).list("sources", source));
    list.ok_or_else(|| error(answer))
}

/// The vault: whether it is on, and its secrets.
pub(crate) fn parse_vault(answer: &Answer) -> Result<(bool, Vec<VaultSecret>), String> {
    let read = |o| {
        let f = Fields(&o);
        let secrets = f.list("secrets", |f| {
            Some(VaultSecret {
                name: f.text("name")?,
                description: f.text("description").unwrap_or_default(),
                created_ms: f.int("created_ms").unwrap_or(0),
                last_used_ms: f.int("last_used_ms"),
            })
        })?;
        Some((f.flag("enabled")?, secrets))
    };
    swift::json_object(&answer.body)
        .filter(|_| answer.status == 200)
        .and_then(read)
        .ok_or_else(|| error(answer))
}

pub(crate) fn parse_test(answer: &Answer) -> PasswordTest {
    let read = |o| {
        let f = Fields(&o);
        let mut parts = vec![f.text("status_label")?];
        if let Some(n) = f.int("vaults") {
            parts.push(if n == 1 {
                "1 vault".into()
            } else {
                format!("{n} vaults")
            });
        }
        if let Some(n) = f.int("items").and_then(|n| u32::try_from(n).ok()) {
            parts.push(count_items(n));
        }
        Some(PasswordTest {
            status: f.text("status")?,
            summary: parts.join(" · "),
            message: f.text("message"),
        })
    };
    swift::json_object(&answer.body)
        .filter(|_| answer.status == 200)
        .and_then(read)
        .unwrap_or_else(|| PasswordTest {
            status: "error".into(),
            summary: "Error".into(),
            message: Some("The host did not answer.".into()),
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_password_sources() {
        let s = parse_sources(&Answer::new(200, r#"{"sources":[
          {"id":"vault","title":"Fondation vault","enabled":true,"status":"setup","status_label":"Set up","items":0},
          {"id":"onepass","title":"OnePass","enabled":true,"status":"connected","status_label":"Connected","items":12,"vaults":1,"checked_ms":1,"server":"onepass"},
          {"id":"onepassword","title":"1Password","enabled":false,"status":"cli_missing","status_label":"CLI not installed","items":null,"cli_installed":false,"brew_installed":true}]}"#))
        .unwrap();
        let lines: Vec<_> = s.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            ["Set up", "12 items · Connected", "CLI not installed"]
        );
        assert_eq!(s[2].steps.len(), 4);
        assert_eq!(s[2].brew_installed, Some(true));
        assert!(s[1].is_connected());
        let t = parse_test(&Answer::new(
            200,
            r#"{"status":"connected","status_label":"Connected","items":3,"vaults":1}"#,
        ));
        assert_eq!(t.summary, "Connected · 1 vault · 3 items");
    }

    /// Written from `applyVault` and `line`.
    #[test]
    fn lines_steps_and_errors() {
        assert_eq!(line(false, "connected", "Connected", Some(3)), "Off");
        assert_eq!(line(true, "locked", "Locked", Some(3)), "Locked");
        assert_eq!(steps("onepassword", "integration_off").len(), 3);
        assert!(steps("vault", "locked").is_empty());
        let v = |s, b: &str| parse_vault(&Answer::new(s, b));
        let (on, secrets) = v(200, r#"{"enabled":true,"secrets":[{"name":"A"}]}"#).unwrap();
        assert!(on && secrets[0].description.is_empty());
        assert_eq!(
            v(409, r#"{"error":"Name taken."}"#),
            Err("Name taken.".into())
        );
        assert_eq!(v(0, ""), Err("The host did not answer.".into()));
        assert_eq!(parse_test(&Answer::none()).summary, "Error");
    }
}
