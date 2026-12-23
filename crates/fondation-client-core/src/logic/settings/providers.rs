//! Saved configuration of a provider instance (`FondationAPI+Settings.swift`,
//! `ProviderAppearance.swift`).

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use crate::logic::swift;

/// `/api/kv` key: the order of the provider list, shared by every device.
pub const PROVIDER_ORDER_KEY: &str = "provider-order";
const CONFIG_DIR: &str = "CLAUDE_CONFIG_DIR=";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ProviderConfig {
    pub instance_id: String,
    pub label: String,
    pub driver_kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binary_path: Option<String>,
    #[serde(default, deserialize_with = "null_default")]
    pub args: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_model: Option<String>,
    #[serde(default, deserialize_with = "null_default")]
    pub enabled: bool,
    /// `#rrggbb`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accent_color: Option<String>,
    /// Badge text; the initials of the label when `None`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub badge_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_design: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_weight: Option<String>,
}

fn null_default<'de, D: serde::Deserializer<'de>, T: Default + Deserialize<'de>>(
    d: D,
) -> Result<T, D::Error> {
    Ok(Option::deserialize(d)?.unwrap_or_default())
}

/// The list of `/api/providers/configs` or `/api/providers/acp-registry`; empty when unreadable.
#[uniffi::export]
pub fn provider_configs(body: String) -> Vec<ProviderConfig> {
    serde_json::from_str(&body).unwrap_or_default()
}

/// The body of `POST /api/providers`.
#[uniffi::export]
pub fn provider_config_json(config: ProviderConfig) -> String {
    serde_json::to_string(&config).unwrap_or_default()
}

/// The account folder of a Claude instance; `None` is the default one, `~/.claude`.
#[uniffi::export]
pub fn provider_claude_config_dir(config: &ProviderConfig) -> Option<String> {
    config
        .args
        .iter()
        .find_map(|a| a.strip_prefix(CONFIG_DIR))
        .filter(|d| !d.is_empty())
        .map(Into::into)
}

/// The config with another account folder. It holds one at most, first in the arguments.
#[uniffi::export]
pub fn provider_with_claude_config_dir(
    mut config: ProviderConfig,
    dir: Option<String>,
) -> ProviderConfig {
    config.args.retain(|a| !a.starts_with(CONFIG_DIR));
    let dir = dir.unwrap_or_default();
    let dir = swift::trim_spaces(&dir);
    if !dir.is_empty() && dir != "~/.claude" {
        config.args.insert(0, format!("{CONFIG_DIR}{dir}"));
    }
    config
}

/// Instance ids in the order the user chose; the ones it does not name stay last, as they were.
#[uniffi::export]
pub fn ordered_providers(instance_ids: Vec<String>, order: Vec<String>) -> Vec<String> {
    let mut rank = HashMap::new();
    for (i, id) in order.iter().enumerate() {
        rank.entry(id.as_str()).or_insert(i);
    }
    let mut out = instance_ids;
    out.sort_by_key(|id| rank.get(id.as_str()).copied().unwrap_or(usize::MAX));
    out
}

/// Initials of a badge: `Claude Work` gives `CW`, `Perso` gives `PE`. Same rule as the daemon.
#[uniffi::export]
pub fn provider_initials(label: String) -> String {
    let words: Vec<&str> = label
        .split(|c| !(swift::is_letter(c) || swift::is_number(c)))
        .filter(|w| !w.is_empty())
        .collect();
    match words[..] {
        [] => "?".into(),
        [one] => swift::prefix(one, 2).to_uppercase(),
        [first, .., last] => {
            format!("{}{}", swift::prefix(first, 1), swift::prefix(last, 1)).to_uppercase()
        }
    }
}

/// Text of the badge: the chosen label cut at 3 characters, else the initials.
#[uniffi::export]
pub fn provider_badge_text(badge_label: Option<String>, label: String) -> String {
    let badge = badge_label.unwrap_or_default();
    match swift::trim_spaces(&badge) {
        "" => provider_initials(label),
        b => swift::prefix(b, 3).into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_keeps_one_config_dir_and_appearance() {
        let c = provider_configs(
            r#"[{"instance_id":"claude-x","label":"X","driver_kind":"claude","args":["--v","CLAUDE_CONFIG_DIR=~/.old"],"enabled":true}]"#.into(),
        )
        .remove(0);
        assert_eq!(provider_claude_config_dir(&c).as_deref(), Some("~/.old"));
        let c = provider_with_claude_config_dir(c, Some(" ~/.claude-x ".into()));
        assert_eq!(c.args, ["CLAUDE_CONFIG_DIR=~/.claude-x", "--v"]);
        let mut c = provider_with_claude_config_dir(c, Some("~/.claude".into()));
        assert_eq!(c.args, ["--v"]);
        assert_eq!(provider_claude_config_dir(&c), None);
        c.accent_color = Some("#05980c".into());
        c.font_weight = Some("bold".into());
        let json = provider_config_json(c.clone());
        assert!(json.contains(r##""accent_color":"#05980c""##));
        assert!(json.contains(r#""font_weight":"bold""#));
        assert_eq!(provider_configs(format!("[{json}]")), [c]);
    }

    #[test]
    fn missing_fields_have_defaults() {
        let c = provider_configs(
            r#"[{"instance_id":"a","label":"A","driver_kind":"acp","args":null}]"#.into(),
        );
        assert_eq!((c[0].args.len(), c[0].enabled), (0, false));
        assert!(provider_configs(r#"[{"label":"A"}]"#.into()).is_empty());
    }

    #[test]
    fn badges_show_the_label_or_the_initials() {
        assert_eq!(provider_initials("Claude Work".into()), "CW");
        assert_eq!(provider_initials("Perso".into()), "PE");
        assert_eq!(provider_initials("--".into()), "?");
        assert_eq!(
            provider_badge_text(Some(" PROD ".into()), "x".into()),
            "PRO"
        );
        assert_eq!(provider_badge_text(Some(" ".into()), "x y".into()), "XY");
    }

    #[test]
    fn order_keeps_unknown_providers_last() {
        let ids = |l: &[&str]| l.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(
            ordered_providers(ids(&["a", "b", "c", "d"]), ids(&["d", "b", "d"])),
            ["d", "b", "a", "c"]
        );
    }
}
