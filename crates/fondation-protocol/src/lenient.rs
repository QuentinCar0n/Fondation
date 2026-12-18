//! Lists read from a peer or a file of another version, where one unknown value must not fail
//! the whole value.

use serde::{Deserialize, Deserializer};

use crate::AuthScope;

/// A list of scopes that drops the names this build does not know (a scope added by a newer
/// daemon), instead of failing the `Welcome` frame or the paired-clients file after a rollback.
/// Use with `#[serde(deserialize_with = "fondation_protocol::lenient_scopes")]`.
pub fn lenient_scopes<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<AuthScope>, D::Error> {
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum Scope {
        Known(AuthScope),
        Other(serde::de::IgnoredAny),
    }
    Ok(Vec::<Scope>::deserialize(d)?
        .into_iter()
        .filter_map(|s| match s {
            Scope::Known(s) => Some(s),
            Scope::Other(_) => None,
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use crate::{AuthScope, EnvironmentDescriptor, FramePayload};

    #[test]
    fn a_welcome_with_a_scope_from_a_newer_daemon_still_decodes() {
        let env: EnvironmentDescriptor = serde_json::from_value(serde_json::json!({
            "environment_id": "env_1", "name": "Mac", "hostname": "mac", "os": "macos",
            "arch": "aarch64", "always_on": true, "protocol_version": 2, "daemon_version": "1",
            "idle_rss_kb": 1, "routes": []
        }))
        .unwrap();
        let known = serde_json::to_value(AuthScope::OrchestrationRead).unwrap();
        let v = serde_json::json!({
            "frame": "welcome",
            "environment": env,
            "granted_scopes": [known, "hologram-operate"],
        });
        let from_json: FramePayload = serde_json::from_value(v.clone()).unwrap();
        let from_rmp: FramePayload =
            rmp_serde::from_slice(&rmp_serde::to_vec_named(&v).unwrap()).unwrap();
        for p in [from_json, from_rmp] {
            match p {
                FramePayload::Welcome { granted_scopes, .. } => {
                    assert_eq!(granted_scopes, vec![AuthScope::OrchestrationRead])
                }
                other => panic!("{other:?}"),
            }
        }
    }
}
