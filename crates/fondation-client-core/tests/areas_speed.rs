//! Time of the calls the apps make to draw Health, a widget and the terminal, and of the sound of
//! a dictation. Run with `cargo test --release -p fondation-client-core --test areas_speed --
//! --ignored --nocapture`.

mod support;

use std::time::{Duration, Instant};

use fondation_client_core::logic::clock::LocalClock;
use fondation_client_core::logic::health::detail::HealthDetailRange;
use fondation_client_core::logic::health::metrics::HealthMetric;
use fondation_client_core::logic::health::model::HealthModel;
use fondation_client_core::logic::health::texts::HealthPlatform;
use fondation_client_core::logic::terminal::TerminalScreen;
use fondation_client_core::logic::widgets::custom::CustomWidgets;
use serde_json::json;
use support::rig::new_client;

const FRAME: Duration = Duration::from_millis(16);

/// The median of 20 runs.
fn time<O>(name: &str, run: impl Fn(usize) -> O) -> Duration {
    let mut all: Vec<Duration> = (0..20)
        .map(|i| {
            let start = Instant::now();
            std::hint::black_box(run(i));
            start.elapsed()
        })
        .collect();
    all.sort();
    println!("{name}: median {:?}, worst {:?}", all[10], all[19]);
    all[10]
}

#[tokio::test]
#[ignore = "a measure, meaningful in release only"]
async fn views_stay_under_one_frame() {
    let clock = LocalClock {
        now_ms: 1_797_508_800_000,
        utc_offset_min: 60,
        hour24: true,
    };
    let dir = tempfile::tempdir().unwrap();
    // A widget at the limits of the spec: a list of 6 rows of 20 nodes out of 1000 items.
    let row = json!({"type": "hstack", "children": vec![
        json!({"type": "text", "text": "{{item.title | upper}} {{item.n}}", "color": "ink2"}); 20]});
    let items: Vec<_> = (0..1000)
        .map(|i| json!({"title": format!("Item {i}"), "n": i}))
        .collect();
    let widget = json!({"id": "w", "style": {"theme": "ocean"},
        "layouts": {"large": {"type": "list", "items": "{{data.items}}", "item": row}},
        "resolved": {"data": {"items": items}}});
    let kept = json!({"widgets": [widget], "templates": []});
    std::fs::write(dir.path().join("custom-widgets.json"), kept.to_string()).unwrap();
    let (client, ..) = new_client(dir.path());

    // 14 categories, 400 days.
    let platform = HealthPlatform::Android;
    let health = HealthModel::new(client.clone(), platform, Some(clock), None);
    let mut slow = vec![
        time("health page", |_| health.page(clock)),
        time("health detail, a year", |_| {
            health.detail(HealthMetric::Sleep, HealthDetailRange::Year, clock)
        }),
    ];
    let widgets = CustomWidgets::new(client, None);
    let large = fondation_client_core::logic::widgets::model::WidgetFamily::Large;
    slow.push(time("widget of 120 nodes, 1000 items", |_| {
        widgets.draw("w", large, clock).unwrap()
    }));

    // A color change every ten characters.
    let line = "\u{1b}[31mxxxxxxxxx \u{1b}[0myyyyyyyyy ".repeat(10);
    let screen = TerminalScreen::new();
    let snapshot = json!({"cols": 200, "rows": 60, "cursor_row": 1, "cursor_col": 1,
        "lines": vec![line; 60]});
    assert!(screen.apply_snapshot(snapshot.to_string()));
    slow.push(time("terminal view, 200 x 60", |_| screen.view(true)));
    assert!(slow.iter().all(|d| *d < FRAME));
}
