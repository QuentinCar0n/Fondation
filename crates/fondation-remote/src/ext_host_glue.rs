//! Wires the extension registry (`fondation-runtime` ext_host) to this daemon: managed policy
//! (`limits.extensions.allow` / `limits.extensions.deny`) and who the caller of a request is.

use std::sync::Arc;
use std::time::Duration;

use fondation_runtime::{Caller, ExtensionRegistry, Policy};
use serde::Deserialize;

use crate::FondationRuntime;
use crate::local_guard::{RequestAuth, current_request_auth};
use crate::managed_policy::{self, PolicyState};

/// `limits.extensions` of a managed policy. `deny`: these extensions are off and the user
/// cannot turn them on. `allow`: these are on and the user cannot turn them off. `deny` wins.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExtensionsLimits {
    #[serde(default)]
    pub allow: Option<Vec<String>>,
    #[serde(default)]
    pub deny: Option<Vec<String>>,
}

fn has(list: &Option<Vec<String>>, id: &str) -> bool {
    list.as_ref().is_some_and(|l| l.iter().any(|x| x == id))
}

/// The policy of one extension under `state`.
pub(crate) fn policy_of(state: &PolicyState, id: &str) -> Policy {
    let Some(l) = state.policy().and_then(|p| p.limits.extensions.as_ref()) else {
        return Policy::Allowed;
    };
    if has(&l.deny, id) {
        Policy::ForcedOff
    } else if has(&l.allow, id) {
        Policy::ForcedOn
    } else {
        Policy::Allowed
    }
}

/// The API token (the Mac app) is the owner. The Connect tunnel, paired clients and requests
/// without the token are remote: they can turn an extension off, never a sensitive one on.
fn caller() -> Caller {
    match current_request_auth() {
        Some(RequestAuth::Token) => Caller::Owner,
        _ => Caller::Remote,
    }
}

/// What extensions learn about Connect (`fondation_runtime::ConnectInfo`).
struct RelayConnectInfo(Arc<crate::cloud_relay::CloudState>);

impl fondation_runtime::ConnectInfo for RelayConnectInfo {
    fn machine_name(&self) -> String {
        crate::cloud_relay::machine_name()
    }

    fn device_list_age_ms(&self, now_ms: i64) -> Option<i64> {
        self.0.device_list_age_ms(now_ms)
    }
}

/// Gives extensions (Jumpspace) the Connect machine name and device list age.
pub(crate) fn register_connect_info(rt: &FondationRuntime) {
    fondation_runtime::set_connect_info(
        rt.extensions.host_services(),
        Arc::new(RelayConnectInfo(crate::cloud_relay::state(rt))),
    );
}

pub(crate) fn wire(reg: &ExtensionRegistry) {
    reg.set_policy(|id| policy_of(&managed_policy::current(), id));
    reg.set_caller(caller);
}

/// Applies policy changes (the policy file is re-read when it changes) every 30 seconds.
pub(crate) fn spawn_policy_watch(rt: &Arc<FondationRuntime>) {
    let rt = Arc::clone(rt);
    tokio::spawn(async move {
        loop {
            if rt
                .until_shutdown(tokio::time::sleep(Duration::from_secs(30)))
                .await
                .is_none()
            {
                rt.extensions.shutdown();
                return;
            }
            rt.extensions.reconcile();
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    #[test]
    fn deny_wins_over_allow() {
        let doc = serde_json::json!({
            "organization": "Acme",
            "limits": { "extensions": {
                "allow": ["dev.fondation.a", "dev.fondation.b"],
                "deny": ["dev.fondation.b"],
            } },
        });
        let p = managed_policy::parse_document(doc, "test", Path::new("/p.json")).unwrap();
        let state = PolicyState::Active(Arc::new(p));
        assert_eq!(policy_of(&state, "dev.fondation.a"), Policy::ForcedOn);
        assert_eq!(policy_of(&state, "dev.fondation.b"), Policy::ForcedOff);
        assert_eq!(policy_of(&state, "dev.fondation.c"), Policy::Allowed);
        assert_eq!(
            policy_of(&PolicyState::None, "dev.fondation.b"),
            Policy::Allowed
        );
    }
}
