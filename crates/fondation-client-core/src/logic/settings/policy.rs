//! Managed policy (`ManagedPolicy.swift`): the daemon reads the policy of the organization and
//! publishes its summary on `GET /api/policy`; the apps show its phrases as they are. Without a
//! policy nothing is shown.

use std::collections::HashMap;

use serde_json::{Map, Value};

use crate::logic::swift;

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct PolicySummary {
    pub managed: bool,
    pub organization: Option<String>,
    pub support_url: Option<String>,
    pub locked_settings: Vec<String>,
    pub max_runtime_mode: Option<String>,
    pub allowed_drivers: Option<Vec<String>>,
    pub messages: HashMap<String, String>,
    pub invalid: bool,
    pub error: Option<String>,
}

/// Least time between two loads (ms); a page that needs a fresh answer ignores it.
pub const POLICY_RELOAD_MS: i64 = 10_000;

/// `decodeIfPresent`: absent and null are `None`; another type fails the whole decode.
fn opt<T>(
    o: &Map<String, Value>,
    key: &str,
    read: impl Fn(&Value) -> Option<T>,
) -> Result<Option<T>, ()> {
    match o.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => read(v).map(Some).ok_or(()),
    }
}

fn string(v: &Value) -> Option<String> {
    v.as_str().map(Into::into)
}

fn strings(v: &Value) -> Option<Vec<String>> {
    v.as_array()?.iter().map(string).collect()
}

fn decode(o: &Map<String, Value>) -> Result<PolicySummary, ()> {
    let organization = opt(o, "organization", string)?;
    let limits = o.get("limits").and_then(Value::as_object);
    Ok(PolicySummary {
        managed: opt(o, "managed", Value::as_bool)?.unwrap_or(organization.is_some()),
        support_url: opt(o, "supportUrl", string)?,
        locked_settings: opt(o, "lockedSettings", strings)?.unwrap_or_default(),
        messages: opt(o, "messages", |v| {
            v.as_object()?
                .iter()
                .map(|(k, v)| Some((k.clone(), string(v)?)))
                .collect()
        })?
        .unwrap_or_default(),
        invalid: opt(o, "invalid", Value::as_bool)?.unwrap_or(false),
        error: opt(o, "error", string)?,
        max_runtime_mode: match limits {
            Some(l) => opt(l, "maxRuntimeMode", string)?,
            None => None,
        },
        allowed_drivers: limits
            .and_then(|l| l.get("providers")?.as_object())
            .and_then(|p| strings(p.get("allowedDrivers")?)),
        organization,
    })
}

/// The answer of `GET /api/policy`. Only statuses 200 and 503 say something (503: the policy is
/// invalid): on another status keep the summary shown. `None` on these two: nothing readable.
#[uniffi::export]
pub fn policy_summary(body: String) -> Option<PolicySummary> {
    decode(&swift::json_object(&body)?).ok()
}

/// Whether the summary shown may be loaded again.
#[uniffi::export]
pub fn policy_should_load(loaded_at_ms: Option<i64>, now_ms: i64, force: bool) -> bool {
    force || loaded_at_ms.is_none_or(|t| now_ms - t >= POLICY_RELOAD_MS)
}

/// The organization shown on the page, only under a policy.
#[uniffi::export]
pub fn policy_organization(policy: &PolicySummary) -> Option<String> {
    policy.organization.clone().filter(|_| policy.managed)
}

/// Why a capability is refused (`webhookTasks`, `worktreeLayoutCommands`, `browserCookieImport`,
/// `previewTunnel`, `remoteClients`, `connect`, `linkedEnvironments`, `updates`, `nightly`). An
/// invalid policy refuses everything with its error.
#[uniffi::export]
pub fn policy_denial(policy: &PolicySummary, capability: String) -> Option<String> {
    if !policy.managed {
        return None;
    }
    if policy.invalid {
        return policy.error.clone();
    }
    policy.messages.get(&capability).cloned()
}

/// Why a permission mode (`supervised`, `auto_accept_edits`, `auto`, `full_access`) is above the
/// ceiling of the policy.
#[uniffi::export]
pub fn policy_runtime_denial(policy: &PolicySummary, mode: String) -> Option<String> {
    let ceiling = policy
        .max_runtime_mode
        .as_deref()
        .filter(|_| policy.managed)?;
    let wire = match mode.as_str() {
        "supervised" => "approval-required",
        "auto_accept_edits" => "auto-accept-edits",
        "full_access" => "full-access",
        other => other,
    };
    let rank = |m: &str| {
        [
            "approval-required",
            "auto-accept-edits",
            "auto",
            "full-access",
        ]
        .iter()
        .position(|o| *o == m)
    };
    if rank(wire)? > rank(ceiling)? {
        policy.messages.get("maxRuntimeMode").cloned()
    } else {
        None
    }
}

/// The phrase of the ceiling, shown even when the chosen mode is allowed.
#[uniffi::export]
pub fn policy_ceiling_message(policy: &PolicySummary) -> Option<String> {
    policy
        .messages
        .get("maxRuntimeMode")
        .filter(|_| policy.managed)
        .cloned()
}

/// Whether a setting is locked: its path, a parent, a child, or the same last segment.
#[uniffi::export]
pub fn policy_locked(policy: &PolicySummary, path: String) -> bool {
    let last = |s: &str| s.split('.').rfind(|p| !p.is_empty()).map(str::to_string);
    let leaf = last(&path).unwrap_or_else(|| path.clone());
    policy.managed
        && policy.locked_settings.iter().any(|l| {
            *l == path
                || l.starts_with(&format!("{path}."))
                || path.starts_with(&format!("{l}."))
                || *l == leaf
                || last(l).as_deref() == Some(leaf.as_str())
        })
}

/// Why an agent program may not be used, from the drivers the policy allows.
#[uniffi::export]
pub fn policy_provider_denial(
    policy: &PolicySummary,
    driver: String,
    label: String,
) -> Option<String> {
    let allowed = policy.allowed_drivers.as_ref().filter(|_| policy.managed)?;
    if allowed.contains(&driver) {
        return None;
    }
    let who = policy_organization(policy)
        .filter(|o| !o.is_empty())
        .map_or_else(
            || "Your organization policy".into(),
            |o| format!("{o}'s policy"),
        );
    Some(format!("{who} does not allow the {label} provider."))
}

#[uniffi::export]
pub fn policy_locked_reason(policy: &PolicySummary, path: String) -> Option<String> {
    let org = policy_organization(policy)?;
    policy_locked(policy, path).then(|| format!("Managed by {org}."))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_driver_outside_the_policy_is_refused() {
        let p = policy_summary(POLICY.into()).unwrap();
        let say = |p: &PolicySummary, d: &str| policy_provider_denial(p, d.into(), "Codex".into());
        assert_eq!(say(&p, "claude"), None);
        assert_eq!(
            say(&p, "codex").as_deref(),
            Some("Acme's policy does not allow the Codex provider.")
        );
        let unnamed = PolicySummary {
            organization: None,
            ..p
        };
        assert_eq!(
            say(&unnamed, "codex").as_deref(),
            Some("Your organization policy does not allow the Codex provider.")
        );
        assert_eq!(say(&PolicySummary::default(), "codex"), None);
    }

    const POLICY: &str = r#"
    {"managed":true,"organization":"Acme","lockedSettings":["agentBrowserAccess","defaultRuntimeMode"],
     "limits":{"maxRuntimeMode":"auto-accept-edits","webhookTasks":false,"providers":{"allowedDrivers":["claude"]}},
     "source":"file",
     "messages":{"maxRuntimeMode":"Acme limits threads to Auto-accept edits.","webhookTasks":"Acme's policy does not allow webhook tasks.","lockedSetting":"Managed by Acme."}}"#;

    #[test]
    fn decodes_summary_and_answers_denials() {
        let p = policy_summary(POLICY.into()).unwrap();
        assert_eq!(policy_organization(&p).as_deref(), Some("Acme"));
        assert_eq!(p.allowed_drivers, Some(vec!["claude".to_string()]));
        let denial = |k: &str| policy_denial(&p, k.into());
        assert_eq!(
            denial("webhookTasks").as_deref(),
            Some("Acme's policy does not allow webhook tasks.")
        );
        assert_eq!(denial("previewTunnel"), None);
        let runtime = |m: &str| policy_runtime_denial(&p, m.into());
        assert_eq!(
            runtime("full_access").as_deref(),
            Some("Acme limits threads to Auto-accept edits.")
        );
        assert_eq!(runtime("auto_accept_edits"), None);
        assert_eq!(runtime("supervised"), None);
        assert_eq!(runtime("unknown"), None);
        assert!(policy_ceiling_message(&p).is_some());
        assert!(policy_locked(&p, "project.p1.agentBrowserAccess".into()));
        assert!(!policy_locked(&p, "autoPullDefault".into()));
        assert_eq!(
            policy_locked_reason(&p, "agentBrowserAccess".into()).as_deref(),
            Some("Managed by Acme.")
        );
    }

    #[test]
    fn no_policy_changes_nothing() {
        let p = policy_summary(r#"{"managed":false}"#.into()).unwrap();
        assert_eq!(policy_organization(&p), None);
        assert_eq!(policy_denial(&p, "webhookTasks".into()), None);
        assert_eq!(policy_runtime_denial(&p, "full_access".into()), None);
        assert!(!policy_locked(&p, "agentBrowserAccess".into()));
    }

    #[test]
    fn invalid_policy_shows_the_reason() {
        let p = policy_summary(
            r#"{"managed":true,"invalid":true,"error":"Fondation cannot use the managed policy at /x: bad."}"#.into(),
        )
        .unwrap();
        assert_eq!(
            policy_denial(&p, "webhookTasks".into()).as_deref(),
            Some("Fondation cannot use the managed policy at /x: bad.")
        );
    }

    #[test]
    fn loads_at_most_every_ten_seconds() {
        assert!(policy_should_load(None, 5, false));
        assert!(!policy_should_load(Some(0), 9_999, false));
        assert!(policy_should_load(Some(0), 10_000, false));
        assert!(policy_should_load(Some(0), 1, true));
    }
}
