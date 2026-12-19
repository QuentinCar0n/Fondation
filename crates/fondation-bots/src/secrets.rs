//! The vault of bot secrets (vendor API keys, channel tokens), shared by P2 and P3.
//!
//! One trait for every implementation: P2's `VaultSecretSource` and P3's `HubVault` both sit on
//! `device_connectors`. Values never go in a log, an error or a `Debug` output.

/// Named secrets of the daemon's vault.
pub trait SecretVault: Send + Sync {
    /// The secret's value, `Ok(None)` when no secret has this name.
    fn get(&self, name: &str) -> Result<Option<String>, String>;
    /// Creates or replaces a secret.
    fn put(&self, name: &str, value: &str, description: &str) -> Result<(), String>;
    /// Removes a secret (no error when it is missing).
    fn delete(&self, name: &str) -> Result<(), String>;
}
