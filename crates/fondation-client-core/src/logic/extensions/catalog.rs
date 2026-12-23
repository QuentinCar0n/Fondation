//! The extensions a machine lists (`ExtensionAPI.swift`, `ExtensionCatalog.swift`). Every field
//! has the default the machine would use: an older or a newer one is still read.

use std::sync::{Arc, Mutex, MutexGuard};

use serde_json::{Map, Value, json};

use super::{AUTOMATIONS_EXTENSION, JUMPSPACE_EXTENSION};
use crate::logic::plan::{CallPlan, segment};
use crate::logic::swift::{self, str_of};
use crate::request::RequestMethod;

type Object = Map<String, Value>;

/// What an extension may do on the machine.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ExtensionPermissions {
    pub screen_capture: bool,
    pub input_injection: bool,
    /// `lan`, `relay`, others.
    pub network: Vec<String>,
    /// Folders it reads or writes.
    pub filesystem: Vec<String>,
    pub processes: bool,
    /// It gives tools to the agents.
    pub agent_tools: bool,
}

impl ExtensionPermissions {
    /// Only the machine itself may turn such an extension on.
    pub(super) fn touches_screen_or_input(&self) -> bool {
        self.screen_capture || self.input_injection
    }
}

/// A piece of the apps an extension brings, as its manifest lists it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ExtensionPiece {
    pub id: String,
    pub title: String,
    pub placement: Option<String>,
    pub platforms: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ExtensionPieces {
    pub surfaces: Vec<ExtensionPiece>,
    pub launchers: Vec<ExtensionPiece>,
    pub settings: Vec<ExtensionPiece>,
    pub notices: Vec<ExtensionPiece>,
    pub main_pages: Vec<ExtensionPiece>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ExtensionInfo {
    pub id: String,
    pub name: String,
    pub version: String,
    pub summary: String,
    /// `builtin`, `declarative` or `web`.
    pub tier: String,
    pub builtin: bool,
    pub removable: bool,
    pub enabled: bool,
    /// Whether this device may flip `enabled`.
    pub can_toggle: bool,
    /// `allowed`, `forced_on`, `forced_off`.
    pub policy: String,
    /// `running`, `stopped`, `tripped`.
    pub state: String,
    pub permissions: ExtensionPermissions,
    pub contributes: ExtensionPieces,
}

fn flag(o: &Object, key: &str, default: bool) -> bool {
    o.get(key).and_then(Value::as_bool).unwrap_or(default)
}

fn strings(o: &Object, key: &str) -> Vec<String> {
    let list = o.get(key).cloned().unwrap_or_default();
    serde_json::from_value(list).unwrap_or_default()
}

/// The pieces of a kind; none of them when one cannot be read.
fn pieces(o: &Object, key: &str) -> Vec<ExtensionPiece> {
    let read = |v: &Value| {
        let o = v.as_object()?;
        let id = str_of(o, "id")?;
        Some(ExtensionPiece {
            id: id.into(),
            title: str_of(o, "title").unwrap_or(id).into(),
            placement: str_of(o, "placement").map(Into::into),
            platforms: strings(o, "platforms"),
        })
    };
    let list = o.get(key).and_then(Value::as_array);
    let list = list.and_then(|l| l.iter().map(read).collect());
    list.unwrap_or_default()
}

impl ExtensionInfo {
    fn read(v: &Value) -> Option<Self> {
        let o = v.as_object()?;
        let id = str_of(o, "id")?;
        let text = |key: &str, default: &str| str_of(o, key).unwrap_or(default).to_string();
        let empty = Object::new();
        let object = |key: &str| o.get(key).and_then(Value::as_object).unwrap_or(&empty);
        let (may, brings) = (object("permissions"), object("contributes"));
        Some(Self {
            id: id.into(),
            name: text("name", id),
            version: text("version", ""),
            summary: text("summary", ""),
            tier: text("tier", "builtin"),
            builtin: flag(o, "builtin", false),
            removable: flag(o, "removable", false),
            enabled: flag(o, "enabled", true),
            can_toggle: flag(o, "can_toggle", false),
            policy: text("policy", "allowed"),
            state: text("state", "running"),
            permissions: ExtensionPermissions {
                screen_capture: flag(may, "screen_capture", false),
                input_injection: flag(may, "input_injection", false),
                network: strings(may, "network"),
                filesystem: strings(may, "filesystem"),
                processes: flag(may, "processes", false),
                agent_tools: flag(may, "agent_tools", false),
            },
            contributes: ExtensionPieces {
                surfaces: pieces(brings, "surface"),
                launchers: pieces(brings, "launcher"),
                settings: pieces(brings, "settings"),
                notices: pieces(brings, "notice"),
                main_pages: pieces(brings, "main_page"),
            },
        })
    }
}

/// Why an extension was not turned on or off.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ExtensionToggleRefusal {
    /// It sees the screen or types: its switch stays on the machine.
    MacOnly,
    /// The organization decides.
    Policy,
    /// The machine has no such extension.
    Unknown,
    Other {
        text: String,
    },
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct ExtensionsView {
    pub extensions: Vec<ExtensionInfo>,
    /// Settings > Extensions shows: the machine lists its extensions.
    pub has_page: bool,
    pub loaded: bool,
    pub error: Option<String>,
}

#[derive(Default)]
struct Catalog {
    epoch: u64,
    view: ExtensionsView,
    /// The machine has no `/api/extensions`.
    legacy: bool,
}

/// Read it at each connection, and on each event `extension_event` says so. It is not polled.
#[derive(Default, uniffi::Object)]
pub struct ExtensionCatalog {
    inner: Mutex<Catalog>,
}

/// What an older machine has as plain features: present, and on.
fn assumed(id: &str) -> bool {
    id == JUMPSPACE_EXTENSION || id == AUTOMATIONS_EXTENSION
}

impl ExtensionCatalog {
    fn lock(&self) -> MutexGuard<'_, Catalog> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    pub(super) fn name(&self, id: &str) -> String {
        let c = self.lock();
        let known = c.view.extensions.iter().find(|e| e.id == id);
        known.map_or(id, |e| &e.name).into()
    }

    pub(super) fn enabled(&self, id: &str) -> bool {
        let c = self.lock();
        let listed = c.view.extensions.iter().find(|e| e.id == id);
        listed.map_or_else(|| assumed(id), |e| e.enabled)
    }
}

/// Whether the pieces of an extension show; `catalog` none: before anything is known.
pub(super) fn is_shown(catalog: Option<&ExtensionCatalog>, id: &str) -> bool {
    catalog.map_or_else(|| assumed(id), |c| c.enabled(id))
}

#[uniffi::export]
impl ExtensionCatalog {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn view(&self) -> ExtensionsView {
        self.lock().view.clone()
    }

    pub fn info(&self, id: String) -> Option<ExtensionInfo> {
        let c = self.lock();
        c.view.extensions.iter().find(|e| e.id == id).cloned()
    }

    /// Whether the apps show what this extension brings.
    pub fn is_enabled(&self, id: String) -> bool {
        self.enabled(&id)
    }

    /// The extensions that are on, for `desktop_settings_pages`.
    pub fn enabled_ids(&self) -> Vec<String> {
        let c = self.lock();
        let listed = c.view.extensions.iter();
        let mut ids: Vec<String> = listed.filter(|e| e.enabled).map(|e| e.id.clone()).collect();
        for id in [JUMPSPACE_EXTENSION, AUTOMATIONS_EXTENSION] {
            if c.view.extensions.iter().all(|e| e.id != id) {
                ids.push(id.into());
            }
        }
        ids
    }

    /// Another machine: everything is forgotten.
    pub fn reset(&self) {
        let mut c = self.lock();
        *c = Catalog {
            epoch: c.epoch + 1,
            ..Default::default()
        };
    }

    /// Read before `extensions_plan` is sent, and given back with its answer: the answer of a
    /// machine that was left is dropped.
    pub fn epoch(&self) -> u64 {
        self.lock().epoch
    }

    pub fn listed(&self, epoch: u64, status: u16, body: String) {
        let mut c = self.lock();
        if c.epoch != epoch {
            return;
        }
        c.view.error = match status {
            200 => {
                let o = swift::json_object(&body);
                let list = o.as_ref().and_then(|o| o.get("extensions")?.as_array());
                let list: Option<Vec<_>> =
                    list.and_then(|l| l.iter().map(ExtensionInfo::read).collect());
                match list {
                    None => Some("Unreadable extension list.".into()),
                    Some(extensions) => {
                        c.legacy = false;
                        c.view.extensions = extensions;
                        c.view.loaded = true;
                        None
                    }
                }
            }
            404 => {
                c.legacy = true;
                c.view.extensions.clear();
                c.view.loaded = true;
                None
            }
            0 => Some("The daemon is not reachable.".into()),
            _ => Some(format!("Request failed ({status}).")),
        };
        c.view.has_page = c.view.loaded && !c.legacy;
    }

    /// The answer of `extension_toggle_plan`; none when it is done.
    pub fn toggled(
        &self,
        epoch: u64,
        id: String,
        on: bool,
        status: u16,
        body: String,
    ) -> Option<ExtensionToggleRefusal> {
        match status {
            200 => {}
            403 => return Some(ExtensionToggleRefusal::MacOnly),
            409 => return Some(ExtensionToggleRefusal::Policy),
            404 => return Some(ExtensionToggleRefusal::Unknown),
            _ => {
                let text = match swift::trim(&body) {
                    "" => format!("Request failed ({status})."),
                    text => text.into(),
                };
                return Some(ExtensionToggleRefusal::Other { text });
            }
        }
        let v: Value = serde_json::from_str(&body).unwrap_or_default();
        let entry = ExtensionInfo::read(&v).or_else(|| ExtensionInfo::read(&v["extension"]));
        let mut c = self.lock();
        if c.epoch != epoch {
            return None;
        }
        let list = &mut c.view.extensions;
        match (list.iter_mut().find(|e| e.id == id), entry) {
            (Some(old), Some(new)) => *old = new,
            (Some(old), None) => old.enabled = on,
            (None, Some(new)) => list.push(new),
            (None, None) => {}
        }
        None
    }
}

#[uniffi::export]
pub fn extensions_plan() -> CallPlan {
    CallPlan::get("/api/extensions")
}

#[uniffi::export]
pub fn extension_toggle_plan(id: String, on: bool) -> CallPlan {
    let route = format!("/api/extensions/{}", segment(&id));
    CallPlan::new(RequestMethod::Put, route).body(json!({ "enabled": on }))
}
