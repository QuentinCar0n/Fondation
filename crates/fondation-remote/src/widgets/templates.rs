//! Built-in templates of the gallery ("Browse templates"): finished widgets the user adds with one
//! tap, or opens in a chat to change. Sample data in `resolved` lets the gallery draw them before any
//! source was read; an installed copy reads its sources for real at once.
//!
//! Visual system (shared by every template, and what `spec.md` asks of agents):
//! - type: eyebrow 11 semibold uppercase tracking 1.2 in `ink2`; detail 13 medium `ink2`; body 15
//!   semibold; stat 17 to 28 semibold rounded; hero 44 to 72 bold rounded, tracking -1.5 or -2.5;
//! - spacing on a 4 pt grid (4, 8, 12, 16); content area small 138x138, medium 332x138, large 332x350;
//! - one theme per widget (`style.theme`); hero and data in the tint, everything else in ink.

use serde_json::{Map, Value, json};

use super::spec::{Resolved, Widget};

/// A node: `type`, props, children.
fn n(ty: &str, props: Value, children: Vec<Value>) -> Value {
    let mut o = props.as_object().cloned().unwrap_or_default();
    o.insert("type".into(), json!(ty));
    if !children.is_empty() {
        o.insert("children".into(), Value::Array(children));
    }
    Value::Object(o)
}

fn text(t: &str, props: Value) -> Value {
    let mut o = props.as_object().cloned().unwrap_or_default();
    o.insert("text".into(), json!(t));
    n("text", Value::Object(o), vec![])
}

/// The node with more props.
fn with(mut node: Value, extra: Value) -> Value {
    if let (Some(o), Some(e)) = (node.as_object_mut(), extra.as_object()) {
        for (k, v) in e {
            o.insert(k.clone(), v.clone());
        }
    }
    node
}

fn vstack(props: Value, children: Vec<Value>) -> Value {
    n("vstack", props, children)
}

fn hstack(props: Value, children: Vec<Value>) -> Value {
    n("hstack", props, children)
}

fn spacer() -> Value {
    n("spacer", json!({ "minLength": 0 }), vec![])
}

/// Fixed vertical space (a plain spacer would share the free room with the other spacers).
fn gap(min: f64) -> Value {
    n("spacer", json!({ "minLength": min, "height": min }), vec![])
}

fn divider() -> Value {
    n("divider", json!({}), vec![])
}

fn symbol(name: &str, size: f64, props: Value) -> Value {
    with(
        n("symbol", json!({ "name": name, "font": size }), vec![]),
        props,
    )
}

/// Small uppercase label over a value.
fn eyebrow(t: &str) -> Value {
    text(
        t,
        json!({ "font": 11, "weight": "semibold", "textCase": "uppercase", "tracking": 1.2, "color": "ink2", "lineLimit": 1, "minScale": 0.8 }),
    )
}

fn detail(t: &str) -> Value {
    text(
        t,
        json!({ "font": 13, "weight": "medium", "color": "ink2", "lineLimit": 1 }),
    )
}

fn body(t: &str) -> Value {
    text(
        t,
        json!({ "font": 15, "weight": "semibold", "lineLimit": 1 }),
    )
}

/// Big confident numeral.
fn hero(t: &str, size: f64) -> Value {
    let tracking = if size >= 56.0 { -2.5 } else { -1.5 };
    text(
        t,
        json!({ "font": size, "weight": "bold", "design": "rounded", "tracking": tracking, "monospacedDigit": true, "lineLimit": 1, "minScale": 0.6, "accentable": true }),
    )
}

fn stat(t: &str, size: f64) -> Value {
    text(
        t,
        json!({ "font": size, "weight": "semibold", "design": "rounded", "monospacedDigit": true, "lineLimit": 1 }),
    )
}

/// Unit after a number, on its baseline.
fn unit(t: &str) -> Value {
    text(
        t,
        json!({ "font": 17, "weight": "semibold", "color": "ink2", "lineLimit": 1 }),
    )
}

fn pair(label: &str, value: &str, size: f64) -> Value {
    vstack(
        json!({ "align": "leading", "spacing": 2 }),
        vec![eyebrow(label), stat(value, size)],
    )
}

/// Rounded tile in the surface color.
fn chip(children: Vec<Value>) -> Value {
    vstack(
        json!({ "align": "leading", "spacing": 2, "padding": { "horizontal": 12, "vertical": 8 }, "maxWidth": "infinity", "frameAlign": "leading", "background": "surface", "cornerRadius": 12 }),
        children,
    )
}

/// Hour labels under a 24 hour chart.
fn hours() -> Value {
    hstack(
        json!({}),
        vec![
            detail("12a"),
            spacer(),
            detail("6a"),
            spacer(),
            detail("12p"),
            spacer(),
            detail("6p"),
        ],
    )
}

fn root(children: Vec<Value>) -> Value {
    vstack(
        json!({ "align": "leading", "spacing": 0, "maxWidth": "infinity", "maxHeight": "infinity", "frameAlign": "topLeading" }),
        children,
    )
}

fn row(spacing: f64, children: Vec<Value>) -> Value {
    hstack(
        json!({ "spacing": spacing, "maxWidth": "infinity", "maxHeight": "infinity" }),
        children,
    )
}

/// A column of a medium widget: fixed width, or the rest when `width` is None.
fn column(width: Option<f64>, children: Vec<Value>) -> Value {
    let mut props = json!({ "align": "leading", "spacing": 0, "maxHeight": "infinity", "frameAlign": "topLeading" });
    match width {
        Some(w) => props["width"] = json!(w),
        None => props["maxWidth"] = json!("infinity"),
    }
    vstack(props, children)
}

fn obj(v: Value) -> Map<String, Value> {
    v.as_object().cloned().unwrap_or_default()
}

/// One gallery entry.
pub struct Template {
    pub id: &'static str,
    /// What "Customize in chat" sends to a new thread.
    pub prompt: &'static str,
    pub widget: Widget,
}

struct Parts {
    id: &'static str,
    name: &'static str,
    description: &'static str,
    prompt: &'static str,
    refresh: u32,
    style: Value,
    state: Value,
    sources: Value,
    actions: Value,
    small: Value,
    medium: Value,
    large: Value,
    sample: Value,
}

fn build(p: Parts) -> Template {
    Template {
        id: p.id,
        prompt: p.prompt,
        widget: Widget {
            id: p.id.into(),
            name: p.name.into(),
            description: p.description.into(),
            template: Some(p.id.into()),
            thread_id: None,
            refresh_minutes: p.refresh,
            style: obj(p.style),
            state: obj(p.state),
            live_state: Map::new(),
            sources: obj(p.sources),
            actions: obj(p.actions),
            layouts: obj(json!({ "small": p.small, "medium": p.medium, "large": p.large })),
            commands: None,
            created_at_ms: 0,
            updated_at_ms: 0,
            resolved: Resolved {
                data: obj(p.sample),
                errors: Map::new(),
                updated_at_ms: 0,
            },
        },
    }
}

// World clocks

fn clock_face(tz: &str, size: f64) -> Value {
    n(
        "clock",
        json!({ "timeZone": tz, "width": size, "height": size }),
        vec![],
    )
}

fn time(tz: &str, size: f64, weight: &str) -> Value {
    n(
        "date",
        json!({ "date": "now", "style": "time", "timeZone": tz, "font": size, "weight": weight, "design": "rounded", "monospacedDigit": true, "lineLimit": 1, "minScale": 0.7 }),
        vec![],
    )
}

fn weekday(tz: &str, style: &str) -> Value {
    n(
        "date",
        json!({ "date": "now", "style": style, "timeZone": tz, "font": 13, "weight": "medium", "color": "ink2", "lineLimit": 1 }),
        vec![],
    )
}

fn world_clocks() -> Template {
    let cities = [
        ("San Francisco", "SF", "America/Los_Angeles"),
        ("New York", "New York", "America/New_York"),
        ("London", "London", "Europe/London"),
        ("Paris", "Paris", "Europe/Paris"),
        ("Tokyo", "Tokyo", "Asia/Tokyo"),
        ("Sydney", "Sydney", "Australia/Sydney"),
    ];
    let small = root(vec![
        hstack(
            json!({ "align": "top" }),
            vec![
                vstack(
                    json!({ "align": "leading", "spacing": 2 }),
                    vec![eyebrow("Tokyo"), weekday("Asia/Tokyo", "weekday")],
                ),
                spacer(),
                clock_face("Asia/Tokyo", 56.0),
            ],
        ),
        spacer(),
        with(
            time("Asia/Tokyo", 40.0, "bold"),
            json!({ "tracking": -1.5, "accentable": true }),
        ),
    ]);
    let medium = row(
        8.0,
        cities[..4]
            .iter()
            .map(|(_, short, tz)| {
                vstack(
                    json!({ "align": "center", "spacing": 8, "maxWidth": "infinity" }),
                    vec![
                        clock_face(tz, 64.0),
                        vstack(
                            json!({ "align": "center", "spacing": 0 }),
                            vec![
                                text(
                                    short,
                                    json!({ "font": 13, "weight": "semibold", "lineLimit": 1, "minScale": 0.8 }),
                                ),
                                with(time(tz, 13.0, "medium"), json!({ "color": "ink2" })),
                            ],
                        ),
                    ],
                )
            })
            .collect(),
    );
    let mut rows = Vec::new();
    for (i, (city, _, tz)) in cities[1..].iter().enumerate() {
        if i > 0 {
            rows.push(divider());
        }
        rows.push(hstack(
            json!({ "spacing": 12, "height": 44 }),
            vec![
                clock_face(tz, 28.0),
                vstack(
                    json!({ "align": "leading", "spacing": 0 }),
                    vec![body(city), weekday(tz, "weekday")],
                ),
                spacer(),
                time(tz, 22.0, "semibold"),
            ],
        ));
    }
    let large = root(vec![
        hstack(
            json!({ "spacing": 16 }),
            vec![
                clock_face("America/Los_Angeles", 88.0),
                vstack(
                    json!({ "align": "leading", "spacing": 2 }),
                    vec![
                        eyebrow("San Francisco"),
                        with(
                            time("America/Los_Angeles", 44.0, "bold"),
                            json!({ "tracking": -1.5, "accentable": true }),
                        ),
                        weekday("America/Los_Angeles", "dayMonth"),
                    ],
                ),
            ],
        ),
        gap(12.0),
        vstack(json!({ "align": "leading", "spacing": 0 }), rows),
    ]);
    build(Parts {
        id: "world-clocks",
        name: "World clocks",
        description: "The time where your people are.",
        prompt: "Make me a world clocks widget for the cities I care about: ",
        refresh: 720,
        style: json!({ "theme": "midnight", "texture": "dots" }),
        state: json!({}),
        sources: json!({}),
        actions: json!({}),
        small,
        medium,
        large,
        sample: json!({}),
    })
}

// Weather

fn weather() -> Template {
    let url = "https://api.open-meteo.com/v1/forecast?latitude=37.77&longitude=-122.42&current=temperature_2m,weather_code,wind_speed_10m&hourly=temperature_2m&daily=temperature_2m_max,temperature_2m_min,precipitation_probability_max&forecast_days=1&temperature_unit=fahrenheit&wind_speed_unit=mph&timezone=auto";
    let hourly: Vec<f64> = (0..24)
        .map(|h| {
            let x = (h as f64 - 15.0) / 24.0 * std::f64::consts::TAU;
            (57.0 + 7.0 * x.cos()).round()
        })
        .collect();
    let sample = json!({ "wx": {
        "current": { "temperature_2m": 63.0, "weather_code": 2, "wind_speed_10m": 9.0 },
        "hourly": { "temperature_2m": hourly },
        "daily": { "temperature_2m_max": [64.0], "temperature_2m_min": [50.0], "precipitation_probability_max": [10] }
    } });
    let glyph = |size: f64| {
        symbol(
            "{{data.wx.current.weather_code | weatherSymbol}}",
            size,
            json!({ "rendering": "multicolor" }),
        )
    };
    let temp = |size: f64| hero("{{data.wx.current.temperature_2m | deg}}", size);
    let hilo = || {
        detail(
            "H {{data.wx.daily.temperature_2m_max.0 | deg}}  L {{data.wx.daily.temperature_2m_min.0 | deg}}",
        )
    };
    let sky = || {
        text(
            "{{data.wx.current.weather_code | weatherText}}",
            json!({ "font": 15, "weight": "semibold", "lineLimit": 1, "minScale": 0.75 }),
        )
    };
    let chart = |h: f64| {
        n(
            "chart",
            json!({ "data": "{{data.wx.hourly.temperature_2m}}", "kind": "area", "mark": "now", "lineWidth": 3, "height": h, "maxWidth": "infinity" }),
            vec![],
        )
    };
    let small = root(vec![
        hstack(
            json!({}),
            vec![eyebrow("San Francisco"), spacer(), glyph(22.0)],
        ),
        temp(52.0),
        spacer(),
        sky(),
        hilo(),
    ]);
    let medium = row(
        16.0,
        vec![
            column(
                Some(128.0),
                vec![
                    eyebrow("San Francisco"),
                    temp(52.0),
                    spacer(),
                    hstack(json!({ "spacing": 4 }), vec![glyph(15.0), sky()]),
                    hilo(),
                ],
            ),
            vstack(
                json!({ "spacing": 4, "maxWidth": "infinity", "maxHeight": "infinity" }),
                vec![chart(106.0), hours()],
            ),
        ],
    );
    let large = root(vec![
        hstack(
            json!({ "align": "top" }),
            vec![
                vstack(
                    json!({ "align": "leading", "spacing": 0 }),
                    vec![eyebrow("San Francisco"), temp(72.0), sky()],
                ),
                spacer(),
                glyph(56.0),
            ],
        ),
        gap(12.0),
        chart(120.0),
        gap(4.0),
        hours(),
        gap(12.0),
        hstack(
            json!({ "spacing": 8 }),
            vec![
                chip(vec![
                    eyebrow("High"),
                    stat("{{data.wx.daily.temperature_2m_max.0 | deg}}", 20.0),
                ]),
                chip(vec![
                    eyebrow("Low"),
                    stat("{{data.wx.daily.temperature_2m_min.0 | deg}}", 20.0),
                ]),
                chip(vec![
                    eyebrow("Rain"),
                    stat("{{data.wx.daily.precipitation_probability_max.0}}%", 20.0),
                ]),
            ],
        ),
    ]);
    build(Parts {
        id: "weather",
        name: "Weather",
        description: "Now, the day's curve, high and low.",
        prompt: "Make me a weather widget for this place: ",
        refresh: 30,
        style: json!({ "theme": "sky" }),
        state: json!({}),
        sources: json!({ "wx": { "kind": "http", "url": url } }),
        actions: json!({}),
        small,
        medium,
        large,
        sample,
    })
}

// Tide chart

fn tide_chart() -> Template {
    let url = "https://api.tidesandcurrents.noaa.gov/api/prod/datagetter?product=predictions&application=fondation&date=today&datum=MLLW&station=9414290&time_zone=lst_ldt&units=english&interval=h&format=json";
    let sample: Vec<f64> = (0..24)
        .map(|h| {
            let x = h as f64 / 24.0 * std::f64::consts::TAU * 1.93;
            ((3.1 + 2.5 * (x + 0.7).sin()) * 10.0).round() / 10.0
        })
        .collect();
    let chart = |height: f64| {
        n(
            "chart",
            json!({ "data": "{{data.tide}}", "kind": "area", "mark": "now", "lineWidth": 3, "height": height, "maxWidth": "infinity" }),
            vec![],
        )
    };
    let small = root(vec![
        hstack(
            json!({ "spacing": 4 }),
            vec![
                symbol(
                    "water.waves",
                    13.0,
                    json!({ "color": "tint", "weight": "semibold" }),
                ),
                eyebrow("{{data.place}}"),
            ],
        ),
        hstack(
            json!({ "align": "firstTextBaseline", "spacing": 2 }),
            vec![hero("{{data.tide | max}}", 44.0), unit("ft")],
        ),
        detail("High tide today"),
        spacer(),
        chart(40.0),
    ]);
    let medium = row(
        16.0,
        vec![
            column(
                Some(108.0),
                vec![
                    eyebrow("Tides"),
                    body("{{data.place}}"),
                    spacer(),
                    pair("High", "{{data.tide | max}} ft", 28.0),
                    gap(8.0),
                    pair("Low", "{{data.tide | min}} ft", 17.0),
                ],
            ),
            vstack(
                json!({ "spacing": 4, "maxWidth": "infinity", "maxHeight": "infinity" }),
                vec![chart(106.0), hours()],
            ),
        ],
    );
    let large = root(vec![
        eyebrow("Tides today"),
        body("{{data.place}}"),
        gap(8.0),
        hstack(
            json!({ "align": "firstTextBaseline", "spacing": 4 }),
            vec![hero("{{data.tide | max}}", 64.0), unit("ft high")],
        ),
        gap(12.0),
        chart(124.0),
        gap(4.0),
        hours(),
        gap(12.0),
        hstack(
            json!({ "spacing": 8 }),
            vec![
                chip(vec![eyebrow("High"), stat("{{data.tide | max}} ft", 17.0)]),
                chip(vec![eyebrow("Low"), stat("{{data.tide | min}} ft", 17.0)]),
                chip(vec![
                    eyebrow("Midnight"),
                    stat("{{data.tide | first}} ft", 17.0),
                ]),
            ],
        ),
    ]);
    build(Parts {
        id: "tide-chart",
        name: "Tide chart",
        description: "Today's tide curve, high and low.",
        prompt: "Make me a tide chart widget for this beach or harbor: ",
        refresh: 180,
        style: json!({ "theme": "ocean", "texture": "lines" }),
        state: json!({}),
        sources: json!({
            "place": { "kind": "static", "value": "Ocean Beach" },
            "tide": { "kind": "http", "url": url, "pointer": "/predictions", "pluck": "v", "limit": 24 }
        }),
        actions: json!({}),
        small,
        medium,
        large,
        sample: json!({ "place": "Ocean Beach", "tide": sample }),
    })
}

// Trip countdown

fn trip_countdown() -> Template {
    let check_in = || {
        n(
            "button",
            json!({ "action": "checkIn", "label": "Check in", "symbol": "airplane.departure", "style": "prominent", "height": 36, "maxWidth": "infinity" }),
            vec![],
        )
    };
    let days = |size: f64, label: &str| {
        hstack(
            json!({ "align": "firstTextBaseline", "spacing": 4 }),
            vec![hero("{{data.trip.date | days}}", size), unit(label)],
        )
    };
    let code = |t: &str, size: f64| {
        text(
            t,
            json!({ "font": size, "weight": "bold", "design": "monospaced", "tracking": -1, "lineLimit": 1 }),
        )
    };
    let small = root(vec![
        hstack(
            json!({ "spacing": 4 }),
            vec![
                symbol("airplane", 11.0, json!({ "color": "ink2" })),
                eyebrow("{{data.trip.city}}"),
            ],
        ),
        days(52.0, "days"),
        spacer(),
        check_in(),
    ]);
    let medium = row(
        16.0,
        vec![
            column(
                None,
                vec![
                    eyebrow("Trip to"),
                    text(
                        "{{data.trip.city}}",
                        json!({ "font": 22, "weight": "bold", "lineLimit": 1, "tracking": -0.5 }),
                    ),
                    spacer(),
                    days(56.0, "days"),
                ],
            ),
            column(
                Some(132.0),
                vec![
                    hstack(
                        json!({ "spacing": 8 }),
                        vec![
                            code("{{data.trip.from}}", 17.0),
                            symbol("airplane", 13.0, json!({ "color": "tint" })),
                            code("{{data.trip.to}}", 17.0),
                        ],
                    ),
                    gap(4.0),
                    detail("{{data.trip.flight}}, seat {{data.trip.seat}}"),
                    n(
                        "date",
                        json!({ "date": "{{data.trip.date}}", "style": "dayMonth", "font": 13, "weight": "medium", "color": "ink2" }),
                        vec![],
                    ),
                    spacer(),
                    check_in(),
                ],
            ),
        ],
    );
    let fact = |label: &str, value: &str| {
        vstack(
            json!({ "align": "leading", "spacing": 2, "maxWidth": "infinity", "frameAlign": "leading" }),
            vec![eyebrow(label), body(value)],
        )
    };
    let large = root(vec![
        eyebrow("Boarding pass"),
        gap(8.0),
        hstack(
            json!({ "align": "center" }),
            vec![
                vstack(
                    json!({ "align": "leading", "spacing": 0 }),
                    vec![
                        code("{{data.trip.from}}", 40.0),
                        detail("{{data.trip.fromCity}}"),
                    ],
                ),
                spacer(),
                symbol("airplane", 22.0, json!({ "color": "tint" })),
                spacer(),
                vstack(
                    json!({ "align": "trailing", "spacing": 0 }),
                    vec![code("{{data.trip.to}}", 40.0), detail("{{data.trip.city}}")],
                ),
            ],
        ),
        gap(12.0),
        divider(),
        gap(12.0),
        hstack(
            json!({ "spacing": 8 }),
            vec![
                fact("Flight", "{{data.trip.flight}}"),
                fact("Seat", "{{data.trip.seat}}"),
                fact("Gate", "{{data.trip.gate}}"),
            ],
        ),
        spacer(),
        days(64.0, "days to go"),
        gap(12.0),
        check_in(),
    ]);
    let trip = json!({ "city": "Lisbon", "fromCity": "San Francisco", "from": "SFO", "to": "LIS", "date": "2027-02-12T08:30:00Z", "flight": "TP 236", "seat": "14A", "gate": "A9" });
    build(Parts {
        id: "trip-countdown",
        name: "Trip countdown",
        description: "Days until takeoff, with Check in.",
        prompt: "Make me a trip countdown widget with a Check in button for my trip: ",
        refresh: 720,
        style: json!({ "theme": "sunset", "texture": "grain" }),
        state: json!({}),
        sources: json!({ "trip": { "kind": "static", "value": trip } }),
        actions: json!({ "checkIn": { "kind": "open", "url": "https://www.google.com/travel/flights" } }),
        small,
        medium,
        large,
        sample: json!({ "trip": trip }),
    })
}

// Sprint status

fn sprint_status() -> Template {
    let sprint = json!({
        "name": "Sprint 42", "done": 18, "total": 30, "progress": 0.6, "daysLeft": 4,
        "burndown": [30, 29, 27, 26, 24, 21, 19, 16, 12],
        "items": [
            { "title": "Sign in with passkeys", "state": "In review", "color": "#F5B83D" },
            { "title": "Widget gallery", "state": "In progress", "color": "#7DD3FC" },
            { "title": "Offline cache for threads", "state": "In progress", "color": "#7DD3FC" },
            { "title": "Crash on rotate in split view", "state": "To do", "color": "#C4B5FD" },
            { "title": "Faster cold start", "state": "To do", "color": "#C4B5FD" }
        ]
    });
    let ring = |size: f64, font: f64| {
        n(
            "ring",
            json!({ "value": "{{data.sprint.progress}}", "total": 1, "lineWidth": (size / 9.0).round(), "width": size, "height": size }),
            vec![text(
                "{{data.sprint.progress | percent}}",
                json!({ "font": font, "weight": "bold", "design": "rounded", "monospacedDigit": true, "tracking": -0.5 }),
            )],
        )
    };
    let left = || {
        text(
            "{{data.sprint.daysLeft}} days left",
            json!({ "font": 13, "weight": "semibold", "color": "tint", "lineLimit": 1 }),
        )
    };
    let chart = |h: f64| {
        n(
            "chart",
            json!({ "data": "{{data.sprint.burndown}}", "kind": "line", "mark": "last", "goal": 15, "lineWidth": 3, "height": h, "maxWidth": "infinity" }),
            vec![],
        )
    };
    let item = hstack(
        json!({ "height": 36, "spacing": 8 }),
        vec![
            n(
                "shape",
                json!({ "shape": "circle", "fill": "{{item.color}}", "width": 8, "height": 8 }),
                vec![],
            ),
            text(
                "{{item.title}}",
                json!({ "font": 15, "weight": "medium", "lineLimit": 1, "maxWidth": "infinity", "frameAlign": "leading" }),
            ),
            detail("{{item.state}}"),
        ],
    );
    let small = root(vec![
        eyebrow("{{data.sprint.name}}"),
        spacer(),
        hstack(json!({}), vec![spacer(), ring(80.0, 22.0), spacer()]),
        spacer(),
        hstack(json!({}), vec![spacer(), left(), spacer()]),
    ]);
    let medium = row(
        16.0,
        vec![
            vstack(
                json!({ "align": "leading", "spacing": 8, "width": 96, "maxHeight": "infinity", "frameAlign": "topLeading" }),
                vec![eyebrow("{{data.sprint.name}}"), ring(84.0, 22.0), left()],
            ),
            column(
                None,
                vec![
                    hstack(
                        json!({ "align": "firstTextBaseline", "spacing": 4 }),
                        vec![
                            stat("{{data.sprint.done}}", 28.0),
                            detail("of {{data.sprint.total}} points"),
                        ],
                    ),
                    spacer(),
                    chart(84.0),
                ],
            ),
        ],
    );
    let large = root(vec![
        hstack(
            json!({ "spacing": 16 }),
            vec![
                ring(88.0, 22.0),
                vstack(
                    json!({ "align": "leading", "spacing": 2 }),
                    vec![
                        eyebrow("{{data.sprint.name}}"),
                        hstack(
                            json!({ "align": "firstTextBaseline", "spacing": 4 }),
                            vec![
                                hero("{{data.sprint.done}}", 48.0),
                                detail("of {{data.sprint.total}} points"),
                            ],
                        ),
                        left(),
                    ],
                ),
            ],
        ),
        gap(8.0),
        chart(64.0),
        gap(8.0),
        n(
            "list",
            json!({ "id": "items", "items": "{{data.sprint.items}}", "item": item, "limit": 4, "spacing": 0, "dividers": true }),
            vec![],
        ),
    ]);
    build(Parts {
        id: "sprint-status",
        name: "Sprint status",
        description: "Points done, days left, what is open.",
        prompt: "Make me a sprint status widget from my issue tracker (for example `gh issue list` or Linear): ",
        refresh: 60,
        style: json!({ "theme": "grape", "texture": "grain" }),
        state: json!({}),
        sources: json!({ "sprint": { "kind": "static", "value": sprint } }),
        actions: json!({}),
        small,
        medium,
        large,
        sample: json!({ "sprint": sprint }),
    })
}

// Workout today

fn workout_today() -> Template {
    let plan = json!({ "title": "Upper body", "minutes": 40, "moves": 5, "items": ["Push-ups 3 x 15", "Rows 3 x 12", "Plank 3 x 45 s", "Dips 3 x 10", "Band pull-aparts 2 x 20"] });
    let done_button = || {
        n(
            "zstack",
            json!({ "height": 36 }),
            vec![
                n(
                    "button",
                    json!({ "action": "done", "label": "Done", "symbol": "checkmark", "style": "prominent", "height": 36, "maxWidth": "infinity", "unless": "{{state.done}}" }),
                    vec![],
                ),
                n(
                    "button",
                    json!({ "action": "done", "label": "Done today", "symbol": "checkmark.circle.fill", "style": "bordered", "height": 36, "maxWidth": "infinity", "when": "{{state.done}}" }),
                    vec![],
                ),
            ],
        )
    };
    let title = || {
        text(
            "{{data.plan.title}}",
            json!({ "font": 22, "weight": "bold", "lineLimit": 1, "minScale": 0.8, "tracking": -0.5 }),
        )
    };
    let meta = || detail("{{data.plan.minutes}} min, {{data.plan.moves}} moves");
    let badge = || {
        n(
            "symbol",
            json!({ "name": "figure.strengthtraining.traditional", "font": 20, "color": "tint", "rendering": "hierarchical", "width": 40, "height": 40, "background": "surface", "cornerRadius": 12 }),
            vec![],
        )
    };
    let item = |h: f64| {
        hstack(
            json!({ "height": h, "spacing": 8 }),
            vec![
                symbol(
                    "circle",
                    15.0,
                    json!({ "color": "ink2", "unless": "{{state.done}}" }),
                ),
                symbol(
                    "checkmark.circle.fill",
                    15.0,
                    json!({ "color": "tint", "when": "{{state.done}}" }),
                ),
                text(
                    "{{item}}",
                    json!({ "font": 15, "weight": "medium", "lineLimit": 1 }),
                ),
            ],
        )
    };
    let small = root(vec![
        hstack(
            json!({ "align": "top" }),
            vec![eyebrow("Today"), spacer(), badge()],
        ),
        spacer(),
        title(),
        meta(),
        gap(8.0),
        done_button(),
    ]);
    let medium = row(
        16.0,
        vec![
            column(
                Some(132.0),
                vec![
                    eyebrow("Workout today"),
                    title(),
                    meta(),
                    spacer(),
                    done_button(),
                ],
            ),
            column(
                None,
                vec![
                    n(
                        "list",
                        json!({ "id": "items", "items": "{{data.plan.items}}", "item": item(28.0), "limit": 4, "spacing": 4 }),
                        vec![],
                    ),
                    spacer(),
                ],
            ),
        ],
    );
    let large = root(vec![
        hstack(
            json!({ "spacing": 12 }),
            vec![
                badge(),
                vstack(
                    json!({ "align": "leading", "spacing": 0 }),
                    vec![eyebrow("Workout today"), title(), meta()],
                ),
            ],
        ),
        gap(12.0),
        n(
            "list",
            json!({ "id": "items", "items": "{{data.plan.items}}", "item": item(40.0), "limit": 6, "spacing": 0, "dividers": true }),
            vec![],
        ),
        spacer(),
        done_button(),
    ]);
    build(Parts {
        id: "workout-today",
        name: "Workout today",
        description: "Today's moves, with Done.",
        prompt: "Make me a workout widget with today's exercises and a Done button. My plan: ",
        refresh: 720,
        style: json!({ "theme": "lime" }),
        state: json!({ "done": false }),
        sources: json!({ "plan": { "kind": "static", "value": plan } }),
        actions: json!({ "done": { "kind": "toggle", "key": "done" } }),
        small,
        medium,
        large,
        sample: json!({ "plan": plan }),
    })
}

// Water

fn water() -> Template {
    let ring = |size: f64, font: f64| {
        n(
            "ring",
            json!({ "value": "{{state.glasses}}", "total": 8, "lineWidth": (size / 9.0).round(), "width": size, "height": size }),
            vec![
                text(
                    "{{state.glasses}}",
                    json!({ "font": font, "weight": "bold", "design": "rounded", "monospacedDigit": true, "tracking": -1 }),
                ),
                text(
                    "of 8",
                    json!({ "font": 11, "weight": "semibold", "color": "ink2" }),
                ),
            ],
        )
    };
    let more = |w: f64, h: f64, label: Option<&str>| {
        let mut p = json!({ "action": "more", "symbol": "plus", "style": "prominent", "height": h, "accessibilityLabel": "One more glass" });
        if w > 0.0 {
            p["width"] = json!(w);
        } else {
            p["maxWidth"] = json!("infinity");
        }
        if let Some(l) = label {
            p["label"] = json!(l);
        }
        n("button", p, vec![])
    };
    let less = |s: f64| {
        n(
            "button",
            json!({ "action": "less", "symbol": "minus", "style": "circle", "width": s, "height": s, "accessibilityLabel": "One glass less" }),
            vec![],
        )
    };
    let small = root(vec![
        hstack(
            json!({}),
            vec![
                eyebrow("Water"),
                spacer(),
                symbol("drop.fill", 15.0, json!({ "color": "tint" })),
            ],
        ),
        spacer(),
        hstack(
            json!({ "spacing": 12 }),
            vec![
                ring(76.0, 26.0),
                vstack(
                    json!({ "spacing": 8 }),
                    vec![more(44.0, 36.0, None), less(36.0)],
                ),
            ],
        ),
        spacer(),
    ]);
    let medium = row(
        20.0,
        vec![
            ring(112.0, 36.0),
            vstack(
                json!({ "align": "leading", "spacing": 2, "maxWidth": "infinity", "maxHeight": "infinity", "frameAlign": "leading" }),
                vec![
                    eyebrow("Water today"),
                    text(
                        "Stay hydrated",
                        json!({ "font": 22, "weight": "bold", "lineLimit": 1, "tracking": -0.5 }),
                    ),
                    detail("8 glasses, 250 ml each"),
                    spacer(),
                    hstack(
                        json!({ "spacing": 8 }),
                        vec![less(40.0), more(0.0, 40.0, None)],
                    ),
                ],
            ),
        ],
    );
    let large = root(vec![
        eyebrow("Water today"),
        spacer(),
        hstack(json!({}), vec![spacer(), ring(176.0, 56.0), spacer()]),
        spacer(),
        hstack(
            json!({ "spacing": 8 }),
            vec![
                chip(vec![eyebrow("Goal"), stat("8 glasses", 17.0)]),
                chip(vec![eyebrow("Each"), stat("250 ml", 17.0)]),
            ],
        ),
        gap(12.0),
        hstack(
            json!({ "spacing": 8 }),
            vec![less(44.0), more(0.0, 44.0, Some("Add a glass"))],
        ),
    ]);
    build(Parts {
        id: "water",
        name: "Water",
        description: "Glasses today, plus and minus.",
        prompt: "Make me a water tracking widget with my daily goal: ",
        refresh: 720,
        style: json!({ "theme": "mint" }),
        state: json!({ "glasses": 3 }),
        sources: json!({}),
        actions: json!({
            "more": { "kind": "increment", "key": "glasses", "by": 1, "max": 20 },
            "less": { "kind": "increment", "key": "glasses", "by": -1, "min": 0 }
        }),
        small,
        medium,
        large,
        sample: json!({}),
    })
}

// Unread

fn unread_counts() -> Template {
    let inbox_sample = json!([
        { "title": "Review requested: widget gallery", "repo": "fondation-ultra", "kind": "PullRequest" },
        { "title": "CI failed on main", "repo": "fondation-ultra", "kind": "CheckSuite" },
        { "title": "New issue: sync drops a chat", "repo": "fondation-ultra", "kind": "Issue" },
        { "title": "Release 0.9 is out", "repo": "swift-format", "kind": "Release" },
        { "title": "Mentioned you in a discussion", "repo": "fondation", "kind": "Discussion" },
        { "title": "Dependabot: bump tokio", "repo": "fondation-ultra", "kind": "PullRequest" },
        { "title": "Approved your pull request", "repo": "notes", "kind": "PullRequest" }
    ]);
    let icon_button = |action: &str, symbol_name: &str, label: &str| {
        n(
            "button",
            json!({ "action": action, "symbol": symbol_name, "style": "circle", "width": 32, "height": 32, "color": "ink2", "accessibilityLabel": label }),
            vec![],
        )
    };
    let header = |count_size: f64| {
        hstack(
            json!({ "spacing": 8, "height": 40 }),
            vec![
                hstack(
                    json!({ "align": "firstTextBaseline", "spacing": 4 }),
                    vec![hero("{{data.inbox | count}}", count_size), unit("unread")],
                ),
                spacer(),
                icon_button("prev", "chevron.up", "Previous page"),
                icon_button("next", "chevron.down", "Next page"),
                icon_button("refresh", "arrow.clockwise", "Refresh"),
            ],
        )
    };
    let item = |h: f64| {
        n(
            "link",
            json!({ "url": "https://github.com/notifications" }),
            vec![hstack(
                json!({ "spacing": 12, "height": h, "maxWidth": "infinity", "frameAlign": "leading" }),
                vec![
                    n(
                        "symbol",
                        json!({ "name": "bell.badge.fill", "font": 13, "color": "tint", "width": 28, "height": 28, "background": "surface", "cornerRadius": 8 }),
                        vec![],
                    ),
                    vstack(
                        json!({ "align": "leading", "spacing": 0, "maxWidth": "infinity", "frameAlign": "leading" }),
                        vec![
                            text(
                                "{{item.title}}",
                                json!({ "font": 15, "weight": "semibold", "lineLimit": 1 }),
                            ),
                            detail("{{item.repo}}"),
                        ],
                    ),
                ],
            )],
        )
    };
    let list = |limit: u32, h: f64| {
        n(
            "list",
            json!({ "id": "inbox", "items": "{{data.inbox}}", "item": item(h), "limit": limit, "spacing": 0, "dividers": true, "empty": "All caught up" }),
            vec![],
        )
    };
    let mini = |symbol_name: &str, label: &str, value: &str| {
        hstack(
            json!({ "spacing": 8, "height": 24 }),
            vec![
                symbol(symbol_name, 13.0, json!({ "color": "tint", "width": 16 })),
                detail(label),
                spacer(),
                stat(value, 15.0),
            ],
        )
    };
    let small = root(vec![
        hstack(
            json!({}),
            vec![
                eyebrow("Unread"),
                spacer(),
                icon_button("refresh", "arrow.clockwise", "Refresh"),
            ],
        ),
        hero("{{data.inbox | count}}", 52.0),
        spacer(),
        mini("bell.badge.fill", "GitHub", "{{data.inbox | count}}"),
        mini("sparkles", "Agents", "{{data.agents.waiting}}"),
    ]);
    let medium = root(vec![header(28.0), gap(4.0), list(2, 44.0), spacer()]);
    let large = root(vec![
        header(34.0),
        gap(8.0),
        list(5, 52.0),
        spacer(),
        n(
            "link",
            json!({ "url": "fondation://new" }),
            vec![chip(vec![hstack(
                json!({ "spacing": 8 }),
                vec![
                    symbol("sparkles", 13.0, json!({ "color": "tint" })),
                    text(
                        "Agents: {{data.agents.waiting}} waiting, {{data.agents.running}} running",
                        json!({ "font": 13, "weight": "semibold", "lineLimit": 1 }),
                    ),
                ],
            )])],
        ),
    ]);
    build(Parts {
        id: "unread-counts",
        name: "Unread",
        description: "What waits for you, page by page.",
        prompt: "Make me an unread widget for my inbox (Gmail, Slack or GitHub, through a CLI I have): ",
        refresh: 15,
        style: json!({ "theme": "paper" }),
        state: json!({}),
        sources: json!({
            "inbox": { "kind": "command", "command": "gh api notifications --jq '[.[] | {title: .subject.title, repo: .repository.name, kind: .subject.type}]'", "timeoutSeconds": 20 },
            "agents": { "kind": "fondation", "query": "threads" }
        }),
        actions: json!({
            "next": { "kind": "page", "list": "inbox", "by": 1 },
            "prev": { "kind": "page", "list": "inbox", "by": -1 },
            "refresh": { "kind": "refresh" }
        }),
        small,
        medium,
        large,
        sample: json!({ "inbox": inbox_sample, "agents": { "running": 2, "waiting": 1, "failed": 0, "total": 3, "items": [] } }),
    })
}

// Agents

fn agents() -> Template {
    let item = n(
        "link",
        json!({ "url": "{{item.url}}" }),
        vec![hstack(
            json!({ "height": 36, "spacing": 8 }),
            vec![
                n(
                    "shape",
                    json!({ "shape": "circle", "fill": "tint", "width": 8, "height": 8 }),
                    vec![],
                ),
                text(
                    "{{item.title}}",
                    json!({ "font": 15, "weight": "medium", "lineLimit": 1, "maxWidth": "infinity", "frameAlign": "leading" }),
                ),
                detail("{{item.state}}"),
            ],
        )],
    );
    let count = |big: f64| {
        hstack(
            json!({ "align": "firstTextBaseline", "spacing": 4 }),
            vec![hero("{{data.agents.running}}", big), unit("running")],
        )
    };
    let waiting = || {
        text(
            "{{data.agents.waiting}} waiting",
            json!({ "font": 13, "weight": "semibold", "color": "tint", "lineLimit": 1, "padding": { "horizontal": 8, "vertical": 4 }, "background": "surface", "cornerRadius": 8 }),
        )
    };
    let list = |limit: u32| {
        n(
            "list",
            json!({ "id": "agents", "items": "{{data.agents.items}}", "item": item.clone(), "limit": limit, "spacing": 0, "dividers": true, "empty": "No agent at work" }),
            vec![],
        )
    };
    let small = root(vec![
        hstack(
            json!({}),
            vec![
                eyebrow("Agents"),
                spacer(),
                symbol("sparkles", 15.0, json!({ "color": "tint" })),
            ],
        ),
        spacer(),
        count(52.0),
        gap(4.0),
        waiting(),
    ]);
    let medium = row(
        16.0,
        vec![
            column(
                Some(116.0),
                vec![
                    eyebrow("Agents"),
                    spacer(),
                    count(48.0),
                    gap(4.0),
                    waiting(),
                ],
            ),
            column(None, vec![list(3), spacer()]),
        ],
    );
    let large = root(vec![
        eyebrow("Agents at work"),
        count(64.0),
        gap(12.0),
        hstack(
            json!({ "spacing": 8 }),
            vec![
                chip(vec![
                    eyebrow("Waiting"),
                    stat("{{data.agents.waiting}}", 20.0),
                ]),
                chip(vec![
                    eyebrow("Failed"),
                    stat("{{data.agents.failed}}", 20.0),
                ]),
                chip(vec![eyebrow("Total"), stat("{{data.agents.total}}", 20.0)]),
            ],
        ),
        gap(12.0),
        list(5),
        spacer(),
    ]);
    let sample = json!({ "running": 2, "waiting": 1, "failed": 0, "total": 3, "items": [
        { "title": "Widget gallery", "state": "Waiting", "url": "fondation://new" },
        { "title": "Fix sync of settled chats", "state": "Running", "url": "fondation://new" },
        { "title": "Release notes 0.9", "state": "Running", "url": "fondation://new" }
    ] });
    build(Parts {
        id: "agents-at-work",
        name: "Agents at work",
        description: "Fondation agents running and waiting.",
        prompt: "Change my agents widget: ",
        refresh: 15,
        style: json!({ "theme": "graphite", "texture": "grain" }),
        state: json!({}),
        sources: json!({ "agents": { "kind": "fondation", "query": "threads" } }),
        actions: json!({}),
        small,
        medium,
        large,
        sample: json!({ "agents": sample }),
    })
}

/// The gallery, in display order.
pub fn all() -> Vec<Template> {
    vec![
        world_clocks(),
        weather(),
        tide_chart(),
        trip_countdown(),
        sprint_status(),
        workout_today(),
        water(),
        unread_counts(),
        agents(),
    ]
}

pub fn find(id: &str) -> Option<Template> {
    all().into_iter().find(|t| t.id == id)
}

pub fn to_json(t: &Template) -> Value {
    json!({ "id": t.id, "name": t.widget.name, "description": t.widget.description, "prompt": t.prompt, "widget": t.widget })
}
