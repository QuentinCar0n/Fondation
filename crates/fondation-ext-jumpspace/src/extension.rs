//! Jumpspace as a bundled extension (tier A, in process).
//!
//! The extension host mounts the desktop routes at `/api/desktop` (legacy) and
//! `/ext/dev.fondation.jumpspace`. Two switches stay separate:
//! - the extension switch (this file, on by default): the feature is present;
//! - `desktop.json` `enabled` (the security consent, off unless the Mac is linked to Connect,
//!   only the Mac app may turn it on). Enabling the extension never turns remote control on.
//!
//! While disabled, the routes answer 404 `extension_disabled`, except `GET /api/desktop/status`,
//! which answers the stub of [`Extension::legacy_status_stub`] so an older iPhone app hides its
//! Jumpspace button instead of showing an error. Disabling ends every session and stops
//! opening the helper for the desktop; the helper process itself keeps running, because bot
//! computer use (`/mcp/computer/{thread_id}`) talks to it too.

use std::sync::{Arc, OnceLock};

use axum::Router;
use fondation_ext_api::{Extension, HostHandle, Manifest};
use fondation_runtime::HostServicesExt;
use serde_json::{Value, json};

use crate::hub::{Desktop, DeviceListAge};
use crate::{relative_routes, shared_desktop};

pub const ID: &str = "dev.fondation.jumpspace";
pub const MANIFEST_TOML: &str = include_str!("../manifest.toml");

/// The parsed manifest. It ships in the binary, so a parse error is a build bug.
pub fn manifest() -> Manifest {
    Manifest::parse(MANIFEST_TOML).expect("jumpspace manifest.toml is valid")
}

pub struct JumpspaceExtension {
    manifest: Manifest,
    /// The hub the routes serve, set by `router` (or given by tests with a fake helper).
    desk: OnceLock<Arc<Desktop>>,
}

impl JumpspaceExtension {
    /// The extension over this data directory's shared hub (built when mounted).
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            manifest: manifest(),
            desk: OnceLock::new(),
        })
    }

    /// The extension over a given hub (tests: a fake helper and short delays).
    pub fn with_desktop(desk: Arc<Desktop>) -> Arc<Self> {
        let ext = Self::new();
        let _ = ext.desk.set(desk);
        ext
    }

    fn desktop(&self, host: &HostHandle) -> Arc<Desktop> {
        Arc::clone(self.desk.get_or_init(|| {
            // Read Connect at each check: the relay may register after the extension.
            let h = host.clone();
            let age: DeviceListAge = Arc::new(move |now| {
                h.connect_info()
                    .and_then(|info| info.device_list_age_ms(now))
            });
            shared_desktop(&host.host_data_dir(), age)
        }))
    }
}

impl Extension for JumpspaceExtension {
    fn manifest(&self) -> &Manifest {
        &self.manifest
    }

    fn router(&self, host: HostHandle) -> Option<Router> {
        Some(relative_routes(self.desktop(&host)))
    }

    fn legacy_status_stub(&self) -> Option<(String, Value)> {
        let mac_name = self
            .desk
            .get()
            .map(|d| d.mac_name().to_string())
            .unwrap_or_else(fondation_runtime::sys::machine_name);
        Some((
            "/api/desktop/status".into(),
            json!({
                "enabled": false,
                "ask_each_time": true,
                "helper": "disabled",
                "displays": [],
                "sessions": [],
                "devices": [],
                "requests": [],
                "mac_name": mac_name,
            }),
        ))
    }

    fn stop(&self) {
        // The routes already answer 404, so no viewer joins and the helper connection closes
        // after its idle delay. The helper app is never quit.
        if let Some(desk) = self.desk.get() {
            desk.stop_all("extension_disabled");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn manifest_is_bundled_and_on_by_default() {
        let m = manifest();
        assert_eq!(m.id, ID);
        assert!(m.default_enabled);
        assert!(!m.removable);
        assert!(m.permissions.screen_capture);
        assert!(m.permissions.input_injection);
        assert_eq!(m.legacy_routes, vec!["/api/desktop".to_string()]);
    }
}
