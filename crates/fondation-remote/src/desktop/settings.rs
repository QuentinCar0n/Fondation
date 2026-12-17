//! `<data>/desktop.json`: the remote desktop master switch, the ask on the Mac option and the
//! paired devices allowed to control the Mac through Fondation Connect (spec section 4).
//! Missing or unreadable means the defaults: off, ask each time, no device. Written atomically
//! (temporary file in the same folder, then rename), mode 0600.

use std::io::{self, Write};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// File, in the daemon data directory, that holds the remote desktop settings.
pub const SETTINGS_FILE: &str = "desktop.json";

/// Most devices kept in the allowed list.
pub const MAX_DEVICES: usize = 32;

/// A paired device (Fondation Connect id and name) allowed to control the Mac.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AllowedDevice {
    pub id: String,
    pub name: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub enabled: bool,
    pub ask_each_time: bool,
    /// Devices allowed through the Connect tunnel (`desktop:control`, per device, none by
    /// default). Local and API token viewers do not need to be listed.
    pub devices: Vec<AllowedDevice>,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            enabled: false,
            ask_each_time: true,
            devices: Vec::new(),
        }
    }
}

/// Body of `PUT /api/desktop/settings`: only the fields present change. `allow_device` adds a
/// device (or renames it), `revoke_device` removes one by id.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct SettingsPatch {
    pub enabled: Option<bool>,
    pub ask_each_time: Option<bool>,
    pub allow_device: Option<AllowedDevice>,
    pub revoke_device: Option<String>,
}

impl Settings {
    pub fn apply(&self, patch: SettingsPatch) -> Settings {
        let mut devices = self.devices.clone();
        if let Some(id) = &patch.revoke_device {
            devices.retain(|d| &d.id != id);
        }
        if let Some(d) = patch.allow_device.filter(|d| !d.id.trim().is_empty()) {
            let d = AllowedDevice {
                id: d.id.trim().to_string(),
                name: super::protocol::device_name(Some(&d.name)),
            };
            if let Some(x) = devices.iter_mut().find(|x| x.id == d.id) {
                x.name = d.name;
            } else if devices.len() < MAX_DEVICES {
                devices.push(d);
            }
        }
        Settings {
            enabled: patch.enabled.unwrap_or(self.enabled),
            ask_each_time: patch.ask_each_time.unwrap_or(self.ask_each_time),
            devices,
        }
    }

    pub fn allows(&self, device_id: &str) -> bool {
        self.devices.iter().any(|d| d.id == device_id)
    }
}

fn path(dir: &Path) -> PathBuf {
    dir.join(SETTINGS_FILE)
}

pub fn load(dir: &Path) -> Settings {
    let p = path(dir);
    match std::fs::read(&p) {
        Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|e| {
            tracing::warn!(error = %e, "desktop_settings_unreadable");
            Settings::default()
        }),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Settings::default(),
        Err(e) => {
            tracing::warn!(error = %e, "desktop_settings_unreadable");
            Settings::default()
        }
    }
}

pub fn save(dir: &Path, s: &Settings) -> io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    std::fs::create_dir_all(dir)?;
    let tmp = dir.join(format!(".{SETTINGS_FILE}.{}.tmp", std::process::id()));
    let body = serde_json::to_vec_pretty(s).map_err(io::Error::other)?;
    let result = (|| {
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)?;
        f.write_all(&body)?;
        f.sync_all()?;
        std::fs::rename(&tmp, path(dir))
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}
