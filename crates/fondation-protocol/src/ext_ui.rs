//! Declarative UI of out-of-process (tier B) extensions.
//!
//! An extension answers `ui.render` with a `UINode` tree; the apps draw it with native views
//! (`apple/Packages/FondationKit/Sources/FondationKit/Declarative/`). The schema is additive: a
//! node type the app does not know decodes as `Unknown` and renders as a placeholder, every
//! optional field has a default.

use serde::{Deserialize, Serialize};

/// What a button or a form submit asks the extension to do (`action.invoke`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Action {
    pub id: String,
}

/// Direction of a `Stack`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum Axis {
    #[default]
    Vertical,
    Horizontal,
    #[serde(other)]
    Unknown,
}

/// Kind of a form field.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum FieldKind {
    #[default]
    Text,
    Toggle,
    Number,
    #[serde(other)]
    Unknown,
}

/// One field of a `Form`. Its value travels as text in `action.invoke {values}`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FormField {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub kind: FieldKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placeholder: Option<String>,
}

/// One point of a time chart: `t` in Unix milliseconds.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Point {
    pub t: i64,
    pub v: f64,
}

/// One line of a `TimeChart`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Series {
    pub name: String,
    #[serde(default)]
    pub points: Vec<Point>,
}

/// Colour role of a bar, a gauge or a row. The app picks the colour (theme, light or dark).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum Tone {
    #[default]
    Primary,
    Secondary,
    Warning,
    Critical,
    #[serde(other)]
    Unknown,
}

/// One tab of `Tabs`. The app keeps the chosen `id` between two renders.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TabItem {
    pub id: String,
    pub title: String,
    pub child: Box<UINode>,
}

/// One layer of `StackedBars`, from the bottom up. An empty name keeps the layer out of the legend.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct BarSeries {
    pub name: String,
    #[serde(default)]
    pub tone: Tone,
}

/// One row of a `MeterList`: a label, a value ready to show, and a bar when `fraction` is set.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MeterRow {
    pub label: String,
    pub value: String,
    /// 0 to 1.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fraction: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tone: Option<Tone>,
}

/// A node of an extension's declarative UI.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum UINode {
    Text {
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        style: Option<String>,
    },
    List {
        #[serde(default)]
        items: Vec<UINode>,
    },
    Form {
        id: String,
        #[serde(default)]
        fields: Vec<FormField>,
        submit: Action,
    },
    Button {
        title: String,
        action: Action,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        role: Option<String>,
    },
    TimeChart {
        #[serde(default)]
        series: Vec<Series>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        unit: Option<String>,
    },
    Gauge {
        value: f64,
        #[serde(default)]
        min: f64,
        #[serde(default = "one")]
        max: f64,
        #[serde(default)]
        label: String,
        /// `ring`; anything else draws the linear gauge.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        style: Option<String>,
        /// The value ready to show ("42%").
        #[serde(default, skip_serializing_if = "Option::is_none")]
        value_label: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tone: Option<Tone>,
    },
    Tabs {
        #[serde(default)]
        items: Vec<TabItem>,
    },
    /// A titled block; `trailing` is its main value.
    Section {
        title: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        trailing: Option<String>,
        child: Box<UINode>,
    },
    /// Bars side by side, oldest first; each bar has one value per series.
    StackedBars {
        #[serde(default)]
        series: Vec<BarSeries>,
        #[serde(default)]
        bars: Vec<Vec<f64>>,
        /// Top of the scale; missing: the highest bar.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max: Option<f64>,
        /// `max` ready to show ("12 MB/s").
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max_label: Option<String>,
        /// What the bars cover ("Last 60 s").
        #[serde(default, skip_serializing_if = "Option::is_none")]
        period: Option<String>,
        /// What VoiceOver reads instead of the bars.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        summary: Option<String>,
    },
    MeterList {
        #[serde(default)]
        rows: Vec<MeterRow>,
    },
    Table {
        #[serde(default)]
        columns: Vec<String>,
        #[serde(default)]
        rows: Vec<Vec<String>>,
    },
    Image {
        asset_url: String,
        #[serde(default)]
        alt: String,
    },
    VideoStream {
        stream_url: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        codec_hint: Option<String>,
    },
    ApprovalCard {
        request_id: String,
    },
    Stack {
        #[serde(default)]
        axis: Axis,
        #[serde(default)]
        children: Vec<UINode>,
    },
    #[serde(other)]
    Unknown,
}

fn one() -> f64 {
    1.0
}

#[cfg(test)]
pub(crate) fn sample_nodes() -> Vec<UINode> {
    let ping = Action { id: "ping".into() };
    vec![
        UINode::Text {
            text: "hello from echo".into(),
            style: Some("headline".into()),
        },
        UINode::List {
            items: vec![UINode::Text {
                text: "one".into(),
                style: None,
            }],
        },
        UINode::Form {
            id: "settings".into(),
            fields: vec![
                FormField {
                    id: "name".into(),
                    label: "Name".into(),
                    kind: FieldKind::Text,
                    value: Some("echo".into()),
                    placeholder: None,
                },
                FormField {
                    id: "loud".into(),
                    label: "Loud".into(),
                    kind: FieldKind::Toggle,
                    value: Some("true".into()),
                    placeholder: None,
                },
            ],
            submit: Action { id: "save".into() },
        },
        UINode::Button {
            title: "Ping".into(),
            action: ping,
            role: None,
        },
        UINode::TimeChart {
            series: vec![Series {
                name: "cpu".into(),
                points: vec![
                    Point {
                        t: 1_797_469_200_000,
                        v: 0.25,
                    },
                    Point {
                        t: 1_797_469_260_000,
                        v: 0.5,
                    },
                ],
            }],
            unit: Some("%".into()),
        },
        UINode::Gauge {
            value: 0.4,
            min: 0.0,
            max: 1.0,
            label: "Memory".into(),
            style: None,
            value_label: None,
            tone: None,
        },
        UINode::Table {
            columns: vec!["Name".into(), "Value".into()],
            rows: vec![vec!["a".into(), "1".into()]],
        },
        UINode::Image {
            asset_url: "/ext/dev.fondation.echo/assets/logo.png".into(),
            alt: "Logo".into(),
        },
        UINode::VideoStream {
            stream_url: "/ext/dev.fondation.jumpspace/stream".into(),
            codec_hint: Some("h264".into()),
        },
        UINode::ApprovalCard {
            request_id: "req_1".into(),
        },
        UINode::Stack {
            axis: Axis::Horizontal,
            children: vec![UINode::Text {
                text: "left".into(),
                style: None,
            }],
        },
        UINode::Gauge {
            value: 0.9,
            min: 0.0,
            max: 1.0,
            label: "Disk".into(),
            style: Some("ring".into()),
            value_label: Some("90%".into()),
            tone: Some(Tone::Warning),
        },
        UINode::Tabs {
            items: vec![TabItem {
                id: "cpu".into(),
                title: "CPU".into(),
                child: Box::new(UINode::Section {
                    title: "Processor".into(),
                    trailing: Some("12%".into()),
                    child: Box::new(UINode::StackedBars {
                        series: vec![
                            BarSeries {
                                name: "User".into(),
                                tone: Tone::Primary,
                            },
                            BarSeries {
                                name: "System".into(),
                                tone: Tone::Secondary,
                            },
                        ],
                        bars: vec![vec![0.1, 0.05], vec![0.08, 0.04]],
                        max: Some(1.0),
                        max_label: Some("100%".into()),
                        period: Some("Last 60 s".into()),
                        summary: Some("12% now".into()),
                    }),
                }),
            }],
        },
        UINode::MeterList {
            rows: vec![
                MeterRow {
                    label: "Xcode".into(),
                    value: "42%".into(),
                    fraction: Some(0.42),
                    tone: Some(Tone::Critical),
                },
                MeterRow {
                    label: "Uptime".into(),
                    value: "3 days".into(),
                    fraction: None,
                    tone: None,
                },
            ],
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unknown_node_decodes_as_unknown() {
        let n: UINode = serde_json::from_str(r#"{"type":"hologram","depth":3}"#).unwrap();
        assert_eq!(n, UINode::Unknown);
        // Inside a container the rest of the tree survives.
        let n: UINode = serde_json::from_str(
            r#"{"type":"list","items":[{"type":"hologram"},{"type":"text","text":"ok"}]}"#,
        )
        .unwrap();
        assert_eq!(
            n,
            UINode::List {
                items: vec![
                    UINode::Unknown,
                    UINode::Text {
                        text: "ok".into(),
                        style: None
                    }
                ]
            }
        );
    }

    #[test]
    fn unknown_axis_and_field_kind_decode() {
        let n: UINode =
            serde_json::from_str(r#"{"type":"stack","axis":"depth","children":[]}"#).unwrap();
        assert_eq!(
            n,
            UINode::Stack {
                axis: Axis::Unknown,
                children: vec![]
            }
        );
        let f: FormField =
            serde_json::from_str(r#"{"id":"c","label":"Color","kind":"color"}"#).unwrap();
        assert_eq!(f.kind, FieldKind::Unknown);
    }

    #[test]
    fn every_variant_round_trips() {
        for node in sample_nodes() {
            let json = serde_json::to_string(&node).unwrap();
            let back: UINode = serde_json::from_str(&json).unwrap();
            assert_eq!(back, node, "{json}");
        }
    }

    #[test]
    fn wire_names_are_snake_case() {
        let v = serde_json::to_value(UINode::TimeChart {
            series: vec![],
            unit: None,
        })
        .unwrap();
        assert_eq!(v["type"], "time_chart");
        let v = serde_json::to_value(UINode::VideoStream {
            stream_url: "u".into(),
            codec_hint: None,
        })
        .unwrap();
        assert_eq!(v["type"], "video_stream");
        assert!(v.get("codec_hint").is_none());
        let v = serde_json::to_value(UINode::ApprovalCard {
            request_id: "r".into(),
        })
        .unwrap();
        assert_eq!(v["type"], "approval_card");
    }

    #[test]
    fn gauge_defaults() {
        let n: UINode = serde_json::from_str(r#"{"type":"gauge","value":0.5}"#).unwrap();
        assert_eq!(
            n,
            UINode::Gauge {
                value: 0.5,
                min: 0.0,
                max: 1.0,
                label: String::new(),
                style: None,
                value_label: None,
                tone: None,
            }
        );
    }

    #[test]
    fn unknown_tone_decodes() {
        let r: MeterRow =
            serde_json::from_str(r#"{"label":"a","value":"1","tone":"sparkling"}"#).unwrap();
        assert_eq!(r.tone, Some(Tone::Unknown));
        let b: BarSeries = serde_json::from_str(r#"{"name":"User"}"#).unwrap();
        assert_eq!(b.tone, Tone::Primary);
    }

    /// Writes the fixture the Swift renderer tests decode (`FONDATION_WRITE_FIXTURES=1`), and
    /// otherwise checks it is up to date.
    #[test]
    fn shared_fixture_matches_the_schema() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(
            "../../apple/Packages/FondationKit/Tests/FondationKitTests/Fixtures/ui_nodes.json",
        );
        let mut nodes = sample_nodes();
        // An unknown node the Swift side must also decode as unknown.
        let mut json: Vec<serde_json::Value> = nodes
            .drain(..)
            .map(|n| serde_json::to_value(n).unwrap())
            .collect();
        json.push(serde_json::json!({"type": "hologram", "depth": 3}));
        let text = serde_json::to_string_pretty(&json).unwrap() + "\n";
        if std::env::var("FONDATION_WRITE_FIXTURES").as_deref() == Ok("1") {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, &text).unwrap();
        } else if let Ok(existing) = std::fs::read_to_string(&path) {
            // Compared as JSON values: key order depends on serde_json's `preserve_order` feature,
            // which the workspace may or may not turn on.
            let existing: serde_json::Value = serde_json::from_str(&existing).unwrap();
            assert_eq!(
                existing,
                serde_json::Value::Array(json),
                "run with FONDATION_WRITE_FIXTURES=1 to refresh {}",
                path.display()
            );
        }
    }
}
