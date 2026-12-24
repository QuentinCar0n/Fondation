//! The themes of the user: a file of Fondation or of VS Code, the copies, and a theme for the
//! light mode with another for the dark one (`SettingsBackgroundActivity.swift`, `ThemeMix`).

use serde_json::{Map, Value, json};

use super::accent::accent_palettes;
use super::registry::SettingValue;
use crate::logic::state::{DeviceState, StateError};

const BASE: &str = "pref.appearance.theme";
const LIGHT: &str = "pref.appearance.themeLight";
const DARK: &str = "pref.appearance.themeDark";
const CUSTOM: &str = "pref.appearance.customThemes";
const USUAL_ACCENT: u32 = 0x5D63E6;

/// A larger file is not read.
#[uniffi::export]
pub fn theme_file_limit() -> u64 {
    512 * 1024
}

/// Without the comments on a line of their own and the commas at the end of a list.
fn cleaned(text: &str) -> String {
    let lines = text.lines().filter(|l| !l.trim_start().starts_with("//"));
    let text = lines.collect::<Vec<_>>().join("\n");
    let mut out = String::with_capacity(text.len());
    let (mut quoted, mut escaped) = (false, false);
    for (i, c) in text.char_indices() {
        if quoted {
            quoted = escaped || c != '"';
            escaped = !escaped && c == '\\';
        } else if c == '"' {
            quoted = true;
        } else if c == ',' && text[i + 1..].trim_start().starts_with(['}', ']']) {
            continue;
        }
        out.push(c);
    }
    out
}

fn color(v: Option<&Value>) -> Option<u32> {
    match v? {
        Value::Number(n) => n.as_u64().and_then(|n| u32::try_from(n).ok()),
        Value::String(s) => {
            let hex: String = s.replace('#', "").chars().take(6).collect();
            let six = hex.len() == 6;
            six.then(|| u32::from_str_radix(&hex, 16).ok()).flatten()
        }
        _ => None,
    }
}

/// The theme of a file as `pref.appearance.customThemes` keeps it, or `None`.
#[uniffi::export]
pub fn theme_from_file(text: String) -> Option<String> {
    let v: Map<String, Value> = serde_json::from_str(&cleaned(&text)).ok()?;
    let name = v.get("name")?.as_str()?.trim();
    if name.is_empty() {
        return None;
    }
    let mut out = Map::from_iter([("name".to_owned(), json!(name))]);
    let mut put = |key: &str, value: Option<Value>| {
        if let Some(v) = value {
            out.insert(key.into(), v);
        }
    };
    if let Some(Value::Object(colors)) = v.get("colors") {
        let of = |k: &str| color(colors.get(k));
        let accent = of("button.background")
            .or_else(|| of("focusBorder"))
            .or_else(|| of("activityBarBadge.background"));
        put("accent", Some(json!(accent.unwrap_or(USUAL_ACCENT))));
        let kind = v.get("type").and_then(Value::as_str);
        let mode = kind.map(|t| match t.eq_ignore_ascii_case("light") {
            true => json!("light"),
            false => json!("dark"),
        });
        put("appearance", mode);
        for (key, from) in [
            ("background", "editor.background"),
            ("foreground", "editor.foreground"),
            ("border", "panel.border"),
        ] {
            put(key, of(from).map(|c| json!(c)));
        }
    } else {
        let accent = color(v.get("accent")).unwrap_or(USUAL_ACCENT);
        put("accent", Some(json!(accent)));
        for key in ["background", "foreground", "border"] {
            put(key, color(v.get(key)).map(|c| json!(c)));
        }
        for key in ["appearance", "customCSS"] {
            put(key, v.get(key).filter(|v| v.is_string()).cloned());
        }
    }
    Some(Value::Object(out).to_string())
}

/// "{name} copy", then "{name} copy 2"...
#[uniffi::export]
pub fn theme_copy_name(name: String, taken: Vec<String>) -> String {
    let mut next = format!("{name} copy");
    let mut n = 2;
    while taken.contains(&next) {
        next = format!("{name} copy {n}");
        n += 1;
    }
    next
}

fn text(state: &DeviceState, key: &str) -> String {
    match state.setting(key.into()) {
        Some(SettingValue::Text { value } | SettingValue::Json { value }) => value,
        _ => String::new(),
    }
}

fn set(state: &DeviceState, key: &str, value: String) -> Result<(), StateError> {
    state.set_setting(key.into(), SettingValue::Text { value })
}

fn half(state: &DeviceState, key: &str) -> String {
    let own = text(state, key);
    if !own.is_empty() {
        return own;
    }
    match text(state, BASE) {
        base if base.is_empty() => accent_palettes()[0].id.clone(),
        base => base,
    }
}

/// Uses a theme for one mode or both. The mode left out keeps the theme it has.
#[uniffi::export]
pub fn use_accent(
    state: &DeviceState,
    id: String,
    light: bool,
    dark: bool,
) -> Result<(), StateError> {
    if light && dark {
        state.remove_setting(LIGHT.into())?;
        state.remove_setting(DARK.into())?;
    } else {
        let keep = (half(state, LIGHT), half(state, DARK));
        set(state, LIGHT, if light { id.clone() } else { keep.0 })?;
        set(state, DARK, if dark { id.clone() } else { keep.1 })?;
    }
    set(state, BASE, id)
}

/// Light and dark do not have the same theme.
#[uniffi::export]
pub fn is_theme_mixed(state: &DeviceState) -> bool {
    half(state, LIGHT) != half(state, DARK)
}

/// Forgets a theme of the user. Where it was in use, the usual one comes back.
#[uniffi::export]
pub fn remove_custom_theme(state: &DeviceState, name: String) -> Result<(), StateError> {
    let mut list: Vec<Value> = serde_json::from_str(&text(state, CUSTOM)).unwrap_or_default();
    list.retain(|t| t["name"] != name.as_str());
    set(state, CUSTOM, Value::Array(list).to_string())?;
    let id = format!("custom:{name}");
    for key in [BASE, LIGHT, DARK] {
        if text(state, key) == id {
            state.remove_setting(key.into())?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(text: &str) -> Option<Value> {
        theme_from_file(text.into()).map(|t| serde_json::from_str(&t).unwrap())
    }

    #[test]
    fn files_of_fondation_and_of_vs_code() {
        let code = "{\n  // a comment\n  \"name\": \"Night, ] owl\", \"type\": \"dark\",\n  \"colors\": {\"focusBorder\": \"#112233ff\", \"editor.background\": \"#000001\",},\n}";
        let read = json!({"name": "Night, ] owl", "accent": 0x112233, "appearance": "dark", "background": 1});
        assert_eq!(parsed(code).unwrap(), read);
        let own = r##"{"name":" Rosewood ","accent":"#AA0011","customCSS":"a{}","border":7}"##;
        let read = json!({"name": "Rosewood", "accent": 0xAA0011, "customCSS": "a{}", "border": 7});
        assert_eq!(parsed(own).unwrap(), read);
        assert_eq!(parsed(r#"{"name":"x"}"#).unwrap()["accent"], USUAL_ACCENT);
        for bad in ["", "[]", "{}", r#"{"name":"  "}"#] {
            assert!(parsed(bad).is_none(), "{bad}");
        }
    }

    #[test]
    fn copies_have_a_name_of_their_own() {
        let name = |taken: &[&str]| {
            let taken = taken.iter().map(|t| t.to_string()).collect();
            theme_copy_name("A".into(), taken)
        };
        assert_eq!(name(&["A"]), "A copy");
        assert_eq!(name(&["A copy", "A copy 2"]), "A copy 3");
    }

    #[test]
    fn one_theme_for_each_mode_and_the_usual_one_when_it_goes() {
        let d = DeviceState::in_memory();
        set(&d, CUSTOM, r#"[{"name":"Mine","accent":1}]"#.into()).unwrap();
        assert!(!is_theme_mixed(&d));
        use_accent(&d, "sage".into(), true, true).unwrap();
        use_accent(&d, "custom:Mine".into(), false, true).unwrap();
        assert!(is_theme_mixed(&d));
        assert_eq!(half(&d, LIGHT), "sage");
        assert_eq!(half(&d, DARK), "custom:Mine");
        remove_custom_theme(&d, "Mine".into()).unwrap();
        assert_eq!(text(&d, CUSTOM), "[]");
        assert_eq!(half(&d, DARK), "fondation");
        use_accent(&d, "rose".into(), true, true).unwrap();
        assert!(!is_theme_mixed(&d));
    }
}
