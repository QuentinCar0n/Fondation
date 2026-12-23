//! Extension manifest (`manifest.toml`), audit section 6.3.
//!
//! A manifest is read from disk or compiled in (`include_str!`); it is not a wire type, so an
//! unknown tier or a bad id is an error, not an `Unknown` value. What clients see is the
//! `/api/extensions` entry built from it.

use semver::{Version, VersionReq};
use serde::{Deserialize, Serialize};
use thiserror::Error;

/// How an extension runs and draws its UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Tier {
    /// Compiled into the daemon and the apps (tier A).
    Builtin,
    /// Out of process, UI as declarative nodes the apps draw natively (tier B).
    Declarative,
    /// Out of process, UI in a web view (later phases).
    Web,
}

impl Tier {
    pub fn as_str(self) -> &'static str {
        match self {
            Tier::Builtin => "builtin",
            Tier::Declarative => "declarative",
            Tier::Web => "web",
        }
    }
}

/// What an extension may do. Shown to the user in Settings > Extensions.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Permissions {
    pub screen_capture: bool,
    pub input_injection: bool,
    /// `lan`, `relay`, or host names.
    pub network: Vec<String>,
    /// Paths, read or write.
    pub filesystem: Vec<String>,
    pub processes: bool,
    pub agent_tools: bool,
}

impl Permissions {
    /// Screen or input permissions: only the Mac (or a caller with the API token, not through
    /// the Connect tunnel) may turn such an extension on.
    pub fn sensitive(&self) -> bool {
        self.screen_capture || self.input_injection
    }
}

/// Limits of an out-of-process extension.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Resources {
    pub max_memory_mb: u32,
    pub max_cpu_percent: u32,
    pub idle_shutdown_s: u32,
}

impl Default for Resources {
    fn default() -> Self {
        Self {
            max_memory_mb: 300,
            max_cpu_percent: 150,
            idle_shutdown_s: 120,
        }
    }
}

/// The daemon side of an extension: a command and when to start it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DaemonPart {
    pub command: String,
    /// `on_ui_open:<contribution>`, `on_capability:<name>`, `on_start`.
    #[serde(default)]
    pub activation: Vec<String>,
}

/// One UI contribution (a panel surface, a settings page, a launcher...).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Contribution {
    pub id: String,
    pub title: String,
    /// `macos`, `ios`, `ipados`. Empty means every platform.
    #[serde(default)]
    pub platforms: Vec<String>,
    /// Where a launcher sits (`chatsHeader`, `chatsList`, `computersRow`, `macMenuBar`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placement: Option<String>,
    /// Icon name from the list the apps know (`gauge`); an unknown name draws the generic icon.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    /// Seconds between two renders while the surface is visible. Missing: rendered once.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refresh_s: Option<u32>,
}

/// Every contribution of an extension, by kind.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Contributions {
    pub surface: Vec<Contribution>,
    pub settings: Vec<Contribution>,
    pub main_page: Vec<Contribution>,
    pub launcher: Vec<Contribution>,
    pub notice: Vec<Contribution>,
}

/// A parsed `manifest.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Manifest {
    /// Reverse DNS (`dev.fondation.jumpspace`).
    pub id: String,
    pub name: String,
    pub version: Version,
    pub summary: String,
    pub publisher: String,
    /// Core versions this extension runs on (`>=0.1`).
    pub min_core: VersionReq,
    pub tier: Tier,
    /// On when the user never chose (no `core/ext/{id}/enabled` key).
    #[serde(default)]
    pub default_enabled: bool,
    /// Can be uninstalled. Bundled extensions are not (no uninstall in phases 1 to 5).
    #[serde(default = "yes")]
    pub removable: bool,
    /// Older route prefixes the extension also answers (`/api/desktop`). Builtin only.
    #[serde(default)]
    pub legacy_routes: Vec<String>,
    #[serde(default)]
    pub permissions: Permissions,
    #[serde(default)]
    pub resources: Resources,
    #[serde(default)]
    pub daemon: Option<DaemonPart>,
    #[serde(default)]
    pub contributes: Contributions,
}

fn yes() -> bool {
    true
}

#[derive(Debug, Error, PartialEq, Eq)]
pub enum ManifestError {
    #[error("manifest is not valid TOML or misses a field: {0}")]
    Parse(String),
    #[error("extension id {0:?} is not reverse DNS (like dev.fondation.name)")]
    BadId(String),
    #[error("legacy_routes are allowed for builtin extensions only")]
    LegacyRoutesNotAllowed,
    #[error("legacy route {0:?} must start with /api/")]
    BadLegacyRoute(String),
}

/// `dev.fondation.name`: three or more dot-separated parts of lowercase letters, digits and
/// dashes, each starting with a letter.
fn reverse_dns(id: &str) -> bool {
    let parts: Vec<&str> = id.split('.').collect();
    parts.len() >= 3
        && parts.iter().all(|p| {
            p.chars().next().is_some_and(|c| c.is_ascii_lowercase())
                && p.chars()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
        })
}

impl Manifest {
    pub fn parse(toml: &str) -> Result<Manifest, ManifestError> {
        let m: Manifest = toml::from_str(toml).map_err(|e| ManifestError::Parse(e.to_string()))?;
        if !reverse_dns(&m.id) {
            return Err(ManifestError::BadId(m.id));
        }
        if !m.legacy_routes.is_empty() && m.tier != Tier::Builtin {
            return Err(ManifestError::LegacyRoutesNotAllowed);
        }
        if let Some(r) = m.legacy_routes.iter().find(|r| !r.starts_with("/api/")) {
            return Err(ManifestError::BadLegacyRoute(r.clone()));
        }
        Ok(m)
    }

    /// Whether this extension runs on core version `core`.
    pub fn supports_core(&self, core: &Version) -> bool {
        self.min_core.matches(core)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const JUMPSPACE: &str = include_str!("../tests/fixtures/jumpspace.toml");
    const ECHO: &str = include_str!("../tests/fixtures/echo.toml");
    const BAD_TIER: &str = include_str!("../tests/fixtures/bad_tier.toml");

    #[test]
    fn parses_jumpspace_manifest() {
        let m = Manifest::parse(JUMPSPACE).unwrap();
        assert_eq!(m.id, "dev.fondation.jumpspace");
        assert_eq!(m.tier, Tier::Builtin);
        assert!(m.permissions.screen_capture && m.permissions.input_injection);
        assert!(m.permissions.sensitive());
        assert!(m.default_enabled);
        assert!(!m.removable);
        assert_eq!(m.legacy_routes, ["/api/desktop"]);
        let s = &m.contributes.surface[0];
        assert_eq!(s.id, "remote-desktop");
        assert_eq!(s.platforms, ["ios", "ipados"]);
        assert_eq!(m.contributes.launcher.len(), 2);
        assert_eq!(
            m.contributes.launcher[0].placement.as_deref(),
            Some("chatsHeader")
        );
        assert!(m.supports_core(&Version::new(0, 1, 0)));
    }

    #[test]
    fn defaults_for_missing_fields() {
        let m = Manifest::parse(ECHO).unwrap();
        assert_eq!(m.tier, Tier::Declarative);
        assert!(!m.default_enabled, "default_enabled defaults to false");
        assert!(m.removable, "removable defaults to true");
        assert!(m.legacy_routes.is_empty());
        assert_eq!(m.resources.max_memory_mb, 50);
        assert_eq!(m.resources.max_cpu_percent, 150);
        assert!(!m.permissions.sensitive());
    }

    #[test]
    fn contribution_icon_and_refresh_are_optional() {
        let s = &Manifest::parse(ECHO).unwrap().contributes.surface[0];
        assert_eq!((s.icon.as_deref(), s.refresh_s), (None, None));
        assert!(serde_json::to_value(s).unwrap().get("refresh_s").is_none());
        let live = format!("{ECHO}icon = \"gauge\"\nrefresh_s = 2\n");
        let s = &Manifest::parse(&live).unwrap().contributes.surface[0];
        assert_eq!((s.icon.as_deref(), s.refresh_s), (Some("gauge"), Some(2)));
    }

    #[test]
    fn rejects_unknown_tier() {
        assert!(matches!(
            Manifest::parse(BAD_TIER),
            Err(ManifestError::Parse(_))
        ));
    }

    #[test]
    fn legacy_routes_only_for_builtin() {
        let bad = ECHO.replace(
            "tier = \"declarative\"",
            "tier = \"declarative\"\nlegacy_routes = [\"/api/echo\"]",
        );
        assert_eq!(
            Manifest::parse(&bad),
            Err(ManifestError::LegacyRoutesNotAllowed)
        );
    }

    #[test]
    fn id_must_be_reverse_dns() {
        let bad = ECHO.replace("dev.fondation.echo", "jumpspace");
        assert_eq!(
            Manifest::parse(&bad),
            Err(ManifestError::BadId("jumpspace".into()))
        );
        let upper = ECHO.replace("dev.fondation.echo", "dev.Fondation.echo");
        assert!(matches!(
            Manifest::parse(&upper),
            Err(ManifestError::BadId(_))
        ));
    }
}
