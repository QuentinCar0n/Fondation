//! Automations as a bundled extension (tier A, in process).
//!
//! The daemon builds the automations runtime with its own seams (agent, issues, GitHub) and
//! hands the routes here; the extension host mounts them at `/api/automations` and
//! `/ext/dev.fondation.automations`. While the extension is disabled the routes answer 404
//! `extension_disabled` and the daemon's scheduler hooks skip automations.

use std::sync::Arc;

use axum::Router;
use fondation_ext_api::{Extension, HostHandle, Manifest};

pub const ID: &str = "dev.fondation.automations";
pub const MANIFEST_TOML: &str = include_str!("../manifest.toml");

/// The parsed manifest. It ships in the binary, so a parse error is a build bug.
pub fn manifest() -> Manifest {
    Manifest::parse(MANIFEST_TOML).expect("automations manifest.toml is valid")
}

pub struct AutomationsExtension {
    manifest: Manifest,
    routes: Router,
}

impl AutomationsExtension {
    /// `routes`: [`crate::automations_routes`], relative to the mount point.
    pub fn new(routes: Router) -> Arc<Self> {
        Arc::new(Self {
            manifest: manifest(),
            routes,
        })
    }
}

impl Extension for AutomationsExtension {
    fn manifest(&self) -> &Manifest {
        &self.manifest
    }

    fn router(&self, _host: HostHandle) -> Option<Router> {
        Some(self.routes.clone())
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
        assert!(!m.permissions.sensitive());
        assert_eq!(m.legacy_routes, vec!["/api/automations".to_string()]);
        assert_eq!(m.contributes.main_page[0].id, "automations");
    }
}
