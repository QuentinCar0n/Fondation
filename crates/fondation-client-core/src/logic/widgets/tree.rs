//! A widget as nodes ready to draw (`CustomWidgetRenderer.swift`): bindings filled, hidden nodes
//! gone, colors, rows and pages chosen. Sizes are points; the system or the card adds 16 around.

use serde_json::{Map, Value};

use super::bindings::{Context, date_ms, double, text, truthy};
use super::look::{Look, WidgetColor, WidgetFill, WidgetPlace, WidgetTexture, place};
use super::model::{Widget, WidgetFamily};
use crate::logic::clock::LocalClock;

/// The daemon refuses more than 160 nodes and 12 levels; lists repeat their node.
const MAX_NODES: usize = 2_000;
const MAX_DEPTH: usize = 24;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetSide {
    Leading,
    Center,
    Trailing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetRowAlign {
    Top,
    Center,
    Bottom,
    FirstBaseline,
    LastBaseline,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetRendering {
    /// One color: the one of the text.
    Plain,
    Multicolor,
    Hierarchical,
    Palette,
}

/// How a date is written, in the language of the user.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetDateStyle {
    /// "10:42 AM".
    Time,
    /// "Dec 23, 2026".
    Date,
    /// "Wednesday".
    Weekday,
    /// "Wed, Dec 23".
    DayMonth,
    /// "10 AM".
    Hour,
    /// "2 hr, 5 min": it runs.
    Relative,
    /// "2:05:10": it runs.
    Timer,
    /// "+2 hours": it runs.
    Offset,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetShape {
    Rectangle,
    /// With `corner_radius`.
    Rounded,
    Capsule,
    Circle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetButtonStyle {
    /// The label alone.
    Plain,
    /// A capsule of the tint at 18 %, the label in the tint.
    Bordered,
    /// A capsule of the tint, the label in `on_tint`.
    Prominent,
    /// A circle of the surface.
    Circle,
}

/// What a tap does.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetTap {
    /// `CustomWidgets::run`.
    Action { name: String },
    /// A page, or a screen of the app.
    Open { url: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetChartKind {
    /// Capsules of 62 % of their slot.
    Bar,
    /// Smooth.
    Line,
    /// A line over its color, from 50 % at the top to 2 %.
    Area,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct WidgetChartPoint {
    /// Place in the data, from 0.
    pub index: u32,
    pub label: String,
    pub value: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct WidgetChart {
    pub kind: WidgetChartKind,
    pub points: Vec<WidgetChartPoint>,
    pub color: WidgetColor,
    /// The dashed lines: the goal at 70 %, the mark at 35 %.
    pub rule: WidgetColor,
    pub line_width: f64,
    pub axes: bool,
    /// `index` of the only bar in full color; the others at 32 %.
    pub highlight: Option<i32>,
    /// Place in `points` of the marked one. Not for bars.
    pub mark: Option<u32>,
    pub goal: Option<f64>,
    pub y_min: f64,
    pub y_max: f64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum WidgetNodeKind {
    /// `spacing` none: the usual one.
    Column {
        align: WidgetSide,
        spacing: Option<f64>,
    },
    Row {
        align: WidgetRowAlign,
        spacing: Option<f64>,
    },
    Layers {
        align: WidgetPlace,
    },
    /// Takes the room left.
    Spacer {
        min_length: f64,
    },
    /// 1 pt high.
    Divider {
        color: WidgetColor,
    },
    Text {
        text: String,
    },
    /// An SF Symbol.
    Symbol {
        name: String,
        rendering: WidgetRendering,
        /// Three colors with `Palette`, else none.
        palette: Vec<WidgetColor>,
    },
    Date {
        at_ms: i64,
        style: WidgetDateStyle,
        /// "Asia/Tokyo"; none, or one the system does not know: the zone of the device.
        time_zone: Option<String>,
    },
    /// A bar with its label under it.
    LinearGauge {
        fraction: f64,
        label: String,
        color: WidgetColor,
    },
    /// A capsule. A part above 0 is as wide as `height` at least.
    Bar {
        fraction: f64,
        height: f64,
        color: WidgetColor,
        track: WidgetColor,
    },
    /// From the top, clockwise, round ends, inside its frame; the children in the middle, one
    /// above the other.
    Ring {
        fraction: f64,
        line_width: f64,
        color: WidgetColor,
        track: WidgetColor,
        /// A square of this side before the size of the node.
        side: Option<f64>,
    },
    /// `widget_clock_face` with the time of the zone.
    Clock {
        at_ms: i64,
        time_zone: Option<String>,
        ink: WidgetColor,
        tint: WidgetColor,
        surface: WidgetColor,
    },
    Chart {
        chart: WidgetChart,
    },
    Shape {
        shape: WidgetShape,
        corner_radius: f64,
        fill: WidgetColor,
    },
    /// 15 semibold and 16 on each side but for `Plain`; 6 between the symbol and the label.
    Button {
        label: Option<String>,
        symbol: Option<String>,
        style: WidgetButtonStyle,
        tint: WidgetColor,
        on_tint: WidgetColor,
        surface: WidgetColor,
        tap: WidgetTap,
        spoken: String,
        /// The label takes the whole width.
        wide: bool,
    },
    /// A column that opens `url`; none: a column.
    Link {
        url: Option<String>,
        align: WidgetSide,
        spacing: f64,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetWeight {
    UltraLight,
    Thin,
    Light,
    Regular,
    Medium,
    Semibold,
    Bold,
    Heavy,
    Black,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetFontDesign {
    Plain,
    Rounded,
    Monospaced,
    Serif,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct WidgetFont {
    pub size: f64,
    /// Follows the text size of the system.
    pub scales: bool,
    pub weight: WidgetWeight,
    pub design: WidgetFontDesign,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct WidgetInsets {
    pub top: f64,
    pub leading: f64,
    pub bottom: f64,
    pub trailing: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum WidgetTextCase {
    Upper,
    Lower,
}

/// Put on the node in this order; the text ones go to its children too.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct WidgetNodeStyle {
    pub font: Option<WidgetFont>,
    pub tracking: Option<f64>,
    pub color: Option<WidgetColor>,
    pub line_limit: Option<u32>,
    /// A long text shrinks down to this part of its size.
    pub min_scale: Option<f64>,
    pub monospaced_digits: bool,
    pub text_case: Option<WidgetTextCase>,
    pub text_align: Option<WidgetSide>,
    pub padding: Option<WidgetInsets>,
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub max_width: Option<f64>,
    pub max_height: Option<f64>,
    /// Takes the whole width.
    pub fills_width: bool,
    pub fills_height: bool,
    /// Place of the node in its frame; none: the center.
    pub frame_align: Option<WidgetPlace>,
    pub background: Option<WidgetFill>,
    /// Of the background, else of the node, which is then cut.
    pub corner_radius: Option<f64>,
    pub opacity: Option<f64>,
    /// Degrees.
    pub rotation: Option<f64>,
    /// Hidden while the device is locked.
    pub private: bool,
    pub spoken: Option<String>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct WidgetNode {
    pub kind: WidgetNodeKind,
    pub children: Vec<WidgetNode>,
    pub style: WidgetNodeStyle,
}

/// Drawn from the top left, 16 from the edges.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct WidgetTree {
    pub id: String,
    pub name: String,
    pub ground: WidgetFill,
    pub texture: Option<WidgetTexture>,
    /// Color of the texts without one.
    pub ink: WidgetColor,
    /// None: "No layout".
    pub root: Option<WidgetNode>,
    /// The address of a tap outside the buttons.
    pub url: String,
}

pub(super) fn tree(w: &Widget, family: WidgetFamily, clock: LocalClock) -> WidgetTree {
    let look = Look::new(&w.style);
    let state = w.effective_state();
    let mut draw = Draw {
        look: &look,
        actions: &w.actions,
        family,
        nodes: 0,
    };
    let context = Context {
        data: &w.resolved.data,
        state: &state,
        item: None,
        clock,
    };
    WidgetTree {
        id: w.id.clone(),
        name: w.name.clone(),
        root: w
            .layout(family)
            .and_then(|root| draw.node(root, context, 0)),
        ground: look.ground(),
        texture: look.texture(),
        ink: look.name("ink"),
        url: format!("fondation://widgets/{}", w.id),
    }
}

struct Draw<'a> {
    look: &'a Look<'a>,
    actions: &'a Map<String, Value>,
    family: WidgetFamily,
    nodes: usize,
}

/// The fields of a node, with its bindings.
struct Node<'a> {
    raw: &'a Value,
    context: Context<'a>,
}

impl Node<'_> {
    fn value(&self, key: &str) -> Option<Value> {
        self.raw.get(key).map(|v| self.context.resolve(v))
    }

    fn number(&self, key: &str) -> Option<f64> {
        double(&self.value(key)?)
    }

    fn text(&self, key: &str) -> Option<String> {
        self.value(key).map(|v| text(&v))
    }

    /// As written, without bindings.
    fn word(&self, key: &str) -> Option<&str> {
        self.raw.get(key)?.as_str()
    }

    fn on(&self, key: &str) -> bool {
        self.raw.get(key).is_some_and(truthy)
    }

    fn color(&self, key: &str, look: &Look) -> Option<WidgetColor> {
        look.color(&self.value(key)?)
    }

    /// `value` in `total`, 1 without it.
    fn fraction(&self) -> f64 {
        part(
            self.number("value").unwrap_or(0.0),
            self.number("total").unwrap_or(1.0),
        )
    }
}

fn part(value: f64, total: f64) -> f64 {
    if total > 0.0 {
        (value / total).clamp(0.0, 1.0)
    } else {
        0.0
    }
}

fn side(s: Option<&str>) -> WidgetSide {
    match s {
        Some("center") => WidgetSide::Center,
        Some("trailing") => WidgetSide::Trailing,
        _ => WidgetSide::Leading,
    }
}

/// Only pages and screens of the app: an address may come from the data.
fn url_ok(url: &str) -> bool {
    ["https://", "http://", "fondation://"]
        .iter()
        .any(|s| url.starts_with(s))
}

fn plain(kind: WidgetNodeKind) -> WidgetNode {
    WidgetNode {
        kind,
        children: vec![],
        style: WidgetNodeStyle::default(),
    }
}

impl Draw<'_> {
    /// `None`: hidden, or of a type this version does not know.
    fn node(&mut self, raw: &Value, context: Context, depth: usize) -> Option<WidgetNode> {
        let hidden = |key: &str, when: bool| {
            raw.get(key)
                .is_some_and(|v| truthy(&context.resolve(v)) == when)
        };
        if hidden("when", false) || hidden("unless", true) {
            return None;
        }
        if depth > MAX_DEPTH || self.nodes >= MAX_NODES {
            return None;
        }
        self.nodes += 1;
        let n = Node { raw, context };
        let mut out = self.content(&n, depth)?;
        self.decorate(&n, &mut out);
        Some(out)
    }

    fn children(&mut self, n: &Node, depth: usize) -> Vec<WidgetNode> {
        let list = n.raw.get("children").and_then(Value::as_array);
        list.into_iter()
            .flatten()
            .filter_map(|c| self.node(c, n.context, depth + 1))
            .collect()
    }

    fn content(&mut self, n: &Node, depth: usize) -> Option<WidgetNode> {
        let look = self.look;
        let tint = || look.name("tint");
        let surface = || look.name("surface");
        let align = n.word("align");
        let spacing = n.number("spacing");
        let zone = || n.text("timeZone").filter(|z| !z.is_empty());
        let kind = match n.word("type")? {
            "vstack" => WidgetNodeKind::Column {
                align: side(align),
                spacing,
            },
            "hstack" => WidgetNodeKind::Row {
                align: match align {
                    Some("top") => WidgetRowAlign::Top,
                    Some("bottom") => WidgetRowAlign::Bottom,
                    Some("firstTextBaseline") => WidgetRowAlign::FirstBaseline,
                    Some("lastTextBaseline") => WidgetRowAlign::LastBaseline,
                    _ => WidgetRowAlign::Center,
                },
                spacing,
            },
            "zstack" => WidgetNodeKind::Layers {
                align: place(align).unwrap_or(WidgetPlace::Center),
            },
            "ring" => WidgetNodeKind::Ring {
                fraction: n.fraction(),
                line_width: n.number("lineWidth").unwrap_or(8.0),
                color: n.color("color", look).unwrap_or_else(tint),
                track: n.color("track", look).unwrap_or_else(surface),
                side: None,
            },
            "link" => WidgetNodeKind::Link {
                url: n.text("url").filter(|u| url_ok(u)),
                align: side(align),
                spacing: spacing.unwrap_or(0.0),
            },
            "list" => return Some(self.list(n, depth)),
            "gauge" => return Some(self.gauge(n)),
            leaf => {
                return Some(plain(match leaf {
                    "spacer" => WidgetNodeKind::Spacer {
                        min_length: n.number("minLength").unwrap_or(0.0),
                    },
                    "divider" => WidgetNodeKind::Divider { color: surface() },
                    "text" => WidgetNodeKind::Text {
                        text: n.text("text").unwrap_or_default(),
                    },
                    "symbol" => self.symbol(n),
                    "date" => date(n, zone()),
                    "progress" | "bar" => WidgetNodeKind::Bar {
                        fraction: n.fraction(),
                        height: n.number("height").unwrap_or(6.0),
                        color: n.color("color", look).unwrap_or_else(tint),
                        track: n.color("track", look).unwrap_or_else(surface),
                    },
                    "clock" => WidgetNodeKind::Clock {
                        at_ms: n.context.clock.now_ms,
                        time_zone: zone(),
                        ink: look.name("ink"),
                        tint: n.color("color", look).unwrap_or_else(tint),
                        surface: surface(),
                    },
                    "chart" => WidgetNodeKind::Chart {
                        chart: self.chart(n),
                    },
                    "shape" => WidgetNodeKind::Shape {
                        shape: match n.text("shape").as_deref() {
                            Some("circle") => WidgetShape::Circle,
                            Some("capsule") => WidgetShape::Capsule,
                            Some("roundedRectangle") => WidgetShape::Rounded,
                            _ => WidgetShape::Rectangle,
                        },
                        corner_radius: n.number("cornerRadius").unwrap_or(8.0),
                        fill: n.color("fill", look).unwrap_or_else(tint),
                    },
                    "button" => self.button(n),
                    _ => return None,
                }));
            }
        };
        let children = self.children(n, depth);
        Some(WidgetNode {
            children,
            ..plain(kind)
        })
    }

    fn symbol(&self, n: &Node) -> WidgetNodeKind {
        let rendering = match n.text("rendering").as_deref() {
            Some("multicolor") => WidgetRendering::Multicolor,
            Some("hierarchical") => WidgetRendering::Hierarchical,
            Some("palette") => WidgetRendering::Palette,
            _ => WidgetRendering::Plain,
        };
        let palette = if rendering == WidgetRendering::Palette {
            let given = n.raw.get("palette").and_then(Value::as_array);
            let mut given = given
                .into_iter()
                .flatten()
                .filter_map(|c| self.look.color(&n.context.resolve(c)));
            let tint = self.look.name("tint");
            [tint, tint.alpha(0.5), tint.alpha(0.3)]
                .map(|or| given.next().unwrap_or(or))
                .into()
        } else {
            vec![]
        };
        WidgetNodeKind::Symbol {
            name: n.text("name").unwrap_or_else(|| "questionmark".into()),
            rendering,
            palette,
        }
    }

    fn gauge(&self, n: &Node) -> WidgetNode {
        let low = n.number("min").unwrap_or(0.0);
        let high = n.number("max").unwrap_or(1.0).max(low + 0.0001);
        let fraction = part(n.number("value").unwrap_or(0.0) - low, high - low);
        let label = n.text("label").unwrap_or_default();
        let color = n
            .color("color", self.look)
            .unwrap_or_else(|| self.look.name("tint"));
        if n.text("style").as_deref() == Some("linear") {
            return plain(WidgetNodeKind::LinearGauge {
                fraction,
                label,
                color,
            });
        }
        let mut middle = plain(WidgetNodeKind::Text { text: label });
        middle.style.font = Some(WidgetFont {
            size: 17.0,
            scales: false,
            weight: WidgetWeight::Semibold,
            design: WidgetFontDesign::Rounded,
        });
        middle.style.monospaced_digits = true;
        WidgetNode {
            children: vec![middle],
            ..plain(WidgetNodeKind::Ring {
                fraction,
                line_width: 7.0,
                color,
                track: self.look.name("surface"),
                side: Some(64.0),
            })
        }
    }

    fn button(&self, n: &Node) -> WidgetNodeKind {
        let name = n.text("action").unwrap_or_default();
        let action = self.actions.get(&name);
        let field = |key: &str| action?.get(key);
        let label = n.text("label");
        let url = (field("kind").and_then(Value::as_str) == Some("open"))
            .then(|| text(&n.context.resolve(field("url")?)).into())
            .flatten()
            .filter(|u: &String| url_ok(u));
        WidgetNodeKind::Button {
            style: match n.text("style").as_deref() {
                Some("prominent") => WidgetButtonStyle::Prominent,
                Some("bordered") => WidgetButtonStyle::Bordered,
                Some("circle") => WidgetButtonStyle::Circle,
                _ => WidgetButtonStyle::Plain,
            },
            tint: n
                .color("tint", self.look)
                .unwrap_or_else(|| self.look.name("tint")),
            on_tint: self.look.name("onTint"),
            surface: self.look.name("surface"),
            spoken: n
                .text("accessibilityLabel")
                .or_else(|| label.clone())
                .unwrap_or_else(|| name.clone()),
            label: label.filter(|l| !l.is_empty()),
            symbol: n.text("symbol"),
            tap: match url {
                Some(url) => WidgetTap::Open { url },
                None => WidgetTap::Action { name },
            },
            wide: n.word("maxWidth") == Some("infinity"),
        }
    }

    fn list(&mut self, n: &Node, depth: usize) -> WidgetNode {
        let limit = n
            .number("limit")
            .or_else(|| double(n.raw.get("limit")?.get(self.family.wire())?))
            .map_or(
                match self.family {
                    WidgetFamily::Small => 2,
                    WidgetFamily::Medium => 3,
                    WidgetFamily::Large => 6,
                },
                |l| l.max(1.0) as usize,
            );
        let items = match n.value("items") {
            Some(Value::Array(a)) => a,
            _ => vec![],
        };
        // The page of the state never stops: it goes around.
        let pages = items.len().div_ceil(limit).max(1) as i64;
        let key = format!("page.{}", n.text("id").unwrap_or_default());
        let page = n.context.state.get(&key).and_then(double).unwrap_or(0.0) as i64;
        let first = page.rem_euclid(pages) as usize * limit;
        if items.is_empty() {
            let empty = n.text("empty");
            let mut out = plain(WidgetNodeKind::Text {
                text: empty.unwrap_or_else(|| "Nothing here".into()),
            });
            out.style.color = Some(self.look.name("ink2"));
            out.style.fills_width = true;
            out.style.frame_align = Some(WidgetPlace::Leading);
            return out;
        }
        let mut children = vec![];
        for (i, item) in items.iter().skip(first).take(limit).enumerate() {
            if i > 0 && n.on("dividers") {
                children.push(plain(WidgetNodeKind::Divider {
                    color: self.look.name("surface"),
                }));
            }
            let context = Context {
                item: Some(item),
                ..n.context
            };
            if let Some(raw) = n.raw.get("item") {
                children.extend(self.node(raw, context, depth + 1));
            }
        }
        WidgetNode {
            children,
            ..plain(WidgetNodeKind::Column {
                align: WidgetSide::Leading,
                spacing: Some(n.number("spacing").unwrap_or(4.0)),
            })
        }
    }

    fn chart(&self, n: &Node) -> WidgetChart {
        let data = match n.value("data") {
            Some(Value::Array(a)) => a,
            _ => vec![],
        };
        let points: Vec<_> = data
            .iter()
            .enumerate()
            .filter_map(|(i, v)| {
                let value = double(v).or_else(|| double(v.get("y")?))?;
                Some(WidgetChartPoint {
                    index: i as u32,
                    label: v.get("x").map_or_else(|| i.to_string(), text),
                    value,
                })
            })
            .collect();
        let kind = match n.word("kind") {
            Some("line") => WidgetChartKind::Line,
            Some("area") => WidgetChartKind::Area,
            _ => WidgetChartKind::Bar,
        };
        let bars = kind == WidgetChartKind::Bar;
        let goal = n.number("goal");
        let values = || points.iter().map(|p| p.value);
        let low = values().reduce(f64::min).unwrap_or(0.0);
        let high = values()
            .reduce(f64::max)
            .unwrap_or(1.0)
            .max(goal.unwrap_or(f64::NEG_INFINITY));
        let room = ((high - low) * 0.12).max(0.1);
        let last = points.len().saturating_sub(1);
        let mark = n.value("mark").and_then(|m| {
            if let Some(i) = double(&m) {
                return Some((i.max(0.0) as usize).min(last));
            }
            match m.as_str()? {
                "last" => Some(last),
                "now" => {
                    let clock = n.context.clock;
                    Some((clock.hour(clock.now_ms) * points.len() / 24).min(last))
                }
                _ => None,
            }
        });
        WidgetChart {
            kind,
            color: n
                .color("color", self.look)
                .unwrap_or_else(|| self.look.name("tint")),
            rule: self.look.name("ink2"),
            line_width: n.raw.get("lineWidth").and_then(double).unwrap_or(2.5),
            axes: n.on("axes"),
            highlight: n.number("highlight").map(|h| h as i32),
            mark: mark
                .filter(|_| !bars && !points.is_empty())
                .map(|m| m as u32),
            goal,
            y_min: if bars { low.min(0.0) } else { low - room },
            y_max: if bars { high } else { high + room },
            points,
        }
    }

    fn decorate(&self, n: &Node, out: &mut WidgetNode) {
        let kind = n.word("type").unwrap_or("");
        let s = &mut out.style;
        s.font = font(n).or(s.font);
        s.tracking = n.number("tracking");
        if kind != "shape" {
            s.color = n.color("color", self.look).or(s.color);
        }
        s.line_limit = n.number("lineLimit").map(|l| l as u32);
        s.min_scale = n.number("minScale");
        s.monospaced_digits |= n.on("monospacedDigit");
        s.text_case = match n.text("textCase").as_deref() {
            Some("uppercase") => Some(WidgetTextCase::Upper),
            Some("lowercase") => Some(WidgetTextCase::Lower),
            _ => None,
        };
        s.text_align = match n.text("textAlign").as_deref() {
            Some("center") => Some(WidgetSide::Center),
            Some("trailing") => Some(WidgetSide::Trailing),
            _ => None,
        };
        s.padding = padding(n);
        // The height of a bar is the one of its capsule.
        s.width = n.number("width");
        s.height = n.number("height");
        let fills = |key: &str| n.word(key) == Some("infinity");
        s.fills_width |= fills("maxWidth");
        s.fills_height = fills("maxHeight");
        s.max_width = n.number("maxWidth");
        s.max_height = n.number("maxHeight");
        s.frame_align = place(n.text("frameAlign").as_deref()).or(s.frame_align);
        s.background = n.value("background").and_then(|b| self.look.fill(&b));
        // A background that cannot be read leaves the node as it is.
        s.corner_radius = n
            .number("cornerRadius")
            .filter(|_| s.background.is_some() || n.raw.get("background").is_none());
        s.opacity = n.number("opacity");
        s.rotation = n.number("rotation");
        s.private = n.on("privacy");
        if kind != "button" {
            s.spoken = n.text("accessibilityLabel");
        }
    }
}

fn date(n: &Node, time_zone: Option<String>) -> WidgetNodeKind {
    let now = n.context.clock.now_ms;
    let at = n.value("date").unwrap_or_default();
    WidgetNodeKind::Date {
        at_ms: match at.as_str() {
            Some("now") => now,
            _ => date_ms(&at).unwrap_or(now),
        },
        style: match n.text("style").as_deref() {
            Some("relative") => WidgetDateStyle::Relative,
            Some("timer") => WidgetDateStyle::Timer,
            Some("offset") => WidgetDateStyle::Offset,
            Some("date") => WidgetDateStyle::Date,
            Some("weekday") => WidgetDateStyle::Weekday,
            Some("dayMonth") => WidgetDateStyle::DayMonth,
            Some("hour") => WidgetDateStyle::Hour,
            _ => WidgetDateStyle::Time,
        },
        time_zone,
    }
}

fn padding(n: &Node) -> Option<WidgetInsets> {
    if let Some(p) = n.number("padding") {
        return Some(WidgetInsets {
            top: p,
            leading: p,
            bottom: p,
            trailing: p,
        });
    }
    let p = n.raw.get("padding")?.as_object()?;
    let of = |key: &str, both: &str| {
        let get = |k: &str| p.get(k).and_then(double);
        get(key).or_else(|| get(both)).unwrap_or(0.0)
    };
    Some(WidgetInsets {
        top: of("top", "vertical"),
        leading: of("leading", "horizontal"),
        bottom: of("bottom", "vertical"),
        trailing: of("trailing", "horizontal"),
    })
}

fn font(n: &Node) -> Option<WidgetFont> {
    let weight = n.word("weight").and_then(weight);
    let design = match n.word("design") {
        Some("rounded") => WidgetFontDesign::Rounded,
        Some("monospaced") => WidgetFontDesign::Monospaced,
        Some("serif") => WidgetFontDesign::Serif,
        _ => WidgetFontDesign::Plain,
    };
    let given = n.raw.get("font");
    let style = given.and_then(Value::as_str).and_then(text_style);
    let (size, scales, usual) = if let Some(size) = given.and_then(double) {
        (size, false, WidgetWeight::Regular)
    } else if let Some((size, weight)) = style {
        (size, true, weight)
    } else if weight.is_some() || n.raw.get("design").is_some() {
        (15.0, false, WidgetWeight::Regular)
    } else {
        return None;
    };
    Some(WidgetFont {
        size,
        scales,
        weight: weight.unwrap_or(usual),
        design,
    })
}

/// The text styles of iOS at its usual text size.
fn text_style(name: &str) -> Option<(f64, WidgetWeight)> {
    let size = match name {
        "largeTitle" => 34.0,
        "title" => 28.0,
        "title2" => 22.0,
        "title3" => 20.0,
        "headline" => return Some((17.0, WidgetWeight::Semibold)),
        "body" => 17.0,
        "callout" => 16.0,
        "subheadline" => 15.0,
        "footnote" => 13.0,
        "caption" => 12.0,
        "caption2" => 11.0,
        _ => return None,
    };
    Some((size, WidgetWeight::Regular))
}

fn weight(name: &str) -> Option<WidgetWeight> {
    Some(match name {
        "ultraLight" => WidgetWeight::UltraLight,
        "thin" => WidgetWeight::Thin,
        "light" => WidgetWeight::Light,
        "regular" => WidgetWeight::Regular,
        "medium" => WidgetWeight::Medium,
        "semibold" => WidgetWeight::Semibold,
        "bold" => WidgetWeight::Bold,
        "heavy" => WidgetWeight::Heavy,
        "black" => WidgetWeight::Black,
        _ => return None,
    })
}

/// Hands of a clock, in degrees clockwise from the top. Lengths and widths are parts of the
/// radius `r` and of the side `s`: hours 0.46 r and 0.05 s (3 at least), minutes 0.7 r and
/// 0.032 s (2 at least), round ends; a dot of 0.09 s in the tint. Twelve marks end at 0.86 r;
/// every third one starts at 0.70 r (2 wide, 70 % of the ink), the others at 0.76 r (1.2, 32 %).
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct WidgetClockFace {
    pub hour_angle: f64,
    pub minute_angle: f64,
    /// Before 6 and from 19: the face is the ink at 26 % instead of the surface.
    pub night: bool,
}

/// `hour` from 0 to 23 in the zone of the clock.
#[uniffi::export]
pub fn widget_clock_face(hour: u8, minute: u8) -> WidgetClockFace {
    let minutes = f64::from(minute);
    WidgetClockFace {
        hour_angle: (f64::from(hour % 12) + minutes / 60.0) * 30.0,
        minute_angle: minutes * 6.0,
        night: !(6..19).contains(&hour),
    }
}
