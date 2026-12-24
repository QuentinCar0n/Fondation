//! What `secret_get` and `onepassword_get` hand to the agent, and the words of their cards.

use fondation_runtime::secrets::{self, Site};
use serde_json::{Value, json};

use crate::secret_requests::{RefUse, store_ref_for};

/// Where the value goes, for the end of the sentence on the card.
pub(super) fn place(delivery: &str, sites: &[Site]) -> String {
    if delivery != "secretRef" {
        return "for a command the agent runs".into();
    }
    if sites.is_empty() {
        "on a page in the browser".into()
    } else {
        format!("on {}", secrets::hosts(sites))
    }
}

/// Hands a secret value to the agent's tools: an owner-only file (default) or a one-use
/// `secretRef` for a secure page of `sites`. The value never appears in the result.
pub(super) fn deliver_secret(
    shown: &str,
    env: &str,
    value: String,
    delivery: &str,
    sites: Vec<Site>,
) -> Result<Value, String> {
    if delivery == "secretRef" {
        let note = format!(
            "One use, for preview_act type, {} (HTTPS). Never print or echo the value.",
            place(delivery, &sites)
        );
        let r = store_ref_for(value, RefUse::of_item(sites));
        return Ok(json!({ "name": shown, "secretRef": r, "note": note }));
    }
    let name = env;
    {
        let delivery = format!("vault_{}", uuid::Uuid::new_v4().simple());
        let files = secrets::files()
            .write(&delivery, [(name, value.as_str())], secrets::SHORT_TTL)
            .map_err(|e| e.to_string())?;
        let path = &files[name];
        Ok(json!({
            "name": shown,
            "file": path.display().to_string(),
            "usage": format!("export {name}=\"$(cat '{}')\"", path.display()),
            "expires_in_seconds": secrets::SHORT_TTL.as_secs(),
            "note": "Read the file only inside the command that needs it. Never print, echo or commit the value."
        }))
    }
}

/// `OP_GitHub_password` -> `OP_GITHUB_PASSWORD`: an environment variable name and file name.
pub(super) fn env_name(raw: &str) -> String {
    let mut out: String = raw
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_uppercase()
            } else {
                '_'
            }
        })
        .collect();
    while out.contains("__") {
        out = out.replace("__", "_");
    }
    let out = out.trim_matches('_').chars().take(64).collect::<String>();
    if out.is_empty() {
        "OP_SECRET".into()
    } else {
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The conversation backup hides every value that an agent or a page got.
    #[test]
    fn a_value_handed_over_is_known_to_the_backup() {
        let dir = tempfile::tempdir().unwrap();
        let id = fondation_auth::HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = fondation_store::FondationStore::open(&dir.path().join("db")).unwrap();
        let assets = fondation_auth::AssetStore::new(dir.path().join("assets")).unwrap();
        let rt = crate::FondationRuntime::new(
            id,
            store.into(),
            assets.into(),
            std::sync::Arc::new(fondation_providers::ProviderRegistry::default()),
            0,
        );
        for (name, value) in [
            ("DEPLOY_TOKEN", "fake-in-a-file"),
            ("USERNAME", "fake-user-name"),
        ] {
            let out = deliver_secret(name, name, value.into(), "file", vec![]).unwrap();
            let file = std::path::PathBuf::from(out["file"].as_str().unwrap());
            let _ = std::fs::remove_dir_all(file.parent().unwrap());
        }
        crate::preview_login::note_typed("tab_backup", "fake-on-a-page");
        let known = rt.secret_values_in_memory();
        assert!(known.iter().any(|v| v == "fake-in-a-file"));
        assert!(known.iter().any(|v| v == "fake-on-a-page"));
        // A user name is no secret.
        assert!(!known.iter().any(|v| v == "fake-user-name"));
    }

    #[test]
    fn env_names() {
        assert_eq!(
            env_name("OP_GitHub (work)_API token"),
            "OP_GITHUB_WORK_API_TOKEN"
        );
        assert_eq!(env_name("__"), "OP_SECRET");
    }
}
