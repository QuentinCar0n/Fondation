//! Types shared by the daemon and the apps for several Claude and Codex accounts
//! (docs/superpowers/specs/2026-12-18-multi-accounts-design.md).

use serde::{Deserialize, Serialize};

/// What the daemon does when an account reports its usage limit (`account_limit_action`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountLimitAction {
    /// The thread offers "Continue with <account>" for each account with quota left.
    #[default]
    Offer,
    /// The thread continues on the next account with quota left, at most once per hour.
    Switch,
    /// The thread waits for the limit to reset.
    Wait,
}

/// An item of the main provider folder an account can share (link) or own (copy).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SharedItem {
    Instructions,
    Memory,
    Mcp,
    Skills,
    Settings,
}

impl SharedItem {
    pub const ALL: [SharedItem; 5] = [
        SharedItem::Instructions,
        SharedItem::Memory,
        SharedItem::Mcp,
        SharedItem::Skills,
        SharedItem::Settings,
    ];
}

/// Where an account comes from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AccountKind {
    /// The user's own folder (`~/.claude`, `~/.codex`). Never moved, never deleted.
    Main,
    /// Created by Fondation under `<data_dir>/accounts/<id>/`.
    Managed,
    /// A provider instance with its own folder made outside Fondation. Folder never managed.
    External,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ServerSettings;
    use serde_json::json;

    #[test]
    fn settings_without_the_key_default_to_offer() {
        let s: ServerSettings = serde_json::from_str("{}").unwrap();
        assert_eq!(s.account_limit_action, AccountLimitAction::Offer);
        let s: ServerSettings =
            serde_json::from_value(json!({"account_limit_action": "switch"})).unwrap();
        assert_eq!(s.account_limit_action, AccountLimitAction::Switch);
        assert_eq!(serde_json::to_value(SharedItem::Mcp).unwrap(), json!("mcp"));
        assert_eq!(
            serde_json::to_value(AccountKind::External).unwrap(),
            json!("external")
        );
    }
}
