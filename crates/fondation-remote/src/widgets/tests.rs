use serde_json::{Map, Value, json};

use super::resolve::{After, FondationData, apply_action, parse_output, read_source, shape};
use super::spec::{Widget, validate};
use super::{WidgetStore, templates};

fn minimal() -> Widget {
    Widget::from_value(json!({
        "name": "Water",
        "state": { "glasses": 0 },
        "actions": { "drink": { "kind": "increment", "key": "glasses" } },
        "layouts": { "small": { "type": "vstack", "children": [
            { "type": "text", "text": "{{state.glasses}} glasses" },
            { "type": "button", "action": "drink", "label": "Drink" }
        ] } }
    }))
    .unwrap()
}

#[test]
fn every_template_is_valid() {
    let all = templates::all();
    assert_eq!(all.len(), 9);
    for t in all {
        let theme = t.widget.style.get("theme").and_then(|v| v.as_str());
        assert!(
            theme.is_some_and(|th| super::spec::THEMES.contains(&th)),
            "{} has no known theme",
            t.id
        );
        let errors = validate(&t.widget);
        assert!(errors.is_empty(), "{}: {errors:?}", t.id);
        for f in ["small", "medium", "large"] {
            assert!(t.widget.layouts.contains_key(f), "{} has no {f}", t.id);
        }
    }
}

#[test]
fn minimal_widget_is_valid() {
    assert!(validate(&minimal()).is_empty());
}

#[test]
fn validation_names_each_problem() {
    let w = Widget::from_value(json!({
        "name": "",
        "refreshMinutes": 1,
        "style": { "background": "not a color", "glow": "red" },
        "sources": { "a": { "kind": "ftp" }, "b": { "kind": "http", "url": "file:///etc" } },
        "actions": { "x": { "kind": "set" } },
        "layouts": {
            "small": { "type": "vstack", "children": [
                { "type": "marquee" },
                { "type": "button", "action": "missing", "label": "Go" },
                { "type": "list", "items": "{{data.a}}" },
                { "type": "text" }
            ] },
            "huge": { "type": "text", "text": "x" }
        }
    }))
    .unwrap();
    let errors = validate(&w).join("\n");
    for needle in [
        "name:",
        "refreshMinutes",
        "style.background",
        "style.glow",
        "sources.a: unknown kind",
        "sources.b: http needs",
        "actions.x: set needs",
        "unknown type \"marquee\"",
        "button action \"missing\"",
        "list needs an \"item\"",
        "text needs \"text\"",
        "layouts.huge",
    ] {
        assert!(errors.contains(needle), "missing {needle} in\n{errors}");
    }
}

#[test]
fn too_many_nodes_is_refused() {
    let children: Vec<Value> = (0..200)
        .map(|i| json!({ "type": "text", "text": format!("{i}") }))
        .collect();
    let w = Widget::from_value(json!({ "name": "Big", "layouts": { "large": { "type": "vstack", "children": children } } })).unwrap();
    assert!(validate(&w).iter().any(|e| e.contains("nodes, at most")));
}

#[test]
fn colors() {
    use super::spec::valid_color;
    assert!(valid_color(&json!("#AABBCC")));
    assert!(valid_color(&json!("#AABBCC80")));
    assert!(valid_color(&json!("tint")));
    assert!(valid_color(&json!({ "light": "#FFFFFF", "dark": "black" })));
    assert!(!valid_color(&json!("#ABC")));
    assert!(!valid_color(&json!({ "light": "#FFFFFF" })));
}

#[test]
fn actions_change_state() {
    let initial: Map<String, Value> = json!({ "done": false, "n": 2 })
        .as_object()
        .cloned()
        .unwrap();
    let mut s = initial.clone();
    apply_action(
        &mut s,
        &initial,
        &json!({ "kind": "toggle", "key": "done" }),
    )
    .unwrap();
    assert_eq!(s["done"], json!(true));
    apply_action(
        &mut s,
        &initial,
        &json!({ "kind": "increment", "key": "n", "by": 3 }),
    )
    .unwrap();
    assert_eq!(s["n"], json!(5));
    apply_action(
        &mut s,
        &initial,
        &json!({ "kind": "increment", "key": "n", "by": 0.5 }),
    )
    .unwrap();
    assert_eq!(s["n"], json!(5.5));
    apply_action(
        &mut s,
        &initial,
        &json!({ "kind": "page", "list": "inbox", "by": -1 }),
    )
    .unwrap();
    assert_eq!(s["page.inbox"], json!(0));
    apply_action(
        &mut s,
        &initial,
        &json!({ "kind": "page", "list": "inbox" }),
    )
    .unwrap();
    assert_eq!(s["page.inbox"], json!(1));
    apply_action(
        &mut s,
        &initial,
        &json!({ "kind": "set", "key": "label", "value": "hi" }),
    )
    .unwrap();
    assert_eq!(s["label"], json!("hi"));
    apply_action(&mut s, &initial, &json!({ "kind": "reset" })).unwrap();
    assert_eq!(s, initial);
    assert_eq!(
        apply_action(&mut s, &initial, &json!({ "kind": "refresh" })).unwrap(),
        After::Refresh
    );
    assert!(matches!(
        apply_action(
            &mut s,
            &initial,
            &json!({ "kind": "command", "command": "true" })
        )
        .unwrap(),
        After::Command { refresh: true, .. }
    ));
}

#[test]
fn shaping_picks_plucks_and_limits() {
    let body = json!({ "predictions": [ { "t": "00:00", "v": "1.5" }, { "t": "01:00", "v": "2" }, { "t": "02:00", "v": "x" } ] });
    let v = shape(
        body.clone(),
        &json!({ "pointer": "/predictions", "pluck": "v", "limit": 2 }),
    )
    .unwrap();
    assert_eq!(v, json!([1.5, 2.0]));
    assert!(shape(body, &json!({ "pointer": "/nope" })).is_err());
    assert_eq!(parse_output(" 42\n"), json!(42));
    assert_eq!(parse_output("hello\n"), json!("hello"));
}

#[tokio::test]
async fn command_and_static_sources() {
    let data = FondationData {
        threads: json!({ "running": 1 }),
        usage: Value::Null,
    };
    // PowerShell on Windows.
    let (print, fail) = if cfg!(windows) {
        (
            "Write-Output '{\"unread\": [1,2,3]}'",
            "[Console]::Error.WriteLine('nope'); exit 3",
        )
    } else {
        ("printf '{\"unread\": [1,2,3]}'", "echo nope >&2; exit 3")
    };
    let v = read_source(
        &json!({ "kind": "command", "command": print, "pointer": "/unread" }),
        &data,
    )
    .await
    .unwrap();
    assert_eq!(v, json!([1, 2, 3]));
    let err = read_source(&json!({ "kind": "command", "command": fail }), &data)
        .await
        .unwrap_err();
    assert!(err.contains("exit 3") && err.contains("nope"), "{err}");
    let v = read_source(&json!({ "kind": "static", "value": { "a": 1 } }), &data)
        .await
        .unwrap();
    assert_eq!(v, json!({ "a": 1 }));
    let v = read_source(&json!({ "kind": "fondation", "query": "threads" }), &data)
        .await
        .unwrap();
    assert_eq!(v["running"], json!(1));
}

#[tokio::test]
async fn failing_source_keeps_last_value() {
    let mut w = minimal();
    w.sources.insert(
        "n".into(),
        json!({ "kind": "command", "command": "exit 1" }),
    );
    w.resolved.data.insert("n".into(), json!(7));
    super::resolve::resolve_all(&mut w, &FondationData::default(), 5).await;
    assert_eq!(w.resolved.data["n"], json!(7));
    assert!(w.resolved.errors.contains_key("n"));
    assert_eq!(w.resolved.updated_at_ms, 5);
}

#[test]
fn store_creates_replaces_and_keeps_taps() {
    let dir = tempfile::tempdir().unwrap();
    let store = WidgetStore::open(dir.path());
    let saved = store.save(minimal(), 10).unwrap();
    assert!(saved.id.starts_with("wgt_"));
    assert_eq!(store.version(), 1);
    store.update(&saved.id, |w| {
        w.live_state.insert("glasses".into(), json!(3));
    });
    // Same initial value: the taps stay.
    let mut edit = minimal();
    edit.id = saved.id.clone();
    edit.name = "Water today".into();
    let edited = store.save(edit, 20).unwrap();
    assert_eq!(edited.created_at_ms, 10);
    assert_eq!(edited.live_state["glasses"], json!(3));
    assert_eq!(edited.effective_state()["glasses"], json!(3));
    // New initial value: reset.
    let mut edit = minimal();
    edit.id = saved.id.clone();
    edit.state.insert("glasses".into(), json!(1));
    let edited = store.save(edit, 30).unwrap();
    assert!(edited.live_state.is_empty());
    // Persisted and reloaded.
    let again = WidgetStore::open(dir.path());
    assert_eq!(again.list().len(), 1);
    assert_eq!(again.get(&saved.id).unwrap().state["glasses"], json!(1));
    assert!(again.delete(&saved.id));
    assert!(again.list().is_empty());
    // Invalid: refused with errors, nothing saved.
    let mut bad = minimal();
    bad.layouts.clear();
    assert!(again.save(bad, 40).is_err());
    assert!(again.list().is_empty());
}

#[test]
fn caller_cannot_forge_resolved_data() {
    let dir = tempfile::tempdir().unwrap();
    let store = WidgetStore::open(dir.path());
    let mut w = minimal();
    w.resolved.data.insert("fake".into(), json!(1));
    let saved = store.save(w, 1).unwrap();
    assert!(saved.resolved.data.is_empty());
}

#[tokio::test]
async fn mcp_lists_tools_and_explains_spec() {
    let tools = super::mcp::tool_list();
    let names: Vec<&str> = tools
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|t| t["name"].as_str())
        .collect();
    assert_eq!(
        names,
        [
            "widget_spec",
            "widget_templates",
            "widget_list",
            "widget_get",
            "widget_preview",
            "widget_save",
            "widget_delete"
        ]
    );
    assert!(super::spec::SPEC_TEXT.contains("## Nodes"));
    assert!(!super::spec::SPEC_TEXT.contains('\u{2014}'));
    // PowerShell only where a command runs in it.
    let on_a_mac = super::spec::SPEC_TEXT.contains("on the Mac");
    assert_eq!(on_a_mac, !cfg!(windows));
    let powershell = super::spec::SPEC_TEXT.contains("PowerShell");
    assert_eq!(powershell, cfg!(windows));
    let s = super::mcp::session_for(4100, "t1");
    assert_eq!(s.servers[0].url, "http://127.0.0.1:4100/mcp/widgets/t1");
}

#[test]
fn increment_stays_within_min_and_max() {
    let initial: Map<String, Value> = json!({ "glasses": 1 }).as_object().cloned().unwrap();
    let mut s = initial.clone();
    let less = json!({ "kind": "increment", "key": "glasses", "by": -1, "min": 0 });
    let more = json!({ "kind": "increment", "key": "glasses", "by": 5, "max": 8 });
    apply_action(&mut s, &initial, &less).unwrap();
    apply_action(&mut s, &initial, &less).unwrap();
    assert_eq!(s["glasses"], json!(0));
    apply_action(&mut s, &initial, &more).unwrap();
    apply_action(&mut s, &initial, &more).unwrap();
    assert_eq!(s["glasses"], json!(8));
}

/// A command source past its time limit is killed with what it started (Windows).
#[cfg(windows)]
#[tokio::test]
async fn command_source_timeout_kills_the_tree_windows() {
    let dir = tempfile::tempdir().unwrap();
    let pid_file = dir.path().join("grandchild.pid");
    let command = format!(
        "$p = Start-Process -PassThru -WindowStyle Hidden ping.exe -ArgumentList '-n','60','127.0.0.1'\nSet-Content -LiteralPath '{}' $p.Id\nStart-Sleep 60",
        pid_file.display()
    );
    let err = super::resolve::run_command(&command, None, 3)
        .await
        .unwrap_err();
    assert!(err.contains("timed out"), "{err}");
    let pid: u32 = std::fs::read_to_string(&pid_file)
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    let t0 = std::time::Instant::now();
    while fondation_platform::process::live_image(pid).is_some() {
        assert!(t0.elapsed().as_secs() < 10, "grandchild {pid} survived");
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
}
