//! `PUT /api/settings` from an app of another version.
//!
//! An app sends the settings it knows. Deserialized as a whole `ServerSettings`, every field the
//! app does not know (one added by a newer daemon) took its default, so saving any setting from
//! an older iPhone reset the Mac's newer ones. [`ServerSettings::with_patch`] keeps the stored
//! value of every key the request leaves out.

use crate::ServerSettings;

impl ServerSettings {
    /// `self` with the keys of `patch` (a JSON object) put over it. A key `self` does not know is
    /// ignored; a value of the wrong type is an error, as with a plain deserialization.
    pub fn with_patch(
        &self,
        patch: serde_json::Value,
    ) -> Result<ServerSettings, serde_json::Error> {
        let mut merged = serde_json::to_value(self)?;
        if let (Some(base), serde_json::Value::Object(patch)) = (merged.as_object_mut(), patch) {
            for (key, value) in patch {
                base.insert(key, value);
            }
        }
        serde_json::from_value(merged)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::DeviceApproval;

    #[test]
    fn a_key_the_app_leaves_out_keeps_the_stored_value() {
        let stored = ServerSettings {
            enable_preview_tunnel: true,
            device_approval: DeviceApproval::Never,
            worktree_cleanup_after_days: 3,
            ..ServerSettings::default()
        };
        // An older app: no `enable_preview_tunnel`, no `device_approval`.
        let patch = serde_json::json!({ "theme": "dark", "keep_awake_while_working": false });
        let merged = stored.with_patch(patch).unwrap();
        assert_eq!(merged.theme, "dark");
        assert!(!merged.keep_awake_while_working);
        assert!(merged.enable_preview_tunnel);
        assert_eq!(merged.device_approval, DeviceApproval::Never);
        assert_eq!(merged.worktree_cleanup_after_days, 3);
    }

    #[test]
    fn the_account_limit_action_patch_keeps_every_other_key() {
        let stored = ServerSettings {
            theme: "dark".into(),
            worktree_cleanup_after_days: 5,
            ..ServerSettings::default()
        };
        let merged = stored
            .with_patch(serde_json::json!({ "account_limit_action": "wait" }))
            .unwrap();
        assert_eq!(merged.account_limit_action, crate::AccountLimitAction::Wait);
        assert_eq!(merged.theme, "dark");
        assert_eq!(merged.worktree_cleanup_after_days, 5);
    }

    #[test]
    fn a_key_from_a_newer_app_is_ignored_and_a_wrong_type_is_refused() {
        let stored = ServerSettings::default();
        let merged = stored
            .with_patch(serde_json::json!({ "hologram_mode": true, "theme": "light" }))
            .unwrap();
        assert_eq!(merged.theme, "light");
        assert!(
            stored
                .with_patch(serde_json::json!({ "theme": 3 }))
                .is_err()
        );
    }
}
