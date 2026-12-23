//! One typed registry of every stored key: type, default, where it lives, how far it reaches and
//! who may read and write it. The key names and the value formats are those of the Swift apps,
//! since one machine is used from several devices.

use serde_json::Value;

use super::registry_apps::APPS;
use super::registry_shared::SHARED;
use crate::logic::swift;

/// A value of the settings registry.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum SettingValue {
    Bool {
        value: bool,
    },
    Int {
        value: i64,
    },
    Double {
        value: f64,
    },
    Text {
        value: String,
    },
    /// JSON text (arrays and objects).
    Json {
        value: String,
    },
}

impl SettingValue {
    pub fn text(value: impl Into<String>) -> Self {
        SettingValue::Text {
            value: value.into(),
        }
    }

    pub fn bool(value: bool) -> Self {
        SettingValue::Bool { value }
    }

    /// The JSON the value is stored as. `None`: JSON text that does not parse.
    pub fn to_json(&self) -> Option<Value> {
        Some(match self {
            SettingValue::Bool { value } => Value::Bool(*value),
            SettingValue::Int { value } => Value::from(*value),
            SettingValue::Double { value } => Value::from(*value),
            SettingValue::Text { value } => Value::from(value.as_str()),
            SettingValue::Json { value } => serde_json::from_str(value).ok()?,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SettingType {
    Bool,
    Int,
    Double,
    Text,
    Json,
}

/// Where a key lives.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SettingStorage {
    /// On this device, in the core's data folder (`DeviceState`); UserDefaults on Apple.
    Preferences,
    /// Shared with the home screen widgets (the app group on Apple).
    SharedWidgets,
    /// The platform's secure store. Never read or written through `DeviceState`.
    SecureStore,
    /// The machine, `/api/kv/{key}`.
    DaemonKv,
    /// A field of the machine's `/api/settings`.
    DaemonSettings,
    /// The machine's vault, written by its own routes and never read back.
    DaemonVault,
    /// A file or cache folder of the app, or a value of its build.
    File,
    /// A development switch (environment variable or launch argument).
    Environment,
}

/// How far a value reaches.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SettingScope {
    Device,
    /// Shared by every device linked to one machine.
    Machine,
    Account,
    Thread,
    Project,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SettingPlatform {
    Both,
    /// Keys of the iPhone app: Android.
    Mobile,
    /// Keys of the Mac app: Windows.
    Desktop,
}

/// Who may read or write a key.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SettingAccess {
    /// The app itself, on this device.
    App,
    /// A link with full access to the machine. A link with fewer scopes gets 403: show "no
    /// permission", not the default.
    FullAccess,
    /// The API token of the machine (the app beside its daemon) or the Connect tunnel.
    ApiToken,
    /// Only the daemon.
    Daemon,
}

/// One key of the registry.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SettingSpec {
    /// Line of the parity table (`KEY-144`), or `APP-*` for a key of an app target.
    pub id: String,
    pub key: String,
    /// The key is a prefix: an id follows it (`fondation.linkedPRs.<thread>`).
    pub is_prefix: bool,
    pub value_type: SettingType,
    /// Known values of a choice, in display order; empty for a free value.
    pub choices: Vec<String>,
    /// The effective value when nothing (or, for a closed choice, nothing known) is stored.
    pub default_value: Option<SettingValue>,
    pub storage: SettingStorage,
    pub scope: SettingScope,
    pub platform: SettingPlatform,
    pub read: SettingAccess,
    pub write: SettingAccess,
    pub meaning: String,
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum Kind {
    Bool,
    Int,
    Double,
    Text,
    Json,
    /// Closed choice: an unknown stored value reads as the default.
    Choice(&'static [&'static str]),
    /// Listed values, but another one is kept as it is.
    Open(&'static [&'static str]),
}

#[derive(Debug, Clone, Copy)]
pub(crate) enum Fallback {
    Absent,
    Bool(bool),
    Int(i64),
    Double(f64),
    Text(&'static str),
    Json(&'static str),
}

pub(crate) struct Entry {
    id: &'static str,
    /// Ends with `*` for a prefix.
    key: &'static str,
    kind: Kind,
    default: Fallback,
    storage: SettingStorage,
    scope: SettingScope,
    platform: SettingPlatform,
    meaning: &'static str,
}

#[allow(clippy::too_many_arguments)]
pub(super) const fn e(
    id: &'static str,
    key: &'static str,
    kind: Kind,
    default: Fallback,
    storage: SettingStorage,
    scope: SettingScope,
    platform: SettingPlatform,
    meaning: &'static str,
) -> Entry {
    Entry {
        id,
        key,
        kind,
        default,
        storage,
        scope,
        platform,
        meaning,
    }
}

/// Bots settings the apps edit through `/api/kv` with the API token.
const TOKEN_KV_KEYS: [&str; 4] = [
    "bots.never_capture",
    "bots.stop_hotkey",
    "bots.journal_retention_days",
    "usage.model_prices",
];

/// Who may read and write a `/api/kv` key: the rules of the daemon (`bots_glue.rs`).
pub fn kv_access(key: &str) -> (SettingAccess, SettingAccess) {
    use SettingAccess::{ApiToken, Daemon, FullAccess};
    if key.starts_with("device_connectors.") {
        return (ApiToken, Daemon);
    }
    if key.starts_with("import.source.") || key.starts_with("import.t3.") {
        return (FullAccess, Daemon);
    }
    if TOKEN_KV_KEYS.contains(&key) {
        return (FullAccess, ApiToken);
    }
    if let Some(rest) = key.strip_prefix("bots.") {
        let channel = rest
            .split('.')
            .any(|s| matches!(s, "channels" | "telegram" | "imessage"));
        return (if channel { ApiToken } else { FullAccess }, Daemon);
    }
    (FullAccess, FullAccess)
}

impl Entry {
    fn matches(&self, key: &str) -> bool {
        match self.key.strip_suffix('*') {
            Some(p) => key.len() > p.len() && key.starts_with(p),
            None => self.key == key,
        }
    }

    fn access(&self) -> (SettingAccess, SettingAccess) {
        match self.storage {
            SettingStorage::DaemonKv => kv_access(self.key),
            SettingStorage::DaemonSettings => {
                (SettingAccess::FullAccess, SettingAccess::FullAccess)
            }
            SettingStorage::DaemonVault => (SettingAccess::Daemon, SettingAccess::FullAccess),
            _ => (SettingAccess::App, SettingAccess::App),
        }
    }

    pub(crate) fn storage(&self) -> SettingStorage {
        self.storage
    }

    pub(crate) fn default_value(&self) -> Option<SettingValue> {
        Some(match self.default {
            Fallback::Absent => return None,
            Fallback::Bool(value) => SettingValue::Bool { value },
            Fallback::Int(value) => SettingValue::Int { value },
            Fallback::Double(value) => SettingValue::Double { value },
            Fallback::Text(v) => SettingValue::text(v),
            Fallback::Json(v) => SettingValue::Json { value: v.into() },
        })
    }

    /// The stored JSON as this key's type, with the conversions of UserDefaults. `None`: another
    /// type, or a value a closed choice does not know.
    pub(crate) fn read(&self, raw: &Value) -> Option<SettingValue> {
        Some(match self.kind {
            Kind::Bool => SettingValue::Bool {
                value: swift::as_bool(raw)?,
            },
            Kind::Int => SettingValue::Int {
                value: swift::as_int(raw)?,
            },
            Kind::Double => SettingValue::Double {
                value: raw.as_f64()?,
            },
            Kind::Text | Kind::Open(_) => SettingValue::text(raw.as_str()?),
            Kind::Choice(known) => {
                let v = raw.as_str()?;
                if !known.contains(&v) {
                    return None;
                }
                SettingValue::text(v)
            }
            Kind::Json => SettingValue::Json {
                value: raw.to_string(),
            },
        })
    }

    /// Whether `value` may be stored under this key.
    pub(crate) fn accepts(&self, value: &SettingValue) -> bool {
        value.to_json().is_some_and(|v| self.read(&v).is_some())
    }

    fn spec(&self) -> SettingSpec {
        let (read, write) = self.access();
        SettingSpec {
            id: self.id.into(),
            key: self.key.trim_end_matches('*').into(),
            is_prefix: self.key.ends_with('*'),
            value_type: match self.kind {
                Kind::Bool => SettingType::Bool,
                Kind::Int => SettingType::Int,
                Kind::Double => SettingType::Double,
                Kind::Json => SettingType::Json,
                Kind::Text | Kind::Choice(_) | Kind::Open(_) => SettingType::Text,
            },
            choices: match self.kind {
                Kind::Choice(c) | Kind::Open(c) => c.iter().map(|s| s.to_string()).collect(),
                _ => Vec::new(),
            },
            default_value: self.default_value(),
            storage: self.storage,
            scope: self.scope,
            platform: self.platform,
            read,
            write,
            meaning: self.meaning.into(),
        }
    }
}

/// The entry of a key; an exact key wins over a prefix.
pub(crate) fn find(key: &str) -> Option<&'static Entry> {
    let all = || SHARED.iter().chain(APPS);
    all()
        .find(|e| e.key == key)
        .or_else(|| all().find(|e| e.matches(key)))
}

/// Every key the apps know, the shared ones first.
#[uniffi::export]
pub fn settings_registry() -> Vec<SettingSpec> {
    SHARED.iter().chain(APPS).map(Entry::spec).collect()
}

/// The line of one key (an exact key, or one under a prefix). `None`: not a key of the apps.
#[uniffi::export]
pub fn setting_spec(key: String) -> Option<SettingSpec> {
    find(&key).map(Entry::spec)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn keys_are_unique_and_defaults_fit_their_type() {
        let mut seen = HashSet::new();
        for entry in SHARED.iter().chain(APPS) {
            assert!(seen.insert(entry.key), "{} twice", entry.key);
            assert!(!entry.key.contains(['<', ' ']), "{}", entry.key);
            if let Some(d) = entry.default_value() {
                assert!(entry.accepts(&d), "{} refuses its default", entry.key);
            }
        }
        assert_eq!(SHARED.len(), 187);
    }

    /// `MobilePreferencesTests.keysAreUniqueAndScoped`
    #[test]
    fn mobile_keys_are_scoped() {
        for entry in SHARED
            .iter()
            .filter(|e| e.key.starts_with("fondation.mobile."))
        {
            assert_eq!(entry.platform, SettingPlatform::Mobile, "{}", entry.key);
        }
    }

    #[test]
    fn a_key_under_a_prefix_is_found_and_an_exact_one_wins() {
        assert_eq!(
            setting_spec("fondation.linkedPRs.t1".into()).unwrap().id,
            "KEY-060"
        );
        assert!(setting_spec("fondation.linkedPRs.".into()).is_none());
        assert_eq!(
            setting_spec("pref.sc.offer.github".into())
                .unwrap()
                .default_value,
            Some(SettingValue::bool(true))
        );
        assert_eq!(
            setting_spec("pref.sc.offer.gitlab".into())
                .unwrap()
                .default_value,
            Some(SettingValue::bool(false))
        );
        assert!(setting_spec("nope".into()).is_none());
    }

    #[test]
    fn kv_rights_follow_the_daemon() {
        use SettingAccess::*;
        assert_eq!(kv_access("settings.appTheme"), (FullAccess, FullAccess));
        assert_eq!(kv_access("bots.stop_hotkey"), (FullAccess, ApiToken));
        assert_eq!(kv_access("bots.stopped"), (FullAccess, Daemon));
        assert_eq!(kv_access("bots.b1.channels.stats"), (ApiToken, Daemon));
        assert_eq!(kv_access("import.source.clientPrefs"), (FullAccess, Daemon));
        assert_eq!(kv_access("device_connectors.vault"), (ApiToken, Daemon));
    }

    #[test]
    fn unknown_choices_read_as_the_default_but_open_lists_keep_them() {
        let colors = find("pref.diff.colors").unwrap();
        assert!(colors.read(&"bogus".into()).is_none());
        let writing = find("pref.sc.commitWriting").unwrap();
        assert_eq!(
            writing.read(&"mine".into()),
            Some(SettingValue::text("mine"))
        );
    }
}
