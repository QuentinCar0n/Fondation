//! A saved widget (`CustomWidgetModel.swift`), as the daemon sends it.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use super::bindings::{double, text, truthy};
use crate::logic::viewer::json_number;

type Object = Map<String, Value>;

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub(super) struct Resolved {
    pub data: Object,
    pub errors: Object,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub(super) struct Widget {
    pub id: String,
    pub name: String,
    pub description: String,
    pub template: Option<String>,
    pub thread_id: Option<String>,
    pub refresh_minutes: i64,
    pub style: Object,
    pub state: Object,
    /// What the buttons changed, over `state`.
    pub live_state: Object,
    pub sources: Object,
    pub actions: Object,
    pub layouts: Object,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    pub resolved: Resolved,
}

impl Default for Widget {
    fn default() -> Self {
        Widget {
            id: String::new(),
            name: "Widget".into(),
            description: String::new(),
            template: None,
            thread_id: None,
            refresh_minutes: 30,
            style: Object::new(),
            state: Object::new(),
            live_state: Object::new(),
            sources: Object::new(),
            actions: Object::new(),
            layouts: Object::new(),
            created_at_ms: 0,
            updated_at_ms: 0,
            resolved: Resolved::default(),
        }
    }
}

/// An entry of the gallery.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct Template {
    pub id: String,
    pub name: String,
    pub description: String,
    pub prompt: String,
    pub widget: Widget,
}

/// The three sizes of the spec.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetFamily {
    Small,
    Medium,
    Large,
}

impl WidgetFamily {
    pub(super) fn wire(self) -> &'static str {
        match self {
            Self::Small => "small",
            Self::Medium => "medium",
            Self::Large => "large",
        }
    }
}

/// 2 and 2.0 are the same.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(a), Value::Number(b)) => a.as_f64() == b.as_f64(),
        _ => a == b,
    }
}

impl Widget {
    pub fn effective_state(&self) -> Object {
        let mut s = self.state.clone();
        s.extend(self.live_state.clone());
        s
    }

    /// The layout of a size, else of the closest one that has one.
    pub fn layout(&self, family: WidgetFamily) -> Option<&Value> {
        let order = match family {
            WidgetFamily::Small => ["small", "medium", "large"],
            WidgetFamily::Medium => ["medium", "large", "small"],
            WidgetFamily::Large => ["large", "medium", "small"],
        };
        order.into_iter().find_map(|f| self.layouts.get(f))
    }

    /// One line per source that failed.
    pub fn error_summary(&self) -> Option<String> {
        let mut lines: Vec<_> = self
            .resolved
            .errors
            .iter()
            .map(|(k, v)| format!("{k}: {}", text(v)))
            .collect();
        lines.sort_unstable();
        (!lines.is_empty()).then(|| lines.join("\n"))
    }

    /// The change of a button, at once, as `resolve::apply_action` of the daemon does it.
    /// `false`: the button acts on the machine only, or opens an address.
    pub fn apply(&mut self, action: &str) -> bool {
        match self.next_state(action) {
            Some(mut next) => {
                next.retain(|k, v| !self.state.get(k).is_some_and(|old| same(old, v)));
                self.live_state = next;
                true
            }
            None => false,
        }
    }

    fn next_state(&self, action: &str) -> Option<Object> {
        let action = self.actions.get(action)?;
        let words = |key: &str| action.get(key)?.as_str();
        let number = |key: &str| double(action.get(key)?);
        let mut s = self.effective_state();
        let current = |s: &Object, key: &str| s.get(key).and_then(double).unwrap_or(0.0);
        match words("kind")? {
            "set" => {
                let value = action.get("value").cloned().unwrap_or_default();
                s.insert(words("key")?.into(), value);
            }
            "toggle" => {
                let key = words("key")?;
                let on = s.get(key).is_some_and(truthy);
                s.insert(key.into(), (!on).into());
            }
            "increment" => {
                let key = words("key")?;
                let mut next = current(&s, key) + number("by").unwrap_or(1.0);
                next = number("min").map_or(next, |low| next.max(low));
                next = number("max").map_or(next, |high| next.min(high));
                s.insert(key.into(), json_number(next));
            }
            "page" => {
                let key = format!("page.{}", words("list")?);
                let next = current(&s, &key) + number("by").unwrap_or(1.0);
                s.insert(key, json_number(next.max(0.0)));
            }
            "reset" => s = self.state.clone(),
            _ => return None,
        }
        Some(s)
    }
}
