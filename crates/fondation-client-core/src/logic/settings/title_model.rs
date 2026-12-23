//! "Title generation model" (`TitleGenerationSetting.swift`), kept in the machine's KV under
//! `text_generation_model`.

use serde::{Deserialize, Serialize};

pub const TITLE_MODEL_KEY: &str = "text_generation_model";

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(default)]
pub struct TitleModelSetting {
    pub off: bool,
    /// `None`: the provider of the thread.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub instance_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// "Thread title instructions", added to the prompt.
    pub instructions: String,
}

/// The stored value; absent or unreadable gives the defaults.
#[uniffi::export]
pub fn title_model_setting(json: Option<String>) -> TitleModelSetting {
    let Some(mut v) = json.and_then(|j| crate::logic::swift::json_object(&j)) else {
        return TitleModelSetting::default();
    };
    v.retain(|_, x| !x.is_null());
    serde_json::from_value(v.into()).unwrap_or_default()
}

#[uniffi::export]
pub fn title_model_setting_json(setting: TitleModelSetting) -> String {
    serde_json::to_string(&setting).unwrap_or_default()
}

/// Value of the picker: `""` (the thread's provider), `off`, `instance` or `instance/model`.
#[uniffi::export]
pub fn title_model_selection(setting: &TitleModelSetting) -> String {
    if setting.off {
        return "off".into();
    }
    let set = |v: &Option<String>| v.clone().filter(|s| !s.is_empty());
    match (set(&setting.instance_id), set(&setting.model)) {
        (None, _) => String::new(),
        (Some(i), None) => i,
        (Some(i), Some(m)) => format!("{i}/{m}"),
    }
}

#[uniffi::export]
pub fn title_model_with_selection(
    mut setting: TitleModelSetting,
    value: String,
) -> TitleModelSetting {
    setting.off = value == "off";
    (setting.instance_id, setting.model) = (None, None);
    if !setting.off && !value.is_empty() {
        // Swift's `split` drops empty parts: "/m" is the instance "m".
        let mut parts = value.trim_start_matches('/').splitn(2, '/');
        setting.instance_id = parts.next().filter(|p| !p.is_empty()).map(Into::into);
        setting.model = parts.next().filter(|p| !p.is_empty()).map(Into::into);
    }
    setting
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selection_maps_both_ways() {
        let base = title_model_setting(Some(r#"{"instructions":"Short"}"#.into()));
        for v in ["", "off", "claude", "claude/opus/1"] {
            let s = title_model_with_selection(base.clone(), v.into());
            assert_eq!(title_model_selection(&s), v);
            assert_eq!(s.instructions, "Short");
            assert_eq!(
                title_model_setting(Some(title_model_setting_json(s.clone()))),
                s
            );
        }
        let s = title_model_with_selection(base, "codex/".into());
        assert_eq!((s.instance_id.as_deref(), s.model), (Some("codex"), None));
    }

    #[test]
    fn absent_or_broken_values_are_the_defaults() {
        assert_eq!(title_model_setting(None), TitleModelSetting::default());
        assert_eq!(
            title_model_setting(Some("x".into())),
            TitleModelSetting::default()
        );
        assert_eq!(
            title_model_setting(Some(r#"{"off":null,"model":null}"#.into())),
            TitleModelSetting::default()
        );
    }
}
