//! The rows of the page AI providers (`MobileSettingsProviders.swift`): the state of each provider
//! and what its menu offers, from `GET /api/providers` and `GET /api/providers/configs`.

use serde::Deserialize;

use super::providers::{
    ProviderConfig, provider_badge_text, provider_claude_config_dir, provider_configs,
};

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default)]
struct Appearance {
    accent_color: Option<String>,
    badge_label: Option<String>,
    font_design: Option<String>,
    font_weight: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
struct Model {
    id: String,
    label: String,
}

#[derive(Debug, Clone, Deserialize)]
struct Status {
    instance_id: String,
    label: String,
    driver_kind: String,
    #[serde(default)]
    available: bool,
    #[serde(default)]
    default_model: Option<String>,
    #[serde(default)]
    models: Vec<Model>,
    #[serde(default)]
    auth_required: Option<String>,
    #[serde(default)]
    model_source: Option<String>,
    #[serde(default)]
    brand: Option<String>,
    #[serde(default)]
    appearance: Appearance,
}

/// How an account is drawn everywhere.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ProviderLook {
    /// "#2563eb"; none: no badge.
    pub color: Option<String>,
    pub badge: String,
    pub font_design: Option<String>,
    pub font_weight: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProviderRow {
    pub instance_id: String,
    pub driver: String,
    pub brand: Option<String>,
    pub label: String,
    /// "Signed in", "Turned off"...
    pub status: String,
    pub look: ProviderLook,
    /// It needs a key: the button "Connect".
    pub can_connect: bool,
    /// `Some`: "Turn off" (true) or "Turn on" (false).
    pub enabled: Option<bool>,
    pub can_change_account: bool,
    pub can_sign_out: bool,
    /// "Remove incomplete connection".
    pub can_remove: bool,
    pub docs_url: String,
    /// "Opus 5 · Default".
    pub models: Vec<String>,
}

/// A Claude account: a config folder of the machine.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ClaudeAccountRow {
    pub config: ProviderConfig,
    /// "Signed in · ~/.claude-work".
    pub line: String,
    pub look: ProviderLook,
    /// The first account cannot be removed.
    pub can_remove: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ProviderRows {
    /// The listed ones, then those that are turned off.
    pub rows: Vec<ProviderRow>,
    pub claude_accounts: Vec<ClaudeAccountRow>,
    /// Whether the section "Claude accounts" shows.
    pub has_claude: bool,
    /// For a new Claude account.
    pub claude_default_model: Option<String>,
}

fn docs(driver: &str) -> &'static str {
    match driver {
        "gemini" => "https://aistudio.google.com/apikey",
        "claude" => "https://docs.anthropic.com/en/docs/claude-code/setup",
        "codex" => "https://github.com/openai/codex",
        _ => "https://agentclientprotocol.com",
    }
}

/// What the check of the models of an ACP agent found.
fn model_status(p: &Status) -> String {
    let n = p.models.len();
    match p.model_source.as_deref() {
        Some("signin") => "Sign in to load models".into(),
        Some("unresponsive") if n > 1 => format!("{n} models · last check failed"),
        Some("unresponsive") => "No reply to the model check".into(),
        Some("default") => "Agent default model only".into(),
        _ if p.auth_required.as_deref() == Some("external") => "Sign in to load models".into(),
        _ if n == 1 => "1 model".into(),
        _ => format!("{n} models"),
    }
}

fn status(p: &Status, enabled: Option<bool>) -> String {
    let auth = p.auth_required.as_deref();
    if enabled == Some(false) {
        "Turned off".into()
    } else if !p.available {
        "Not installed".into()
    } else if p.driver_kind == "acp" && auth != Some("credentials") && p.model_source.is_some() {
        model_status(p)
    } else if p.models.is_empty() {
        match auth {
            Some("credentials") => "Connect to load models",
            Some("external") => "Setup needed",
            _ => "Not signed in",
        }
        .into()
    } else {
        "Signed in".into()
    }
}

fn look(a: &Appearance, label: &str) -> ProviderLook {
    ProviderLook {
        color: a.accent_color.clone().filter(|c| !c.is_empty()),
        badge: provider_badge_text(a.badge_label.clone(), label.into()),
        font_design: a.font_design.clone(),
        font_weight: a.font_weight.clone(),
    }
}

fn config_look(c: &ProviderConfig) -> ProviderLook {
    let a = Appearance {
        accent_color: c.accent_color.clone(),
        badge_label: c.badge_label.clone(),
        font_design: c.font_design.clone(),
        font_weight: c.font_weight.clone(),
    };
    look(&a, &c.label)
}

fn row(p: &Status, configs: &[ProviderConfig]) -> ProviderRow {
    let enabled = configs
        .iter()
        .find(|c| c.instance_id == p.instance_id)
        .map(|c| c.enabled);
    let on = enabled != Some(false);
    let signed_in = p.available && !p.models.is_empty() && on;
    ProviderRow {
        instance_id: p.instance_id.clone(),
        driver: p.driver_kind.clone(),
        brand: p.brand.clone(),
        label: p.label.clone(),
        status: status(p, enabled),
        look: look(&p.appearance, &p.label),
        can_connect: p.available
            && p.models.is_empty()
            && on
            && p.auth_required.as_deref() == Some("credentials"),
        enabled,
        can_change_account: signed_in,
        can_sign_out: signed_in && ["claude", "codex", "replay"].contains(&p.driver_kind.as_str()),
        can_remove: !p.available && enabled.is_some() && p.instance_id != "replay",
        docs_url: docs(&p.driver_kind).into(),
        models: p
            .models
            .iter()
            .map(|m| {
                if p.default_model.as_ref() == Some(&m.id) {
                    format!("{} · Default", m.label)
                } else {
                    m.label.clone()
                }
            })
            .collect(),
    }
}

fn turned_off(c: &ProviderConfig) -> ProviderRow {
    ProviderRow {
        instance_id: c.instance_id.clone(),
        driver: c.driver_kind.clone(),
        brand: None,
        label: c.label.clone(),
        status: "Turned off".into(),
        look: config_look(c),
        can_connect: false,
        enabled: Some(false),
        can_change_account: false,
        can_sign_out: false,
        can_remove: false,
        docs_url: docs(&c.driver_kind).into(),
        models: Vec::new(),
    }
}

fn claude_line(c: &ProviderConfig, listed: Option<&Status>) -> String {
    let state = match listed {
        _ if !c.enabled => Some("Turned off"),
        None => None,
        Some(p) if !p.available => Some("Not installed"),
        Some(p) if p.models.is_empty() => Some("Not signed in"),
        Some(_) => Some("Signed in"),
    };
    let folder = provider_claude_config_dir(c).unwrap_or_else(|| "~/.claude (default)".into());
    state.map_or_else(|| folder.clone(), |s| format!("{s} · {folder}"))
}

/// The page, from the two answers. An unreadable list is an empty one.
#[uniffi::export]
pub fn provider_rows(providers_json: &str, configs_json: String) -> ProviderRows {
    let listed: Vec<Status> = serde_json::from_str::<Vec<serde_json::Value>>(providers_json)
        .unwrap_or_default()
        .into_iter()
        .filter_map(|v| serde_json::from_value(v).ok())
        .collect();
    let configs = provider_configs(configs_json);
    let find = |id: &str| listed.iter().find(|p| p.instance_id == id);
    let claude = |p: &&Status| p.driver_kind == "claude";
    let accounts: Vec<ClaudeAccountRow> = configs
        .iter()
        .filter(|c| c.driver_kind == "claude")
        .map(|c| ClaudeAccountRow {
            line: claude_line(c, find(&c.instance_id)),
            look: config_look(c),
            can_remove: c.instance_id != "claude-default",
            config: c.clone(),
        })
        .collect();
    ProviderRows {
        rows: listed
            .iter()
            .map(|p| row(p, &configs))
            .chain(
                configs
                    .iter()
                    .filter(|c| !c.enabled && find(&c.instance_id).is_none())
                    .map(turned_off),
            )
            .collect(),
        has_claude: !accounts.is_empty() || listed.iter().any(|p| claude(&p)),
        claude_accounts: accounts,
        claude_default_model: listed
            .iter()
            .find(claude)
            .and_then(|p| p.default_model.clone()),
    }
}

/// The id of a new Claude account: `claude-` and its name in lower case, `-` for what is not a
/// letter or a digit. `taken`: the ids in use, never given again, since saving under one of them
/// would replace that account.
#[uniffi::export]
pub fn claude_account_id(name: &str, taken: Vec<String>) -> String {
    let slug: String = name
        .trim()
        .to_lowercase()
        .chars()
        .map(|c| if c.is_alphanumeric() { c } else { '-' })
        .collect();
    let slug = slug.trim_matches('-');
    let id = format!("claude-{}", if slug.is_empty() { "account" } else { slug });
    let free = |id: &String| !taken.contains(id);
    if free(&id) {
        return id;
    }
    (2..).map(|n| format!("{id}-{n}")).find(free).unwrap_or(id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn provider(id: &str, driver: &str, extra: Value) -> Value {
        let mut p = json!({"instance_id": id, "label": id, "driver_kind": driver, "available": true,
            "models": [{"id": "m", "label": "M"}], "default_model": "m"});
        p.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        p
    }

    fn config(id: &str, driver: &str, enabled: bool) -> Value {
        json!({"instance_id": id, "label": id, "driver_kind": driver, "args": [], "enabled": enabled})
    }

    fn rows(providers: Value, configs: Value) -> ProviderRows {
        provider_rows(&providers.to_string(), configs.to_string())
    }

    #[test]
    fn each_state_has_its_words() {
        let r = rows(
            json!([
                provider("a", "claude", json!({})),
                provider("b", "claude", json!({"available": false})),
                provider(
                    "c",
                    "gemini",
                    json!({"models": [], "auth_required": "credentials"})
                ),
                provider("d", "codex", json!({"models": []})),
                provider(
                    "e",
                    "acp",
                    json!({"model_source": "unresponsive", "models": []})
                ),
                provider("f", "acp", json!({"model_source": "agent"})),
                provider("g", "codex", json!({}))
            ]),
            json!([
                config("b", "claude", true),
                config("g", "codex", false),
                config("off", "acp", false)
            ]),
        );
        let states: Vec<_> = r.rows.iter().map(|r| r.status.as_str()).collect();
        assert_eq!(
            states,
            [
                "Signed in",
                "Not installed",
                "Connect to load models",
                "Not signed in",
                "No reply to the model check",
                "1 model",
                "Turned off",
                "Turned off"
            ]
        );
        let a = &r.rows[0];
        assert!(a.can_change_account && a.can_sign_out && a.enabled.is_none() && !a.can_remove);
        assert_eq!(a.models, ["M · Default"]);
        assert!(r.rows[1].can_remove && !r.rows[1].can_sign_out);
        assert!(r.rows[2].can_connect && r.rows[2].docs_url.contains("aistudio"));
        assert!(!r.rows[5].can_sign_out && !r.rows[6].can_sign_out);
        assert_eq!(r.rows[7].label, "off");
        assert!(r.has_claude && r.claude_default_model.as_deref() == Some("m"));
    }

    #[test]
    fn claude_accounts_say_their_folder() {
        let mut work = config("claude-work", "claude", true);
        work["args"] = json!(["CLAUDE_CONFIG_DIR=~/.claude-work"]);
        let r = rows(
            json!([provider("claude-default", "claude", json!({}))]),
            json!([config("claude-default", "claude", true), work]),
        );
        let lines: Vec<_> = r
            .claude_accounts
            .iter()
            .map(|c| (c.line.as_str(), c.can_remove))
            .collect();
        assert_eq!(
            lines,
            [
                ("Signed in · ~/.claude (default)", false),
                ("~/.claude-work", true)
            ]
        );
    }

    #[test]
    fn a_new_account_has_an_id_from_its_name() {
        assert_eq!(claude_account_id(" Pro 2 ", vec![]), "claude-pro-2");
        assert_eq!(claude_account_id("!!", vec![]), "claude-account");
        let taken = vec!["claude-pro".into(), "claude-pro-2".into()];
        assert_eq!(claude_account_id("Pro", taken), "claude-pro-3");
    }
}
