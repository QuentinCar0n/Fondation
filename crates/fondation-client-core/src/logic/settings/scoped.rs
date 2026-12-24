//! A value of the machine that a project may have for itself: its key, what it is worth, and
//! whether the computers chosen agree (`msScopedKey`, `MSSettingsTargets.uniform`).

use super::registry::{SettingValue, find};
use super::registry_machine::PROJECT_SETTINGS;

/// Whether a project may have its own value.
#[uniffi::export]
pub fn is_project_setting(name: &str) -> bool {
    PROJECT_SETTINGS.contains(&name)
}

/// The key of `/api/kv` of a setting, by its name without prefix (`autoSettleMerged`): the one of
/// the project when it may have its own, else the one of the machine.
#[uniffi::export]
pub fn machine_setting_key(name: &str, project_id: Option<String>) -> String {
    match project_id {
        Some(id) if is_project_setting(name) => format!("settings.project.{id}.{name}"),
        _ => format!("settings.{name}"),
    }
}

/// What a setting is worth, from the JSON stored under its keys: the project's own value, else the
/// one of the machine, else the default. A value of another type, or an unknown choice, counts as
/// absent; the days of auto-settle written as a number are read. `None`: not a setting.
#[uniffi::export]
pub fn machine_setting_value(
    name: &str,
    project_json: Option<String>,
    machine_json: Option<String>,
) -> Option<SettingValue> {
    let entry = find(&format!("settings.{name}"))?;
    let read = |json: Option<String>| {
        let value: serde_json::Value = serde_json::from_str(&json?).ok()?;
        entry.read(&value).or_else(|| {
            let days = value.as_u64().filter(|_| name == "autoSettleAfterDays")?;
            Some(SettingValue::text(days.to_string()))
        })
    };
    read(project_json)
        .or_else(|| read(machine_json))
        .or_else(|| entry.default_value())
}

/// The JSON to store for a value. `None`: the key does not take it (a number where the iPhone
/// reads a text).
#[uniffi::export]
pub fn machine_setting_json(key: &str, value: SettingValue) -> Option<String> {
    find(key)
        .filter(|e| e.accepts(&value))
        .and_then(|_| value.to_json())
        .map(|v| v.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn value(name: &str, project: Option<&str>, machine: Option<&str>) -> SettingValue {
        machine_setting_value(name, project.map(Into::into), machine.map(Into::into)).unwrap()
    }

    #[test]
    fn the_key_follows_the_project_only_where_it_may_differ() {
        let key = |name| machine_setting_key(name, Some("p1".into()));
        assert_eq!(
            key("continueAfterRestart"),
            "settings.project.p1.continueAfterRestart"
        );
        assert_eq!(key("checkProviderUpdates"), "settings.checkProviderUpdates");
        assert_eq!(
            machine_setting_key("autoSettleMerged", None),
            "settings.autoSettleMerged"
        );
    }

    #[test]
    fn a_project_follows_the_machine_until_it_has_its_own_value() {
        let on = SettingValue::bool(true);
        let off = SettingValue::bool(false);
        assert_eq!(value("continueAfterRestart", None, None), on);
        assert_eq!(value("continueAfterRestart", None, Some("false")), off);
        assert_eq!(
            value("continueAfterRestart", Some("true"), Some("false")),
            on
        );
        // Another type is not a value.
        assert_eq!(
            value("continueAfterRestart", Some("\"no\""), Some("false")),
            off
        );
        assert_eq!(
            value("branchNamingMode", Some("\"new\""), None),
            SettingValue::text("static")
        );
        assert!(machine_setting_value("nope", None, None).is_none());
    }

    #[test]
    fn days_are_read_as_a_number_and_written_as_a_text() {
        assert_eq!(
            value("autoSettleAfterDays", None, Some("14")),
            SettingValue::text("14")
        );
        assert_eq!(
            value("autoSettleAfterDays", None, Some("\"\"")),
            SettingValue::text("")
        );
        let key = "settings.project.p.autoSettleAfterDays";
        assert_eq!(
            machine_setting_json(key, SettingValue::text("9")).as_deref(),
            Some("\"9\"")
        );
        assert_eq!(
            machine_setting_json(key, SettingValue::Int { value: 9 }),
            None
        );
    }
}
