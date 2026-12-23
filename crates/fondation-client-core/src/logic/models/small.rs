//! Texts and colors of a provider row (`ProviderBrand.swift`, `ProviderAppearance.swift`).

use super::{ModelInfo, ProviderInfo};
use crate::logic::settings::accent::luminance;
use crate::logic::swift;

/// The texts of an installed provider in the settings.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProviderTexts {
    /// `v2.1.3` for a number, the raw tag otherwise (`acp-v1`).
    pub version_tag: Option<String>,
    /// Number of models, or what is missing to list them.
    pub model_status: String,
    /// Help under the list when the provider does not list its models.
    pub model_help: Option<String>,
    /// `Listed live by <label>`: the app adds ` · ` and the short relative date of
    /// `models_refreshed_at`, when there is one.
    pub listed_by: Option<String>,
    /// What picks the logo: brand, else driver, else instance id.
    pub logo_key: String,
}

#[uniffi::export]
pub fn provider_texts(p: ProviderInfo) -> ProviderTexts {
    let label = &p.label;
    let bin = p.brand.as_ref().unwrap_or(label);
    let source = p.model_source.as_deref();
    let auth = p.auth_required.as_deref();
    let n = p.models.len();
    let count = || match n {
        1 => "1 model".into(),
        n => format!("{n} models"),
    };
    let model_status = match source {
        _ if auth == Some("credentials") => "Connect to load models".into(),
        Some("signin") => "Sign in to load models".into(),
        Some("unresponsive") if n > 1 => format!("{n} models · last check failed"),
        Some("unresponsive") => "No reply to the model check".into(),
        Some("default") => "Agent default model only".into(),
        _ if auth == Some("external") => "Sign in to load models".into(),
        _ => count(),
    };
    let model_help = match source {
        Some("signin") => Some(format!(
            "{label} asks for a sign-in before it lists its models. Sign in with the {bin} CLI in a terminal, then refresh models."
        )),
        Some("unresponsive") => Some(format!(
            "{label} did not answer the model check within 25 seconds. It may be waiting for a sign-in in the browser: run {bin} in a terminal once, then refresh models."
        )),
        Some("default") => Some(format!(
            "{label} does not publish a model list over ACP. Threads use its default model."
        )),
        _ => None,
    };
    ProviderTexts {
        version_tag: p
            .version
            .as_deref()
            .and_then(|v| v.split(' ').find(|w| !w.is_empty()))
            .map(|w| {
                if w.starts_with(swift::is_number) {
                    format!("v{w}")
                } else {
                    w.into()
                }
            }),
        model_status,
        model_help,
        listed_by: (source == Some("agent") || p.models_refreshed_at.is_some())
            .then(|| format!("Listed live by {label}")),
        logo_key: p.brand.clone().unwrap_or_else(|| {
            if p.driver_kind == "acp" {
                p.instance_id.clone()
            } else {
                p.driver_kind.clone()
            }
        }),
    }
}

/// Second line of a routed model: the provider behind it, and its full id when the name hides
/// it.
#[uniffi::export]
pub fn model_route_subtitle(model: ModelInfo) -> Option<String> {
    let id = (model.id != model.label).then_some(model.id);
    let parts: Vec<String> = [model.upstream.filter(|u| !u.is_empty()), id]
        .into_iter()
        .flatten()
        .collect();
    (!parts.is_empty()).then(|| parts.join(" · "))
}

/// `#rgb` or `#rrggbb` as 0xRRGGBB; `None` when it is not a color. An account shows its badge
/// only with a color.
#[uniffi::export]
pub fn provider_color(hex: String) -> Option<u32> {
    let h = swift::trim_spaces(&hex);
    let h = h.strip_prefix('#').unwrap_or(h);
    if !h.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let full: String = match h.len() {
        3 => h.chars().flat_map(|c| [c, c]).collect(),
        6 => h.into(),
        _ => return None,
    };
    u32::from_str_radix(&full, 16).ok()
}

/// Black or white, readable on an account color. An unreadable color takes white.
#[uniffi::export]
pub fn provider_foreground(hex: String) -> u32 {
    match provider_color(hex) {
        // Swift cuts the sRGB curve at 0.03928 here and at 0.04045 elsewhere: no 8 bit value
        // falls between the two.
        Some(c) if luminance(c) > 0.4 => 0x000000,
        _ => 0xFFFFFF,
    }
}

/// `#rrggbb` of a color the user picked.
#[uniffi::export]
pub fn provider_hex(color: u32) -> String {
    format!("#{:06x}", color & 0xFF_FFFF)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProviderStyleChoice {
    pub name: String,
    /// A `#rrggbb` color, or the id of a font design or weight.
    pub value: String,
}

fn choices(list: &[(&str, &str)]) -> Vec<ProviderStyleChoice> {
    list.iter()
        .map(|(name, value)| ProviderStyleChoice {
            name: name.to_string(),
            value: value.to_string(),
        })
        .collect()
}

/// Colors offered for an account, the first one by default.
#[uniffi::export]
pub fn provider_color_presets() -> Vec<ProviderStyleChoice> {
    choices(&[
        ("Blue", "#2563eb"),
        ("Green", "#05980c"),
        ("Teal", "#0d9488"),
        ("Cyan", "#0891b2"),
        ("Violet", "#7c3aed"),
        ("Pink", "#db2777"),
        ("Red", "#dc2626"),
        ("Orange", "#ea580c"),
        ("Amber", "#d97706"),
        ("Slate", "#64748b"),
    ])
}

/// Font designs of an account name; an unknown id is `default`.
#[uniffi::export]
pub fn provider_font_designs() -> Vec<ProviderStyleChoice> {
    choices(&[
        ("Default", "default"),
        ("Rounded", "rounded"),
        ("Serif", "serif"),
        ("Monospaced", "monospaced"),
    ])
}

#[uniffi::export]
pub fn provider_font_weights() -> Vec<ProviderStyleChoice> {
    choices(&[("Regular", "regular"), ("Bold", "bold")])
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn providers() -> Vec<ProviderInfo> {
        crate::logic::models::provider_list(
            r#"[{"instance_id":"opencode-acp","label":"Work","driver_kind":"acp","available":true,"version":"acp-v1",
              "default_model":"azure/gpt-6-sol","brand":"opencode","binary":"/opt/homebrew/bin/opencode",
              "model_source":"agent","models_refreshed_at":1765900000,
              "models":[{"id":"azure/gpt-6-sol","label":"GPT-6 Sol","upstream":"Azure","context_window":200000,"supports_reasoning":true},
                        {"id":"openrouter/z-ai/glm-5.3:free","label":"GLM 5.3 (free)","upstream":"OpenRouter","context_window":200000,"supports_reasoning":true}]},
             {"instance_id":"gemini-acp","label":"Gemini CLI (ACP)","driver_kind":"acp","available":true,"version":"acp-v1",
              "default_model":null,"brand":"gemini","model_source":"signin","auth_required":"external","models":[]},
             {"instance_id":"claude-default","label":"Claude Code","driver_kind":"claude","available":true,"version":"2.1",
              "default_model":"claude-opus-5-5","models":[{"id":"claude-opus-5-5","label":"Claude Opus 5.5","context_window":1,"supports_reasoning":true}]}]"#
                .into(),
        )
        .unwrap()
    }

    #[test]
    fn decodes_brand_source_and_upstream() {
        let p = providers();
        let t = |i: usize| provider_texts(p[i].clone());
        assert_eq!(
            (t(0).logo_key.as_str(), t(2).logo_key.as_str()),
            ("opencode", "claude")
        );
        let route = |i: usize, m: usize| model_route_subtitle(p[i].models[m].clone());
        assert_eq!(route(0, 0).as_deref(), Some("Azure · azure/gpt-6-sol"));
        assert_eq!(route(2, 0).as_deref(), Some("claude-opus-5-5"));
        assert_eq!(
            (t(0).version_tag.as_deref(), t(2).version_tag.as_deref()),
            (Some("acp-v1"), Some("v2.1"))
        );
    }

    #[test]
    fn model_status_says_what_is_missing() {
        let p = providers();
        let t = |i: usize| provider_texts(p[i].clone());
        assert_eq!(t(0).model_status, "2 models");
        assert_eq!(t(0).listed_by.as_deref(), Some("Listed live by Work"));
        assert_eq!(t(1).model_status, "Sign in to load models");
        assert!(
            t(1).model_help
                .unwrap()
                .contains("Sign in with the gemini CLI")
        );
        assert_eq!(
            (t(2).model_status.as_str(), t(2).model_help, t(2).listed_by),
            ("1 model", None, None)
        );
        let with = |source: &str, auth: &str, i: usize| {
            let mut x = p[i].clone();
            x.model_source = Some(source.into());
            x.auth_required = Some(auth.into());
            provider_texts(x).model_status
        };
        assert_eq!(with("unresponsive", "", 0), "2 models · last check failed");
        assert_eq!(with("unresponsive", "", 2), "No reply to the model check");
        assert_eq!(with("default", "", 0), "Agent default model only");
        assert_eq!(with("default", "credentials", 0), "Connect to load models");
        assert_eq!(with("agent", "external", 0), "Sign in to load models");
    }

    /// Written from `Color(providerHex:)`.
    #[test]
    fn account_colors() {
        assert_eq!(provider_color(" #05980c ".into()), Some(0x05980C));
        assert_eq!(provider_color("abc".into()), Some(0xAABBCC));
        for bad in ["", "#12345", "red", "#gggggg"] {
            assert_eq!(provider_color(bad.into()), None);
        }
        assert_eq!(provider_foreground("#ffffff".into()), 0);
        assert_eq!(provider_foreground("#2563eb".into()), 0xFFFFFF);
        assert_eq!(provider_foreground("nope".into()), 0xFFFFFF);
        assert_eq!(provider_hex(0x05980C), "#05980c");
        assert!(
            provider_color_presets()
                .iter()
                .all(|p| provider_color(p.value.clone()).is_some())
        );
    }
}
