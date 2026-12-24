//! The variables of an instance, the value `provider-env.<instance>` of the machine
//! (`SettingsProviders.swift`, `ProviderEnvVarRow.swift`). A secret goes to the store of the
//! machine and never comes back: `stored` says it is there, and its mask sent back keeps it.

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ProviderSecret {
    /// The account it is read from (Settings > Secrets).
    pub provider: String,
    /// `op://Vault/Item/field`.
    pub reference: String,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct ProviderVariable {
    #[serde(default = "new_id")]
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub value: String,
    /// Read from a store of secrets when the agent starts, in place of `value`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secret: Option<ProviderSecret>,
    /// The machine keeps the value in the line, and gives it back.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plain: Option<bool>,
    /// The machine has the value apart.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stored: Option<bool>,
}

/// The value may be a key: it never goes to a log.
impl std::fmt::Debug for ProviderVariable {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ProviderVariable")
            .field("name", &self.name)
            .field("value_bytes", &self.value.len())
            .field("plain", &self.plain)
            .field("stored", &self.stored)
            .finish()
    }
}

fn new_id() -> String {
    uuid::Uuid::new_v4().to_string()
}

/// Name of the value of the machine.
#[uniffi::export]
pub fn provider_env_key(instance_id: &str) -> String {
    format!("provider-env.{instance_id}")
}

/// Nothing when the value is absent or cannot be read.
#[uniffi::export]
pub fn provider_variables(json: Option<String>) -> Vec<ProviderVariable> {
    let json = json.unwrap_or_default();
    serde_json::from_str(&json).unwrap_or_default()
}

fn plain_names(names: &str) -> BTreeSet<&str> {
    names.split(',').filter(|n| !n.is_empty()).collect()
}

/// The names shown as plain text on this device (`pref.provider.plainVars.<instance>`), after one
/// changed.
#[uniffi::export]
pub fn provider_plain_names(names: &str, name: &str, plain: bool) -> String {
    let mut all = plain_names(names);
    if plain && !name.is_empty() {
        all.insert(name);
    } else {
        all.remove(name);
    }
    all.into_iter().collect::<Vec<_>>().join(",")
}

#[uniffi::export]
pub fn provider_is_plain(names: &str, name: &str) -> bool {
    !name.is_empty() && plain_names(names).contains(name)
}

/// The value to write: the lines with a name; those of `names` are plain text.
#[uniffi::export]
pub fn provider_variables_json(variables: Vec<ProviderVariable>, names: &str) -> String {
    let names = plain_names(names);
    let mut kept: Vec<_> = variables
        .into_iter()
        .filter(|v| !v.name.is_empty())
        .collect();
    for v in &mut kept {
        if v.plain != Some(true) {
            v.plain = names.contains(v.name.as_str()).then_some(true);
        }
    }
    serde_json::to_string(&kept).unwrap_or_default()
}

/// A folder of the page (`CODEX_HOME`) as a variable in plain text; empty removes it. A value the
/// machine keeps apart is not removed by an empty field, which shows it hidden.
#[uniffi::export]
pub fn provider_with_folder(
    mut variables: Vec<ProviderVariable>,
    name: &str,
    folder: &str,
) -> Vec<ProviderVariable> {
    let stored = variables
        .iter()
        .any(|v| v.name == name && v.stored == Some(true));
    if folder.is_empty() && stored {
        return variables;
    }
    variables.retain(|v| v.name != name);
    if !folder.is_empty() {
        variables.push(ProviderVariable {
            id: new_id(),
            name: name.into(),
            value: folder.into(),
            secret: None,
            plain: Some(true),
            stored: None,
        });
    }
    variables
}
