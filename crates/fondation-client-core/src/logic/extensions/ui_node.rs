//! The interface an extension describes as data (`UINode.swift`, `DeclarativeSurface.swift`):
//! the mirror of `fondation-protocol/src/ext_ui.rs`. A node this version does not know, or cannot
//! read, is `Unknown`: a small placeholder, and the rest of the tree stays.

use crate::logic::machine_words::words;
use std::collections::HashMap;

use serde_json::{Map, Value, json};

use super::contributions::UiPlatform;
use crate::logic::plan::{CallPlan, is_ok, segment};
use crate::logic::swift::{self, as_int, str_of};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum UiFieldKind {
    Text,
    Toggle,
    Number,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UiField {
    pub id: String,
    pub label: String,
    pub kind: UiFieldKind,
    pub value: Option<String>,
    pub placeholder: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct UiPoint {
    /// Unix milliseconds.
    pub at_ms: i64,
    pub value: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct UiSeries {
    pub name: String,
    pub points: Vec<UiPoint>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum UiNode {
    Text {
        text: String,
        style: Option<String>,
    },
    Items {
        items: Vec<UiNode>,
    },
    /// `submit`: the action of its button, sent with the value of every field.
    Form {
        id: String,
        fields: Vec<UiField>,
        submit: String,
    },
    Button {
        title: String,
        action: String,
        role: Option<String>,
    },
    TimeChart {
        series: Vec<UiSeries>,
        unit: Option<String>,
    },
    Gauge {
        value: f64,
        min: f64,
        max: f64,
        label: String,
    },
    Table {
        columns: Vec<String>,
        rows: Vec<Vec<String>>,
    },
    Image {
        asset_url: String,
        alt: String,
    },
    /// "Video unavailable" where the app has no player for it.
    VideoStream {
        stream_url: String,
        codec_hint: Option<String>,
    },
    ApprovalCard {
        request_id: String,
    },
    /// Vertical, except when it says horizontal.
    Stack {
        horizontal: bool,
        children: Vec<UiNode>,
    },
    Unknown,
}

fn text(o: &Map<String, Value>, key: &str) -> Option<String> {
    str_of(o, key).map(Into::into)
}

/// Every element, or none of them.
fn all<T>(o: &Map<String, Value>, key: &str, read: impl Fn(&Value) -> Option<T>) -> Vec<T> {
    let list = o.get(key).and_then(Value::as_array);
    let list = list.and_then(|l| l.iter().map(read).collect());
    list.unwrap_or_default()
}

fn string(v: &Value) -> Option<String> {
    v.as_str().map(Into::into)
}

fn field(v: &Value) -> Option<UiField> {
    let o = v.as_object()?;
    let id = text(o, "id")?;
    Some(UiField {
        label: text(o, "label").unwrap_or_else(|| id.clone()),
        id,
        kind: match o.get("kind").filter(|k| !k.is_null()) {
            None => UiFieldKind::Text,
            Some(k) => match k.as_str() {
                Some("text") => UiFieldKind::Text,
                Some("toggle") => UiFieldKind::Toggle,
                Some("number") => UiFieldKind::Number,
                _ => UiFieldKind::Unknown,
            },
        },
        value: text(o, "value"),
        placeholder: text(o, "placeholder"),
    })
}

fn series(v: &Value) -> Option<UiSeries> {
    let o = v.as_object()?;
    let point = |p: &Value| {
        Some(UiPoint {
            at_ms: p.get("t").filter(|t| t.is_number()).and_then(as_int)?,
            value: p.get("v")?.as_f64()?,
        })
    };
    Some(UiSeries {
        name: text(o, "name").unwrap_or_default(),
        points: all(o, "points", point),
    })
}

/// A nested node deeper than this is a placeholder: a page of an extension cannot exhaust the
/// stack of the app that draws it.
const DEPTH: usize = 32;

fn node(v: &Value, depth: usize) -> UiNode {
    read(v, depth).unwrap_or(UiNode::Unknown)
}

fn read(v: &Value, depth: usize) -> Option<UiNode> {
    let o = v.as_object().filter(|_| depth < DEPTH)?;
    let nodes = |key: &str| -> Vec<UiNode> {
        let list = o.get(key).and_then(Value::as_array);
        list.into_iter()
            .flatten()
            .map(|v| node(v, depth + 1))
            .collect()
    };
    let action = |key: &str| o.get(key)?.get("id")?.as_str().map(String::from);
    let number = |key: &str| o.get(key).and_then(Value::as_f64);
    Some(match str_of(o, "type")? {
        "text" => UiNode::Text {
            text: text(o, "text")?,
            style: text(o, "style"),
        },
        "list" => UiNode::Items {
            items: nodes("items"),
        },
        "form" => UiNode::Form {
            id: text(o, "id")?,
            submit: action("submit")?,
            fields: all(o, "fields", field),
        },
        "button" => UiNode::Button {
            title: text(o, "title")?,
            action: action("action")?,
            role: text(o, "role"),
        },
        "time_chart" => UiNode::TimeChart {
            series: all(o, "series", series),
            unit: text(o, "unit"),
        },
        "gauge" => UiNode::Gauge {
            value: number("value")?,
            min: number("min").unwrap_or(0.0),
            max: number("max").unwrap_or(1.0),
            label: text(o, "label").unwrap_or_default(),
        },
        "table" => UiNode::Table {
            columns: all(o, "columns", string),
            rows: all(o, "rows", |r| r.as_array()?.iter().map(string).collect()),
        },
        "image" => UiNode::Image {
            asset_url: text(o, "asset_url")?,
            alt: text(o, "alt").unwrap_or_default(),
        },
        "video_stream" => UiNode::VideoStream {
            stream_url: text(o, "stream_url")?,
            codec_hint: text(o, "codec_hint"),
        },
        "approval_card" => UiNode::ApprovalCard {
            request_id: text(o, "request_id")?,
        },
        "stack" => UiNode::Stack {
            horizontal: str_of(o, "axis") == Some("horizontal"),
            children: nodes("children"),
        },
        _ => return None,
    })
}

#[uniffi::export]
pub fn ui_node(json: String) -> UiNode {
    let v: Value = serde_json::from_str(&json).unwrap_or_default();
    node(&v, 0)
}

/// The values a form starts with, by field.
#[uniffi::export]
pub fn ui_form_values(fields: Vec<UiField>) -> HashMap<String, String> {
    let value = |f: UiField| {
        let empty = if f.kind == UiFieldKind::Toggle {
            "false"
        } else {
            ""
        };
        (f.id, f.value.unwrap_or_else(|| empty.into()))
    };
    fields.into_iter().map(value).collect()
}

// ---- A panel drawn from it ----

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum ExtensionPanel {
    Ready {
        node: UiNode,
    },
    /// With the button "Try again".
    Failed {
        text: String,
    },
}

fn failed(status: u16) -> ExtensionPanel {
    ExtensionPanel::Failed {
        text: match status {
            0 => words("The Mac is not reachable."),
            404 => "This extension is turned off.".into(),
            _ => format!("The extension did not answer ({status})."),
        },
    }
}

#[uniffi::export]
pub fn extension_panel_plan(
    extension_id: String,
    contribution_id: String,
    platform: UiPlatform,
) -> CallPlan {
    let (extension, contribution) = (segment(&extension_id), segment(&contribution_id));
    CallPlan::get(format!("/ext/{extension}/ui/{contribution}"))
        .query("platform", platform.wire())
        .seconds(10)
}

#[uniffi::export]
pub fn extension_panel(status: u16, body: String) -> ExtensionPanel {
    if status == 200 {
        ExtensionPanel::Ready {
            node: ui_node(body),
        }
    } else {
        failed(status)
    }
}

/// An action of a button or of a form. The panel is disabled while it runs.
#[uniffi::export]
pub fn extension_action_plan(
    extension_id: String,
    contribution_id: String,
    action: String,
    values: HashMap<String, String>,
) -> CallPlan {
    let route = format!(
        "/ext/{}/actions/{}",
        segment(&extension_id),
        segment(&action)
    );
    let body = json!({ "values": values, "contribution_id": contribution_id });
    CallPlan::post(route, body).seconds(10)
}

/// What the panel becomes; none: load it again (`extension_panel_plan`).
#[uniffi::export]
pub fn extension_action_answer(status: u16, body: String) -> Option<ExtensionPanel> {
    if !is_ok(status) {
        return Some(failed(status));
    }
    let o = swift::json_object(&body)?;
    let ui = o.get("ui").filter(|ui| ui.is_object())?;
    Some(ExtensionPanel::Ready { node: node(ui, 0) })
}
