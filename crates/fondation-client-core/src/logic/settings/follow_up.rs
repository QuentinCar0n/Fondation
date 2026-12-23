//! The shared follow-up setting (`FollowUpRouting.swift`): where a message sent during a turn
//! goes. A field of the machine's settings, `follow_up_mode`.

use crate::logic::state::{DeviceState, StateError};

pub const FIELD: &str = "follow_up_mode";
const MIGRATED: &str = "fondation.followUp.migrated";
/// Values in the order of the picker; `auto` when the machine has none.
const VALUES: [&str; 4] = ["auto", "ask", "queue", "steer"];

#[uniffi::export]
pub fn follow_up_values() -> Vec<String> {
    VALUES.iter().map(|v| v.to_string()).collect()
}

#[uniffi::export]
pub fn is_follow_up_value(value: String) -> bool {
    VALUES.contains(&value.as_str())
}

/// The value in effect.
#[uniffi::export]
pub fn follow_up_setting(daemon: Option<String>) -> String {
    daemon.unwrap_or_else(|| "auto".into())
}

/// The old local choice an app imports: only one the user made, and only while the machine has
/// none, so the first app wins.
pub fn migrated(daemon: Option<&str>, old_local: Option<&str>) -> Option<String> {
    old_local
        .filter(|v| daemon.is_none() && matches!(*v, "queue" | "steer"))
        .map(Into::into)
}

/// The value to save on the machine once, from the old key of this app
/// (`fondation.mobile.followUp`, `pref.chat.followUpBehavior`). Call it when the machine's
/// settings are loaded; save the value, then call `follow_up_migration_done`. With `None`, call
/// `follow_up_migration_done` at once.
#[uniffi::export]
pub fn follow_up_to_migrate(
    state: &DeviceState,
    old_key: String,
    daemon: Option<String>,
) -> Option<String> {
    if state.pref_bool(MIGRATED) == Some(true) {
        return None;
    }
    migrated(daemon.as_deref(), state.pref_str(&old_key).as_deref())
}

#[uniffi::export]
pub fn follow_up_migration_done(state: &DeviceState) -> Result<(), StateError> {
    state.set_pref(MIGRATED, true.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_an_explicit_old_choice_is_imported_and_only_once() {
        assert_eq!(migrated(None, Some("steer")).as_deref(), Some("steer"));
        assert_eq!(migrated(None, Some("queue")).as_deref(), Some("queue"));
        assert_eq!(migrated(None, None), None);
        assert_eq!(migrated(Some("auto"), Some("steer")), None);
        assert_eq!(migrated(None, Some("bogus")), None);

        let d = DeviceState::in_memory();
        let key = "fondation.mobile.followUp".to_string();
        d.set_pref(&key, "steer".into()).unwrap();
        let next = || follow_up_to_migrate(&d, key.clone(), None);
        assert_eq!(next().as_deref(), Some("steer"));
        follow_up_migration_done(&d).unwrap();
        assert_eq!(next(), None);
    }

    #[test]
    fn values_are_the_shared_ones() {
        assert_eq!(follow_up_values(), ["auto", "ask", "queue", "steer"]);
        assert!(is_follow_up_value("ask".into()) && !is_follow_up_value("later".into()));
        assert_eq!(follow_up_setting(None), "auto");
    }
}
