//! What `secret_get` and `onepassword_get` hand to the agent, and the words of their cards.

use fondation_runtime::secrets::{self, Site};
use serde_json::{Value, json};

use crate::secret_requests::{RefUse, store_ref_for};

/// Where the value goes, for the end of the sentence on the card.
pub(super) fn place(delivery: &str, sites: &[Site]) -> String {
    if delivery != "secretRef" {
        return "for a command the agent runs".into();
    }
    let mut hosts: Vec<&str> = sites.iter().map(|s| s.host.as_str()).collect();
    hosts.dedup();
    if hosts.is_empty() {
        "on a page in the browser".into()
    } else {
        format!("on {}", hosts.join(", "))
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

    #[test]
    fn env_names() {
        assert_eq!(
            env_name("OP_GitHub (work)_API token"),
            "OP_GITHUB_WORK_API_TOKEN"
        );
        assert_eq!(env_name("__"), "OP_SECRET");
    }
}
