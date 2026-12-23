//! Widget spec v1: the declarative JSON a widget is made of, and its validation.
//!
//! A widget is data, never code: a node tree per family (`small`, `medium`, `large`), named data
//! sources the daemon resolves, named actions buttons run, and a small JSON state. The phone only
//! interprets the tree (`CustomWidgetRenderer.swift`); bindings such as `{{data.mail.unread}}` are
//! filled on the phone from `resolved.data` and `state`.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

pub const FAMILIES: [&str; 3] = ["small", "medium", "large"];
pub const NODE_TYPES: [&str; 18] = [
    "vstack", "hstack", "zstack", "spacer", "divider", "text", "symbol", "date", "gauge",
    "progress", "chart", "button", "link", "list", "shape", "ring", "bar", "clock",
];
/// Curated color themes (light and dark variants are drawn by the phone).
pub const THEMES: [&str; 12] = [
    "paper", "midnight", "ocean", "sunset", "forest", "lime", "grape", "sand", "rose", "graphite",
    "sky", "mint",
];
pub const TEXTURES: [&str; 3] = ["grain", "dots", "lines"];
pub const SOURCE_KINDS: [&str; 4] = ["static", "http", "command", "fondation"];
pub const ACTION_KINDS: [&str; 8] = [
    "set",
    "toggle",
    "increment",
    "page",
    "refresh",
    "command",
    "open",
    "reset",
];
pub const NAMED_COLORS: [&str; 29] = [
    "primary",
    "secondary",
    "tertiary",
    "accent",
    "background",
    "secondaryBackground",
    "fill",
    "separator",
    "red",
    "orange",
    "yellow",
    "green",
    "mint",
    "teal",
    "cyan",
    "blue",
    "indigo",
    "purple",
    "pink",
    "brown",
    "gray",
    "white",
    "black",
    "clear",
    "ink",
    "tint",
    "ink2",
    "surface",
    "onTint",
];

pub const MAX_NODES: usize = 160;
pub const MAX_DEPTH: usize = 12;
pub const MAX_SOURCES: usize = 8;
pub const MAX_ACTIONS: usize = 12;
pub const MAX_SPEC_BYTES: usize = 64 * 1024;
pub const MAX_STATE_BYTES: usize = 16 * 1024;
pub const MIN_REFRESH_MINUTES: u32 = 5;
pub const MAX_REFRESH_MINUTES: u32 = 24 * 60;
pub const DEFAULT_REFRESH_MINUTES: u32 = 30;

fn default_refresh() -> u32 {
    DEFAULT_REFRESH_MINUTES
}

/// What the daemon last read for a widget's sources.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Resolved {
    #[serde(default)]
    pub data: Map<String, Value>,
    /// Source name to the error of its last read (the previous value stays in `data`).
    #[serde(default)]
    pub errors: Map<String, Value>,
    #[serde(default)]
    pub updated_at_ms: i64,
}

/// One saved widget.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Widget {
    #[serde(default)]
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub description: String,
    /// Template it came from, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub template: Option<String>,
    /// Thread whose agent made or last changed it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<String>,
    #[serde(default = "default_refresh")]
    pub refresh_minutes: u32,
    /// `{ background, tint, ink }`, each a color.
    #[serde(default)]
    pub style: Map<String, Value>,
    /// Initial state, as authored.
    #[serde(default)]
    pub state: Map<String, Value>,
    /// State changed by taps, over `state` (kept by the daemon, never authored).
    #[serde(default)]
    pub live_state: Map<String, Value>,
    #[serde(default)]
    pub sources: Map<String, Value>,
    #[serde(default)]
    pub actions: Map<String, Value>,
    /// Family name to its root node.
    #[serde(default)]
    pub layouts: Map<String, Value>,
    #[serde(default)]
    pub created_at_ms: i64,
    #[serde(default)]
    pub updated_at_ms: i64,
    #[serde(default)]
    pub resolved: Resolved,
}

impl Widget {
    /// `state` with the taps' changes over it.
    pub fn effective_state(&self) -> Map<String, Value> {
        let mut s = self.state.clone();
        for (k, v) in &self.live_state {
            s.insert(k.clone(), v.clone());
        }
        s
    }

    /// Keeps the taps' changes whose key still starts from the same initial value (an edit that
    /// changes a key's initial value resets it).
    pub fn carry_live_state(&mut self, old: &Widget) {
        self.live_state = old
            .live_state
            .iter()
            .filter(|(k, _)| k.starts_with("page.") || self.state.get(*k) == old.state.get(*k))
            .filter(|(k, _)| k.starts_with("page.") || self.state.contains_key(*k))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
    }

    /// Parses an agent's or app's JSON. Unknown fields are ignored.
    pub fn from_value(v: Value) -> Result<Self, String> {
        serde_json::from_value(v).map_err(|e| format!("widget is not valid JSON for spec v1: {e}"))
    }
}

/// Whether a string is a `{{...}}` binding (checked on the phone, not here).
pub fn is_binding(s: &str) -> bool {
    s.contains("{{") && s.contains("}}")
}

fn valid_key(k: &str) -> bool {
    !k.is_empty()
        && k.len() <= 40
        && k.chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

/// A color: `#RRGGBB`, `#RRGGBBAA`, a named color, or `{ light, dark }`.
pub fn valid_color(v: &Value) -> bool {
    match v {
        Value::String(s) => {
            if let Some(hex) = s.strip_prefix('#') {
                (hex.len() == 6 || hex.len() == 8) && hex.chars().all(|c| c.is_ascii_hexdigit())
            } else {
                NAMED_COLORS.contains(&s.as_str()) || is_binding(s)
            }
        }
        Value::Object(o) => {
            if let Some(stops) = o.get("linear").and_then(Value::as_array) {
                return stops.len() >= 2 && stops.iter().all(valid_color);
            }
            o.get("light").is_some_and(valid_color) && o.get("dark").is_some_and(valid_color)
        }
        _ => false,
    }
}

fn url_ok(s: &str) -> bool {
    is_binding(s)
        || s.starts_with("https://")
        || s.starts_with("http://")
        || s.starts_with("fondation://")
}

struct Walk<'a> {
    family: &'a str,
    actions: &'a Map<String, Value>,
    nodes: usize,
    errors: Vec<String>,
}

impl Walk<'_> {
    fn err(&mut self, path: &str, msg: impl AsRef<str>) {
        if self.errors.len() < 40 {
            self.errors
                .push(format!("layouts.{}{path}: {}", self.family, msg.as_ref()));
        }
    }

    fn node(&mut self, n: &Value, path: &str, depth: usize) {
        self.nodes += 1;
        if depth > MAX_DEPTH {
            self.err(path, format!("nested deeper than {MAX_DEPTH}"));
            return;
        }
        let Some(o) = n.as_object() else {
            self.err(path, "a node must be an object with a \"type\"");
            return;
        };
        let ty = o.get("type").and_then(Value::as_str).unwrap_or("");
        if !NODE_TYPES.contains(&ty) {
            self.err(
                path,
                format!("unknown type \"{ty}\" (one of {})", NODE_TYPES.join(", ")),
            );
            return;
        }
        for key in ["color", "background", "tint"] {
            if let Some(c) = o.get(key)
                && !valid_color(c)
            {
                self.err(path, format!("{key} is not a color"));
            }
        }
        let need = |w: &mut Self, key: &str| {
            if !o.contains_key(key) {
                w.err(path, format!("{ty} needs \"{key}\""));
            }
        };
        match ty {
            "text" => need(self, "text"),
            "symbol" => need(self, "name"),
            "date" => need(self, "date"),
            "gauge" | "progress" | "ring" | "bar" => need(self, "value"),
            "chart" => need(self, "data"),
            "link" => {
                need(self, "url");
                if let Some(u) = o.get("url").and_then(Value::as_str)
                    && !url_ok(u)
                {
                    self.err(path, "link url must be http(s) or fondation://");
                }
            }
            "button" => {
                need(self, "action");
                if let Some(a) = o.get("action").and_then(Value::as_str)
                    && !is_binding(a)
                    && !self.actions.contains_key(a)
                {
                    self.err(path, format!("button action \"{a}\" is not in \"actions\""));
                }
                if !o.contains_key("label") && !o.contains_key("symbol") {
                    self.err(path, "button needs a \"label\" or a \"symbol\"");
                }
            }
            "list" => {
                need(self, "items");
                match o.get("item") {
                    Some(item) => self.node(item, &format!("{path}.item"), depth + 1),
                    None => self.err(path, "list needs an \"item\" node template"),
                }
            }
            _ => {}
        }
        if let Some(children) = o.get("children") {
            match children.as_array() {
                Some(list) => {
                    for (i, c) in list.iter().enumerate() {
                        self.node(c, &format!("{path}.children[{i}]"), depth + 1);
                    }
                }
                None => self.err(path, "children must be an array"),
            }
        }
    }
}

fn validate_source(name: &str, v: &Value, errors: &mut Vec<String>) {
    let kind = v.get("kind").and_then(Value::as_str).unwrap_or("");
    let mut err = |m: String| errors.push(format!("sources.{name}: {m}"));
    match kind {
        "static" => {
            if v.get("value").is_none() {
                err("static needs \"value\"".into());
            }
        }
        "http" => match v.get("url").and_then(Value::as_str) {
            Some(u) if u.starts_with("https://") || u.starts_with("http://") => {}
            _ => err("http needs an http(s) \"url\"".into()),
        },
        "command" => {
            if v.get("command")
                .and_then(Value::as_str)
                .is_none_or(|c| c.trim().is_empty())
            {
                err("command needs \"command\"".into());
            }
        }
        "fondation" => {
            let q = v.get("query").and_then(Value::as_str).unwrap_or("");
            if !["threads", "usage"].contains(&q) {
                err("fondation \"query\" is \"threads\" or \"usage\"".into());
            }
        }
        other => err(format!(
            "unknown kind \"{other}\" (one of {})",
            SOURCE_KINDS.join(", ")
        )),
    }
}

fn validate_action(name: &str, v: &Value, errors: &mut Vec<String>) {
    let kind = v.get("kind").and_then(Value::as_str).unwrap_or("");
    let mut err = |m: String| errors.push(format!("actions.{name}: {m}"));
    let key = v.get("key").and_then(Value::as_str);
    match kind {
        "set" => {
            if key.is_none() || v.get("value").is_none() {
                err("set needs \"key\" and \"value\"".into());
            }
        }
        "toggle" | "increment" => {
            if key.is_none() {
                err(format!("{kind} needs \"key\""));
            }
        }
        "page" => {
            if v.get("list").and_then(Value::as_str).is_none() {
                err("page needs \"list\" (the id of a list node)".into());
            }
        }
        "command" => {
            if v.get("command").and_then(Value::as_str).is_none() {
                err("command needs \"command\"".into());
            }
        }
        "open" => match v.get("url").and_then(Value::as_str) {
            Some(u) if url_ok(u) => {}
            _ => err("open needs a \"url\"".into()),
        },
        "refresh" | "reset" => {}
        other => err(format!(
            "unknown kind \"{other}\" (one of {})",
            ACTION_KINDS.join(", ")
        )),
    }
}

/// Every problem of a widget, for the agent to fix. Empty when it can be saved.
pub fn validate(w: &Widget) -> Vec<String> {
    let mut errors = Vec::new();
    let name = w.name.trim();
    if name.is_empty() || name.chars().count() > 40 {
        errors.push("name: 1 to 40 characters".into());
    }
    if !(MIN_REFRESH_MINUTES..=MAX_REFRESH_MINUTES).contains(&w.refresh_minutes) {
        errors.push(format!(
            "refreshMinutes: {MIN_REFRESH_MINUTES} to {MAX_REFRESH_MINUTES}"
        ));
    }
    for (k, c) in &w.style {
        if k == "theme" {
            if !c.as_str().is_some_and(|t| THEMES.contains(&t)) {
                errors.push(format!("style.theme: one of {}", THEMES.join(", ")));
            }
        } else if k == "texture" {
            if !c.as_str().is_some_and(|t| TEXTURES.contains(&t)) {
                errors.push(format!("style.texture: one of {}", TEXTURES.join(", ")));
            }
        } else if !["background", "tint", "ink"].contains(&k.as_str()) {
            errors.push(format!(
                "style.{k}: only theme, texture, background, tint and ink"
            ));
        } else if !valid_color(c) {
            errors.push(format!("style.{k}: not a color"));
        }
    }
    if w.sources.len() > MAX_SOURCES {
        errors.push(format!("sources: at most {MAX_SOURCES}"));
    }
    for (k, v) in &w.sources {
        if !valid_key(k) {
            errors.push(format!("sources.{k}: name of letters, digits, _ or -"));
        }
        validate_source(k, v, &mut errors);
    }
    if w.actions.len() > MAX_ACTIONS {
        errors.push(format!("actions: at most {MAX_ACTIONS}"));
    }
    for (k, v) in &w.actions {
        if !valid_key(k) {
            errors.push(format!("actions.{k}: name of letters, digits, _ or -"));
        }
        validate_action(k, v, &mut errors);
    }
    if serde_json::to_vec(&w.state).map_or(0, |b| b.len()) > MAX_STATE_BYTES {
        errors.push(format!("state: at most {MAX_STATE_BYTES} bytes"));
    }
    if w.layouts.is_empty() {
        errors.push("layouts: give at least one of small, medium, large".into());
    }
    for (family, root) in &w.layouts {
        if !FAMILIES.contains(&family.as_str()) {
            errors.push(format!(
                "layouts.{family}: family is small, medium or large"
            ));
            continue;
        }
        let mut walk = Walk {
            family,
            actions: &w.actions,
            nodes: 0,
            errors: Vec::new(),
        };
        walk.node(root, "", 0);
        if walk.nodes > MAX_NODES {
            walk.errors.push(format!(
                "layouts.{family}: {} nodes, at most {MAX_NODES}",
                walk.nodes
            ));
        }
        errors.extend(walk.errors);
    }
    let mut copy = w.clone();
    copy.resolved = Resolved::default();
    copy.live_state = Map::new();
    if serde_json::to_vec(&copy).map_or(0, |b| b.len()) > MAX_SPEC_BYTES {
        errors.push(format!("widget: at most {MAX_SPEC_BYTES} bytes of JSON"));
    }
    errors
}

/// The format, as the agent reads it (`widget_spec`).
#[cfg(not(windows))]
pub const SPEC_TEXT: &str = include_str!("spec.md");
/// Windows: the same for a PC, with what a command runs in there.
#[cfg(windows)]
pub static SPEC_TEXT: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
    let text = include_str!("spec.md")
        .replace("`sh -c` on the Mac", "PowerShell on the PC")
        .replace("on the Mac", "on the PC");
    text + WINDOWS_COMMANDS
});
#[cfg(windows)]
const WINDOWS_COMMANDS: &str = concat!(
    "\n## Commands on this server\n\n",
    "This server runs Windows: the command of a source or an action runs in PowerShell, not in `sh`. ",
    "Variables are `$env:NAME`. A non-zero `$LASTEXITCODE` is the exit code even when cmdlets ran after it, ",
    "else a failed last statement gives 1, else 0.\n"
);
