//! `CustomWidgetModelTests`, `FondationWidgetPresentationTests`, the live tile lines of
//! `FStatusTests` and the day lines of `DataVisualsTests`; the others are written from the
//! renderer.

use chrono::{TimeZone, Timelike, Utc};
use serde_json::{Map, Value, json};

use super::bindings::{Context, filter, text};
use super::custom::{List, schedule};
use super::look::*;
use super::model::*;
use super::snapshot::*;
use super::tiles::*;
use super::tree::*;
use crate::logic::calls::testing::Script;
use crate::logic::clock::{LocalClock, utc};

/// 2027-01-15 08:00 UTC.
fn clock() -> LocalClock {
    utc(2027, 1, 15, 8, 0)
}

fn read(v: Value) -> Widget {
    serde_json::from_value(v).unwrap()
}

fn inbox() -> Widget {
    read(
        json!({"id":"wgt_1","name":"Inbox","state":{"done":false,"n":2},"liveState":{"n":5},
     "actions":{"done":{"kind":"toggle","key":"done"},"more":{"kind":"increment","key":"n","by":2},
                "next":{"kind":"page","list":"inbox"},"prev":{"kind":"page","list":"inbox","by":-1},
                "reset":{"kind":"reset"},"refresh":{"kind":"refresh"}},
     "layouts":{"medium":{"type":"text","text":"hi"}},
     "resolved":{"data":{"inbox":[{"title":"A"},{"title":"B"},{"title":"C"}],"tide":["1.5",2,3.25],
                 "trip":{"date":"2027-01-11T09:00:00Z","city":"Lisbon"}},"errors":{},"updatedAtMs":1}}),
    )
}

#[test]
fn missing_fields_have_defaults() {
    let w = read(json!({"name":"X","layouts":{}}));
    assert_eq!((w.refresh_minutes, w.id.as_str()), (30, ""));
    assert!(w.resolved.data.is_empty());
}

#[test]
fn a_layout_falls_back_to_the_closest_size() {
    let w = inbox();
    assert!(w.layout(WidgetFamily::Small).is_some() && w.layout(WidgetFamily::Large).is_some());
    let empty = read(json!({"name":"X","layouts":{}}));
    assert!(empty.layout(WidgetFamily::Small).is_none());
    assert_eq!(tree(&empty, WidgetFamily::Small, clock()).root, None);
}

#[test]
fn bindings_keep_types_and_go_into_texts() {
    let w = inbox();
    let state = w.effective_state();
    let c = Context {
        data: &w.resolved.data,
        state: &state,
        item: None,
        clock: clock(),
    };
    for (binding, value) in [
        ("{{data.inbox | count}}", json!(3)),
        ("{{data.inbox | count}} unread", json!("3 unread")),
        ("{{data.inbox.1.title}}", json!("B")),
        ("{{data.tide | max}} ft", json!("3.25 ft")),
        ("{{data.tide | min}}", json!(1.5)),
        ("{{state.n}}", json!(5)),
        ("{{state.done | not}}", json!(true)),
        ("{{data.missing.deep}}", json!(null)),
        ("plain", json!("plain")),
        ("{{data.tide | sum | fixed1}}", json!("6.8")),
        // Written from the Swift code.
        ("a {{state.n}} b {{open", json!("a 5 b {{open")),
        ("{{data.inbox | last}}", json!({"title": "C"})),
        ("{{data.inbox.9.title}}", json!(null)),
        ("{{}}", json!(null)),
        ("{{state.n | nothing}}", json!(5)),
    ] {
        assert_eq!(c.resolve(&json!(binding)), value, "{binding}");
    }
    let row = json!({"title": "Z"});
    let c = Context {
        item: Some(&row),
        ..c
    };
    assert_eq!(c.resolve(&json!("Re: {{item.title}}")), "Re: Z");
    assert_eq!(c.resolve(&json!(0.42)), 0.42);
}

#[test]
fn filters() {
    let f = |name, v| filter(name, v, clock());
    assert_eq!(f("percent", json!(0.42)), "42%");
    assert_eq!(f("deg", json!(62.6)), "63°");
    assert_eq!(f("weatherSymbol", json!(0)), "sun.max.fill");
    assert_eq!(f("weatherText", json!(63)), "Rain");
    // Written from the Swift code.
    assert_eq!(f("weatherSymbol", json!("?")), "cloud.sun.fill");
    assert_eq!(f("weatherText", json!("?")), Value::Null);
    assert_eq!(f("round", json!("2.5")), 3);
    let at = json!("2027-01-15T15:20:00Z");
    assert_eq!(f("hour", at.clone()), "15");
    let twelve = LocalClock {
        hour24: false,
        ..clock()
    };
    assert_eq!(filter("hour", at, twelve), "3 PM");
}

#[test]
fn days_until_a_date() {
    let trip = json!("2027-01-11T09:00:00Z");
    // In the past: never negative.
    assert_eq!(filter("days", trip.clone(), clock()), 0);
    assert_eq!(filter("days", trip, utc(2027, 1, 8, 0, 0)), 3);
    assert_eq!(filter("days", json!("2027-01-20"), clock()), 5);
}

#[test]
fn buttons_change_the_state_as_the_daemon_does() {
    let mut w = inbox();
    assert!(w.apply("done"));
    assert_eq!(w.effective_state()["done"], true);
    assert!(w.apply("more"));
    assert_eq!(w.effective_state()["n"], 7);
    w.apply("prev");
    assert_eq!(w.effective_state()["page.inbox"], 0);
    w.apply("next");
    assert_eq!(w.effective_state()["page.inbox"], 1);
    assert!(!w.apply("refresh") && !w.apply("missing"));
    w.apply("reset");
    assert!(w.live_state.is_empty());
    assert_eq!(w.effective_state(), w.state);
}

#[test]
fn an_increment_stays_within_its_bounds() {
    let mut w = read(json!({"name":"Water","state":{"glasses":1},"layouts":{},
        "actions":{"less":{"kind":"increment","key":"glasses","by":-1,"min":0},
                   "more":{"kind":"increment","key":"glasses","by":5,"max":8}}}));
    w.apply("less");
    w.apply("less");
    assert_eq!(w.effective_state()["glasses"], 0);
    w.apply("more");
    w.apply("more");
    assert_eq!(w.effective_state()["glasses"], 8);
}

#[test]
fn texts_of_values() {
    assert_eq!(text(&json!(3)), "3");
    assert_eq!(text(&json!(3.0)), "3");
    assert_eq!(text(&json!(2.5)), "2.5");
    assert_eq!(text(&json!(1.0 / 3.0)), "0.33");
    assert_eq!(text(&json!([1, "a"])), "1, a");
}

#[test]
fn a_widget_round_trips() {
    let w = inbox();
    assert_eq!(read(serde_json::to_value(&w).unwrap()), w);
}

// MARK: the tree

fn draw(layout: Value, more: Value) -> WidgetTree {
    let mut w = json!({"id": "w", "layouts": {"medium": layout}});
    for (k, v) in more.as_object().unwrap() {
        w[k] = v.clone();
    }
    tree(&read(w), WidgetFamily::Medium, clock())
}

fn node(layout: Value, more: Value) -> WidgetNode {
    draw(layout, more).root.unwrap()
}

#[test]
fn hidden_and_unknown_nodes_are_gone() {
    let n = node(
        json!({"type": "vstack", "align": "center", "children": [
            {"type": "text", "text": "a", "when": "{{state.on}}"},
            {"type": "text", "text": "b", "unless": "{{state.on}}"},
            {"type": "hologram"},
            {"type": "text", "text": "n {{state.n}}"}]}),
        json!({"state": {"on": true, "n": 2}}),
    );
    let column = WidgetNodeKind::Column {
        align: WidgetSide::Center,
        spacing: None,
    };
    assert_eq!(n.kind, column);
    let texts: Vec<_> = n.children.iter().map(|c| c.kind.clone()).collect();
    let text = |t: &str| WidgetNodeKind::Text { text: t.into() };
    assert_eq!(texts, [text("a"), text("n 2")]);
}

#[test]
fn a_list_pages_and_goes_around() {
    let layout = json!({"type": "list", "id": "in", "items": "{{data.rows}}", "limit": 2,
        "dividers": true, "item": {"type": "text", "text": "{{item.t}}"}});
    let shown = |page: i64| {
        let more = json!({"state": {"page.in": page},
            "resolved": {"data": {"rows": [{"t": "a"}, {"t": "b"}, {"t": "c"}]}}});
        let kinds = node(layout.clone(), more).children;
        kinds
            .into_iter()
            .map(|c| match c.kind {
                WidgetNodeKind::Text { text } => text,
                _ => "-".into(),
            })
            .collect::<String>()
    };
    assert_eq!(
        (shown(0), shown(1), shown(2)),
        ("a-b".into(), "c".into(), "a-b".into())
    );
    let empty = node(json!({"type": "list", "items": "{{data.none}}"}), json!({}));
    assert!(matches!(empty.kind, WidgetNodeKind::Text { text } if text == "Nothing here"));
}

#[test]
fn the_style_of_a_node() {
    let n = node(
        json!({"type": "text", "text": "x", "font": "headline", "design": "rounded",
            "color": "ink2", "padding": {"horizontal": 8, "top": 4}, "maxWidth": "infinity",
            "frameAlign": "trailing", "background": {"linear": ["#FF0000", "tint"]},
            "cornerRadius": 12, "textCase": "uppercase", "monospacedDigit": true}),
        json!({"style": {"theme": "ocean"}}),
    );
    let s = n.style;
    let font = s.font.unwrap();
    assert_eq!((font.size, font.scales), (17.0, true));
    assert_eq!(font.weight, WidgetWeight::Semibold);
    assert_eq!(s.color.unwrap().light, 0xA3FF_FFFF);
    let p = s.padding.unwrap();
    assert_eq!((p.top, p.leading, p.bottom), (4.0, 8.0, 0.0));
    assert!(s.fills_width && s.max_width.is_none() && s.monospaced_digits);
    assert_eq!(s.frame_align, Some(WidgetPlace::Trailing));
    let Some(WidgetFill::Linear { colors, from, .. }) = s.background else {
        panic!("a gradient");
    };
    assert_eq!(
        (colors[0].dark, colors[1].light),
        (0xFFFF_0000, 0xFFB8_F0FF)
    );
    assert_eq!(from, WidgetPlace::Top);
}

#[test]
fn colors_have_names_and_overrides() {
    let style =
        json!({"theme": "paper", "ink": "#11223380", "tint": {"light": "red", "dark": "#00FF00"}});
    let look = Look::new(style.as_object().unwrap());
    assert_eq!(look.name("ink").light, 0x8011_2233);
    assert_eq!(look.name("ink2").dark, 0xA311_2233);
    let tint = look.color(&json!("accent")).unwrap();
    assert_eq!((tint.light, tint.dark), (0xFFFF_3B30, 0xFF00_FF00));
    assert_eq!(look.color(&json!("mauve")), None);
    assert_eq!(look.color(&json!("#12345")), None);
    // A color that names itself has none: the theme answers.
    let own = json!({"theme": "paper", "tint": "tint"});
    let look = Look::new(own.as_object().unwrap());
    assert_eq!(look.name("tint").light, 0xFF25_63EB);
    let none = Map::new();
    assert!(matches!(
        Look::new(&none).ground(),
        WidgetFill::Plain { .. }
    ));
}

#[test]
fn buttons_and_links_open_only_known_addresses() {
    let tap = |url: &str| {
        let n = node(
            json!({"type": "button", "action": "go", "label": "Go"}),
            json!({"actions": {"go": {"kind": "open", "url": url}}}),
        );
        match n.kind {
            WidgetNodeKind::Button { tap, .. } => tap,
            k => panic!("{k:?}"),
        }
    };
    let open = |url: &str| WidgetTap::Open { url: url.into() };
    assert_eq!(tap("https://example.com"), open("https://example.com"));
    assert_eq!(tap("fondation://thread/a"), open("fondation://thread/a"));
    let run = WidgetTap::Action { name: "go".into() };
    assert_eq!(tap("intent://x"), run);
}

#[test]
fn charts_gauges_and_dates() {
    let chart = |more: Value| {
        let mut o = json!({"type": "chart", "data": [1, "2", {"x": "c", "y": 5}, null]});
        for (k, v) in more.as_object().unwrap() {
            o[k] = v.clone();
        }
        match node(o, json!({})).kind {
            WidgetNodeKind::Chart { chart } => chart,
            k => panic!("{k:?}"),
        }
    };
    let bars = chart(json!({"highlight": 1, "mark": "last", "goal": 6}));
    assert_eq!((bars.y_min, bars.y_max), (0.0, 6.0));
    assert_eq!(
        (bars.highlight, bars.mark, bars.points.len()),
        (Some(1), None, 3)
    );
    assert_eq!(bars.points[2].label, "c");
    let line = chart(json!({"kind": "line", "mark": "now"}));
    // 8 of 24 hours over 3 points.
    assert_eq!(line.mark, Some(1));
    assert!((line.y_min - 0.52).abs() < 1e-9 && (line.y_max - 5.48).abs() < 1e-9);

    let g = node(
        json!({"type": "gauge", "value": 15, "max": 20, "min": 10}),
        json!({}),
    );
    assert!(matches!(
        g.kind,
        WidgetNodeKind::Ring {
            fraction: 0.5,
            side: Some(64.0),
            ..
        }
    ));
    let d = node(
        json!({"type": "date", "date": "now", "timeZone": "Asia/Tokyo"}),
        json!({}),
    );
    let expected = WidgetNodeKind::Date {
        at_ms: clock().now_ms,
        style: WidgetDateStyle::Time,
        time_zone: Some("Asia/Tokyo".into()),
    };
    assert_eq!(d.kind, expected);
    let face = widget_clock_face(21, 30);
    assert_eq!(
        (face.hour_angle, face.minute_angle, face.night),
        (285.0, 180.0, true)
    );
}

/// A list of lists cannot take the memory of the widget process.
#[test]
fn a_tree_has_a_limit() {
    let rows: Vec<_> = (0..500).collect();
    let layout = json!({"type": "list", "items": "{{data.r}}", "limit": 500, "item":
        {"type": "list", "items": "{{data.r}}", "limit": 500, "item": {"type": "text", "text": "x"}}});
    let n = node(layout, json!({"resolved": {"data": {"r": rows}}}));
    assert!(n.children.iter().map(|c| c.children.len()).sum::<usize>() < 2_000);
}

#[test]
fn a_clock_is_drawn_each_minute() {
    let of = |layout: Value| {
        let w = read(json!({"refreshMinutes": 1, "layouts": {"small": layout}}));
        schedule(Some(&w), clock())
    };
    let s = of(json!({"type": "date", "date": "now"}));
    assert_eq!(s.draw_at_ms.len(), 61);
    assert_eq!(s.draw_at_ms[1], clock().now_ms + 60_000);
    // Five minutes at least.
    assert_eq!(s.load_at_ms, clock().now_ms + 300_000);
    let s = of(json!({"type": "text", "text": "{{data.d | days}}"}));
    assert_eq!(s.draw_at_ms[1], clock().now_ms + 16 * 3_600_000);
}

// MARK: the list

#[tokio::test]
async fn the_list_stays_on_the_device() {
    let dir = tempfile::tempdir().unwrap();
    let l = List::new(dir.path(), None);
    let c = Script::new([
        (
            "GET /api/widgets",
            200,
            json!({"version": 1, "widgets": [inbox()]}).to_string(),
        ),
        (
            "GET /api/widgets/templates",
            200,
            json!({"templates": []}).to_string(),
        ),
    ]);
    assert!(l.load(&c, true).await);
    c.done();
    // A button shows at once, also without the machine.
    let c = Script::new([("POST /api/widgets/wgt_1/actions/more", 0, String::new())]);
    l.run(&c, "wgt_1", "more").await;
    let again = List::new(dir.path(), None);
    assert_eq!(
        again.read("wgt_1", |w| w.effective_state()["n"].clone()),
        Some(json!(7))
    );

    let c = Script::new([(
        "POST /api/widgets/templates/tides",
        422,
        json!({"errors": ["one", "two"]}).to_string(),
    )]);
    assert_eq!(l.install(&c, "tides").await, None);
    let c = Script::new([("DELETE /api/widgets/wgt_1", 200, String::new())]);
    l.delete(&c, "wgt_1").await;
    assert_eq!(l.read("wgt_1", |_| ()), None);
}

// MARK: limits and agents

const T0: i64 = 1_800_000_000_000;
const MINUTE: i64 = 60_000;

fn usage(reset_in: Option<i64>, accounts: u32) -> WidgetUsage {
    let limit = |id: &str, label: &str, remaining, resets_at| WidgetLimit {
        id: id.into(),
        label: label.into(),
        remaining,
        resets_at,
        accounts: vec![],
    };
    let provider = |name: &str, driver: &str, account_count, windows| WidgetProvider {
        name: name.into(),
        driver: driver.into(),
        account_count,
        windows,
    };
    let five = limit("five_hour", "5h", 40, reset_in.map(|r| T0 + r));
    WidgetUsage {
        checked_at: Some(T0),
        providers: vec![
            provider(
                "Claude",
                "claudeAgent",
                accounts,
                vec![limit("weekly", "Weekly", 80, None), five],
            ),
            provider("Codex", "codex", 1, vec![]),
        ],
    }
}

#[test]
fn fresh_limits_show_the_lowest_first() {
    let v = widget_usage_view(usage(Some(60 * MINUTE), 1), T0 + MINUTE, 4);
    let claude = &v.providers[0];
    assert_eq!(claude.detail, "Subscription remaining");
    assert_eq!(claude.limits[0].text, "5h · 40% left");
    assert_eq!(claude.limits[1].label, "Weekly");
    assert_eq!(v.providers[1].detail, "No limits available");
    assert!(!v.providers[1].has_limits);
    assert_eq!(claude.limits[0].reset, "Next reset");
    assert_eq!(claude.limits[1].reset, "Reset time unavailable");
    let mut past = usage(Some(60 * MINUTE), 1);
    past.checked_at = Some(T0 + 120 * MINUTE);
    let v = widget_usage_view(past, T0 + 120 * MINUTE, 4);
    assert_eq!(v.providers[0].limits[0].reset, "Reset");
}

#[test]
fn limits_expire_after_fifteen_minutes_or_at_a_reset() {
    let at = |reset| widget_usage_view(usage(Some(reset), 1), T0, 4).expires_at_ms;
    assert_eq!(at(60 * MINUTE), Some(T0 + 15 * MINUTE));
    assert_eq!(at(2 * MINUTE), Some(T0 + 2 * MINUTE));
    let stale = widget_usage_view(usage(Some(60 * MINUTE), 1), T0 + 16 * MINUTE, 4);
    assert_eq!(stale.providers[0].detail, "Open Fondation to refresh");
    assert!(stale.providers[0].limits.is_empty() && stale.more.is_none());
}

#[test]
fn pooled_accounts_and_hidden_limits() {
    let v = widget_usage_view(usage(Some(60 * MINUTE), 2), T0, 1);
    assert_eq!(v.providers[0].detail, "2 accounts · pooled");
    assert_eq!(v.more.as_deref(), Some("1 more in Fondation"));
}

#[test]
fn account_names_never_have_an_address() {
    assert_eq!(account_name("Work", Some("a@b.com".into())), "Work");
    assert_eq!(account_name("quinn@example.com", None), "QE");
    assert_eq!(account_name("", None), "Account");
}

/// Written from `MobileWidgetPublisher.usage`.
#[test]
fn the_limits_of_the_machine_are_pooled() {
    let account = |label: &str, used: f64, at: i64, reset: i64| {
        json!({"key": label, "label": label, "observed_at_ms": at, "windows":
            [{"id": "w", "label": "Weekly", "used_percent": used, "resets_at_ms": reset}]})
    };
    let u = widget_usage(
        json!({"pools": [
            {"driver": "claude", "label": "Claude",
             "accounts": [account("a@b.c", 20.0, 9, 50), account("Work", 45.0, 7, 40)]},
            {"driver": "antigravity", "label": "Other", "accounts": []}]})
        .to_string(),
    )
    .unwrap();
    assert_eq!((u.checked_at, u.providers.len()), (Some(7), 1));
    let w = &u.providers[0].windows[0];
    assert_eq!((w.remaining, w.resets_at), (68, Some(40)));
    assert_eq!(w.accounts[0].name, "AB");
    assert_eq!(u.providers[0].driver, "claudeAgent");
    assert_eq!(widget_usage("{}".into()), None);
}

fn thread(id: &str, title: &str, run_kind: &str) -> WidgetThread {
    WidgetThread {
        id: id.into(),
        title: title.into(),
        is_side_chat: false,
        pending_request_kind: None,
        pending_approvals: 0,
        run_kind: run_kind.into(),
        updated_at_ms: T0,
    }
}

#[test]
fn agents_go_out_of_date() {
    let deploy = WidgetThread {
        pending_approvals: 1,
        ..thread("2", "Deploy", "awaiting_approval")
    };
    let old = WidgetThread {
        updated_at_ms: T0 - 11 * MINUTE,
        ..thread("4", "Old", "completed")
    };
    let threads = vec![
        thread("1", "Build", "running"),
        deploy,
        thread("3", "", "completed"),
        old,
    ];
    let a = widget_agents(Some(threads), "Mac".into(), true, T0);
    assert_eq!(a.rows.len(), 3);
    let v = widget_agents_view(Some(a.clone()), T0);
    assert_eq!(
        (v.rows[0].title.as_str(), v.rows[0].text.as_str()),
        ("Deploy", "Needs you")
    );
    assert_eq!(v.rows[1].text, "Working");
    assert_eq!(
        (v.rows[2].title.as_str(), v.summary.as_str()),
        ("Thread", "1 needs you")
    );
    let later = widget_agents_view(Some(a), T0 + 11 * MINUTE);
    assert_eq!(later.summary, "Out of date");
    assert_eq!(later.rows.iter().filter(|r| r.status.is_none()).count(), 2);
    let empty =
        |has| widget_agents_view(Some(widget_agents(None, String::new(), has, T0)), T0).empty;
    assert_eq!(empty(false).unwrap(), "Sign in to Fondation to see agents");
    assert_eq!(empty(true).unwrap(), "Couldn't reach your environment");
}

#[test]
fn a_snapshot_is_written_once() {
    let dir = tempfile::tempdir().unwrap();
    let folder = dir.path().to_str().unwrap().to_string();
    assert_eq!(read_widget_snapshot(folder.clone()), None);
    let s = WidgetSnapshot {
        usage: Some(usage(None, 1)),
        agents: None,
    };
    assert!(keep_widget_snapshot(folder.clone(), s.clone()));
    assert!(!keep_widget_snapshot(folder.clone(), s.clone()));
    assert_eq!(read_widget_snapshot(folder), Some(s));
}

// MARK: tiles

#[test]
fn live_tiles_use_the_shared_words() {
    let t = |p: &str| turn_tile(p.into());
    assert_eq!(t("starting").headline, "Working");
    assert_eq!(t("awaiting_input").headline, "Needs you");
    assert_eq!(
        (t("completed").headline.as_str(), t("completed").is_final),
        ("Done", true)
    );
    assert_eq!(t("awaiting_approval").symbol, "hand.raised.fill");
    // Written from the Swift code.
    let d = dictation_tile_headline;
    assert_eq!(d(DictationTileStatus::Transcribing, 0), "Transcribing…");
    assert_eq!(
        d(DictationTileStatus::Transcribing, 1),
        "Transcribing… 1 segment"
    );
    assert_eq!(
        d(DictationTileStatus::Transcribing, 3),
        "Transcribing… 3 segments"
    );
}

#[test]
fn a_day_cuts_its_spans() {
    let hour = 60 * MINUTE;
    let f = day_span_frame(hour, 3 * hour, 0, 8 * hour).unwrap();
    assert_eq!((f.x, f.width), (0.125, 0.25));
    assert_eq!(
        day_span_frame(-2 * hour, hour / 2, 0, 8 * hour).unwrap().x,
        0.0
    );
    assert_eq!(day_span_frame(8 * hour + 1, 9 * hour, 0, 8 * hour), None);
}

#[test]
fn a_day_has_its_hours() {
    let from = (23 * 60 + 30) * MINUTE;
    let ticks = ticks_in(&Utc, from, from + 8 * 60 * MINUTE, 3);
    let hours: Vec<_> = ticks
        .iter()
        .map(|t| Utc.timestamp_millis_opt(*t).unwrap().hour())
        .collect();
    assert_eq!(hours, [0, 3, 6]);
}
