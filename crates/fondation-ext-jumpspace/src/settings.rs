//! `<data>/desktop.json`: the remote desktop master switch, the ask on the Mac option and the
//! paired devices allowed to control the Mac through Fondation Connect (spec section 4).
//! Missing or unreadable means the defaults: ask each time, no device, and off unless the Mac
//! is linked to Fondation Connect (a file without `enabled` follows the link; turning it off
//! on the Mac is written and wins). Written atomically (temporary file in the same folder, then
//! rename), mode 0600.

use std::io;
#[cfg(unix)]
use std::io::Write;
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
    /// `ios`, `ipados`, `macos`... as Fondation Connect reports it (empty when unknown).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub platform: String,
    /// Each session still waits for an answer on the Mac. "Always allow" stores `false`;
    /// devices allowed before that choice existed keep asking (the default).
    #[serde(default = "yes")]
    pub ask: bool,
    /// When the device was allowed (unix ms, 0 when unknown).
    #[serde(default)]
    pub added_ms: u64,
    /// Start of its last session (unix ms, 0 when never).
    #[serde(default)]
    pub last_ms: u64,
}

fn yes() -> bool {
    true
}

impl AllowedDevice {
    /// A device that asks each time, added now.
    pub fn new(id: impl Into<String>, name: impl Into<String>) -> Self {
        AllowedDevice {
            id: id.into(),
            name: name.into(),
            platform: String::new(),
            ask: true,
            added_ms: 0,
            last_ms: 0,
        }
    }
}

/// `{"id", "ask"}`: turns "Ask every time" on or off for one allowed device.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct DeviceAsk {
    pub id: String,
    pub ask: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub enabled: bool,
    /// Viewers that do not come through Fondation Connect (this Mac, the network with the API
    /// token) wait for an answer on the Mac. Connect devices follow their own `ask`.
    pub ask_each_time: bool,
    /// Devices allowed through the Connect tunnel (`desktop:control`, per device, none by
    /// default). A device that shows a proof of presence (presence.rs) is added with `ask`
    /// off. Local and API token viewers do not need to be listed.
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
/// device (or renames it and takes its `ask`), `revoke_device` removes one by id, `device_ask`
/// changes the `ask` of an allowed device.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct SettingsPatch {
    pub enabled: Option<bool>,
    pub ask_each_time: Option<bool>,
    pub allow_device: Option<AllowedDevice>,
    pub revoke_device: Option<String>,
    pub device_ask: Option<DeviceAsk>,
}

impl Settings {
    pub fn apply(&self, patch: SettingsPatch) -> Settings {
        let mut devices = self.devices.clone();
        if let Some(id) = &patch.revoke_device {
            devices.retain(|d| &d.id != id);
        }
        if let Some(d) = patch.allow_device.filter(|d| !d.id.trim().is_empty()) {
            let name = super::protocol::device_name(Some(&d.name));
            let platform: String = d.platform.trim().chars().take(32).collect();
            if let Some(x) = devices.iter_mut().find(|x| x.id == d.id.trim()) {
                x.name = name;
                x.ask = d.ask;
                if !platform.is_empty() {
                    x.platform = platform;
                }
            } else if devices.len() < MAX_DEVICES {
                devices.push(AllowedDevice {
                    id: d.id.trim().to_string(),
                    name,
                    platform,
                    ask: d.ask,
                    added_ms: if d.added_ms > 0 { d.added_ms } else { now_ms() },
                    last_ms: d.last_ms,
                });
            }
        }
        if let Some(a) = &patch.device_ask
            && let Some(x) = devices.iter_mut().find(|x| x.id == a.id)
        {
            x.ask = a.ask;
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

    pub fn device(&self, device_id: &str) -> Option<&AllowedDevice> {
        self.devices.iter().find(|d| d.id == device_id)
    }
}

pub(super) fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn path(dir: &Path) -> PathBuf {
    dir.join(SETTINGS_FILE)
}

/// The settings alone (tests; the hub also needs [`load_with_flag`]'s flag).
#[cfg(test)]
pub fn load(dir: &Path) -> Settings {
    load_with_flag(dir).0
}

/// The settings, and whether the file says `enabled`. When it does not, `enabled` is
/// [`linked`]: on once the Mac is linked to Fondation Connect.
pub fn load_with_flag(dir: &Path) -> (Settings, bool) {
    let p = path(dir);
    let parsed = match std::fs::read(&p) {
        Ok(bytes) => serde_json::from_slice::<serde_json::Value>(&bytes)
            .and_then(|v| Ok((v.get("enabled").is_some(), serde_json::from_value(v)?))),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok((false, Settings::default())),
        Err(e) => Err(serde_json::Error::io(e)),
    };
    let (set, mut s) = parsed.unwrap_or_else(|e| {
        tracing::warn!(error = %e, "desktop_settings_unreadable");
        (false, Settings::default())
    });
    if !set {
        s.enabled = linked(dir);
    }
    (s, set)
}

/// The Mac is linked to Fondation Connect (`<data>/cloud.json`, `status: "linked"`).
pub fn linked(dir: &Path) -> bool {
    std::fs::read(dir.join("cloud.json"))
        .ok()
        .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok())
        .is_some_and(|v| v["status"] == "linked")
}

#[cfg(windows)]
pub fn save(dir: &Path, s: &Settings) -> io::Result<()> {
    std::fs::create_dir_all(dir)?;
    let body = serde_json::to_vec_pretty(s).map_err(io::Error::other)?;
    fondation_platform::secret_file::write_private(&path(dir), &body)
}

#[cfg(unix)]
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
