//! Rules the Swift app keeps on its wire types (`Models.swift`). The page of a timeline that still
//! loads when one of its items cannot be read is in `timeline.rs`.

use serde_json::Value;

/// Memory of an idle machine: `41.5 MB`.
#[uniffi::export]
pub fn idle_memory_text(idle_rss_kb: u64) -> String {
    format!("{:.1} MB", idle_rss_kb as f64 / 1024.0)
}

/// What a select of a model starts with: the default of the machine, else its first choice.
#[uniffi::export]
pub fn select_default_choice(default: Option<String>, choices: Vec<String>) -> Option<String> {
    default.or_else(|| choices.into_iter().next())
}

/// A member of a workflow that is done, whatever the end.
#[uniffi::export]
pub fn is_workflow_member_settled(status: &str) -> bool {
    !matches!(status, "pending" | "running" | "waiting")
}

/// Members of a phase that are done.
#[uniffi::export]
pub fn workflow_settled_count(statuses: Vec<String>) -> u32 {
    let settled = statuses.iter().filter(|s| is_workflow_member_settled(s));
    settled.count() as u32
}

/// What a thread row waits for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ThreadWait {
    Nothing,
    /// The badge says `Approval`. Also an old machine, that does not say the kind.
    Approval,
    /// The badge says `Input`.
    Input,
}

#[uniffi::export]
pub fn thread_wait(pending_approvals: u32, pending_request_kind: Option<String>) -> ThreadWait {
    match pending_request_kind.as_deref() {
        _ if pending_approvals == 0 => ThreadWait::Nothing,
        Some("user_input") => ThreadWait::Input,
        _ => ThreadWait::Approval,
    }
}

/// Settings of the machine that an older one leaves out, with what they mean then.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MachineDefaults {
    /// `always`, `outside_local_network` or `never`.
    pub device_approval: String,
    /// `offer`, `switch` or `wait`.
    pub account_limit_action: String,
    pub coordinator_max_children: i64,
    pub max_turns_per_account: i64,
}

/// From the JSON of `/api/settings`.
#[uniffi::export]
pub fn machine_defaults(settings_json: &str) -> MachineDefaults {
    let v: Value = serde_json::from_str(settings_json).unwrap_or_default();
    let text = |k: &str, d: &str| v[k].as_str().unwrap_or(d).to_string();
    let number = |k: &str, d: i64| v[k].as_i64().unwrap_or(d);
    MachineDefaults {
        device_approval: text("device_approval", "always"),
        account_limit_action: text("account_limit_action", "offer"),
        coordinator_max_children: number("coordinator_max_children", 4),
        max_turns_per_account: number("max_turns_per_account", 6),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Written from the computed properties of `Models.swift`.
    #[test]
    fn small_rules_of_the_wire_types() {
        assert_eq!(idle_memory_text(42_496), "41.5 MB");
        let choices = || vec!["a".to_string(), "b".into()];
        assert_eq!(select_default_choice(None, choices()).as_deref(), Some("a"));
        assert_eq!(
            select_default_choice(Some("b".into()), choices()).as_deref(),
            Some("b")
        );
        let s = ["pending", "running", "waiting", "completed", "failed"].map(String::from);
        assert_eq!(workflow_settled_count(s.to_vec()), 2);
        let wait = |n, k: Option<&str>| thread_wait(n, k.map(Into::into));
        assert_eq!(wait(1, None), ThreadWait::Approval);
        assert_eq!(wait(1, Some("secret")), ThreadWait::Approval);
        assert_eq!(wait(2, Some("user_input")), ThreadWait::Input);
        assert_eq!(wait(0, Some("approval")), ThreadWait::Nothing);
    }

    #[test]
    fn an_older_machine_has_the_defaults() {
        let d = machine_defaults(r#"{"account_limit_action":"wait"}"#);
        assert_eq!(
            (d.device_approval.as_str(), d.account_limit_action.as_str()),
            ("always", "wait")
        );
        assert_eq!(
            (d.coordinator_max_children, d.max_turns_per_account),
            (4, 6)
        );
    }
}
