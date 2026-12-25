//! Where the values of the saved secrets live: the login Keychain, or memory in the tests.

use std::collections::HashMap;

use parking_lot::Mutex;

const VAULT_KEYCHAIN_SERVICE: &str = "com.ultra.fondation.vault";
/// Set and not empty: the vault stays in memory, the login Keychain is never touched.
pub(super) const VAULT_MEMORY_ENV: &str = "FONDATION_VAULT_MEMORY";

pub trait VaultBackend: Send + Sync {
    fn set(&self, name: &str, value: &str) -> Result<(), String>;
    fn get(&self, name: &str) -> Result<Option<String>, String>;
    fn delete(&self, name: &str) -> Result<(), String>;
}

/// RAM only: tests and platforms without a Keychain.
#[derive(Default)]
pub struct MemoryVault(Mutex<HashMap<String, String>>);

impl VaultBackend for MemoryVault {
    fn set(&self, name: &str, value: &str) -> Result<(), String> {
        self.0.lock().insert(name.into(), value.into());
        Ok(())
    }
    fn get(&self, name: &str) -> Result<Option<String>, String> {
        Ok(self.0.lock().get(name).cloned())
    }
    fn delete(&self, name: &str) -> Result<(), String> {
        self.0.lock().remove(name);
        Ok(())
    }
}

/// Generic passwords of the daemon in the login Keychain (service `com.ultra.fondation.vault`).
#[cfg(all(target_os = "macos", not(test)))]
pub struct KeychainVault;

#[cfg(all(target_os = "macos", not(test)))]
impl VaultBackend for KeychainVault {
    fn set(&self, name: &str, value: &str) -> Result<(), String> {
        security_framework::passwords::set_generic_password(
            VAULT_KEYCHAIN_SERVICE,
            name,
            value.as_bytes(),
        )
        .map_err(|e| format!("keychain: {}", e.code()))
    }
    fn get(&self, name: &str) -> Result<Option<String>, String> {
        match security_framework::passwords::get_generic_password(VAULT_KEYCHAIN_SERVICE, name) {
            Ok(bytes) => Ok(Some(String::from_utf8_lossy(&bytes).into_owned())),
            // errSecItemNotFound
            Err(e) if e.code() == -25300 => Ok(None),
            Err(e) => Err(format!("keychain: {}", e.code())),
        }
    }
    fn delete(&self, name: &str) -> Result<(), String> {
        match security_framework::passwords::delete_generic_password(VAULT_KEYCHAIN_SERVICE, name) {
            Ok(()) => Ok(()),
            Err(e) if e.code() == -25300 => Ok(()),
            Err(e) => Err(format!("keychain: {}", e.code())),
        }
    }
}

/// The login Keychain on macOS. Never in a unit test, nor when [`VAULT_MEMORY_ENV`] is set.
pub(crate) fn default_vault() -> Box<dyn VaultBackend> {
    #[cfg(all(target_os = "macos", not(test)))]
    if std::env::var_os(VAULT_MEMORY_ENV).is_none_or(|v| v.is_empty()) {
        return Box::new(KeychainVault);
    }
    let _ = (VAULT_KEYCHAIN_SERVICE, VAULT_MEMORY_ENV);
    Box::new(MemoryVault::default())
}
