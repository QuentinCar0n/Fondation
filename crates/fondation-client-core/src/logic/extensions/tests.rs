//! The cases of `Extension*Tests`, `ContributionRegistryTests`, `DeclarativeNodeTests`,
//! `JumpspaceContributionsTests` and `ProviderHookStatusTests`.

use std::sync::Arc;

use serde_json::{Value, json};

use super::*;
use crate::logic::notices::app_notice::{AppNotice, AppNoticeKind};
use crate::logic::plan::CallPlan;
use crate::request::RequestMethod;

const LIST: &str = r#"{"extensions":[
 {"id":"dev.fondation.automations","name":"Automations","version":"1.0.0","summary":"Night runs.","tier":"builtin",
  "builtin":true,"removable":false,"enabled":true,"can_toggle":true,"policy":"allowed",
  "permissions":{"filesystem":["~/Notes"],"processes":true,"agent_tools":true},
  "contributes":{"main_page":[{"id":"automations","title":"Automations","platforms":["macos","ios"]}]},"state":"running"},
 {"id":"dev.fondation.jumpspace","name":"Jumpspace","enabled":false,"can_toggle":false,
  "permissions":{"screen_capture":true,"input_injection":true,"network":["lan","relay"]},
  "contributes":{"surface":[{"id":"remote-desktop","title":"Mac screen","platforms":["ios","ipados"]}],
                 "launcher":[{"id":"remote-desktop-header","placement":"chatsHeader"}],
                 "future_kind":[{"id":"x"}]},
  "state":"stopped","extra":1}]}"#;

const ECHO: &str = "dev.fondation.echo";

fn catalog(status: u16, body: &str) -> Arc<ExtensionCatalog> {
    let c = ExtensionCatalog::new();
    c.listed(0, status, body.into());
    c
}

fn with(id: &str, enabled: bool) -> Arc<ExtensionCatalog> {
    catalog(
        200,
        &json!({ "extensions": [{ "id": id, "name": "Echo", "enabled": enabled }] }).to_string(),
    )
}

fn body(p: &CallPlan) -> Value {
    serde_json::from_str(p.body.as_deref().unwrap_or("null")).unwrap()
}

fn on(c: &ExtensionCatalog, id: &str) -> bool {
    c.is_enabled(id.into())
}

#[test]
fn a_list_is_read_with_its_defaults() {
    let c = catalog(200, LIST);
    let v = c.view();
    assert!(v.loaded && v.has_page && v.error.is_none());
    let j = c.info(JUMPSPACE_EXTENSION.into()).unwrap();
    assert_eq!(
        (j.tier.as_str(), j.policy.as_str(), j.version.as_str()),
        ("builtin", "allowed", "")
    );
    assert_eq!(j.permissions.network, ["lan", "relay"]);
    let launcher = &j.contributes.launchers[0];
    assert_eq!(
        (launcher.title.as_str(), launcher.placement.as_deref()),
        ("remote-desktop-header", Some("chatsHeader"))
    );
    let a = c.info(AUTOMATIONS_EXTENSION.into()).unwrap();
    assert!(
        a.permissions.processes
            && a.permissions.agent_tools
            && a.permissions.filesystem == ["~/Notes"]
    );
    assert_eq!(a.contributes.main_pages[0].id, "automations");
    assert!(on(&c, AUTOMATIONS_EXTENSION) && !on(&c, JUMPSPACE_EXTENSION));
    assert_eq!(c.enabled_ids(), [AUTOMATIONS_EXTENSION]);
}

#[test]
fn an_older_machine_has_its_bundled_extensions() {
    for (c, has_page) in [
        (catalog(404, ""), false),
        (catalog(200, r#"{"extensions":[]}"#), true),
    ] {
        assert!(on(&c, JUMPSPACE_EXTENSION) && on(&c, AUTOMATIONS_EXTENSION) && !on(&c, ECHO));
        assert_eq!((c.view().loaded, c.view().has_page), (true, has_page));
        assert_eq!(c.enabled_ids().len(), 2);
    }
    let error = |status, body| catalog(status, body).view().error;
    assert_eq!(
        error(200, r#"{"extensions":[{}]}"#).as_deref(),
        Some("Unreadable extension list.")
    );
    assert_eq!(
        error(0, "").as_deref(),
        Some("The daemon is not reachable.")
    );
    assert_eq!(error(500, "").as_deref(), Some("Request failed (500)."));
}

#[test]
fn another_machine_starts_from_nothing() {
    let c = with(JUMPSPACE_EXTENSION, false);
    let epoch = c.epoch();
    c.reset();
    assert!(c.view() == ExtensionsView::default() && on(&c, JUMPSPACE_EXTENSION));
    c.listed(epoch, 200, LIST.into());
    assert!(!c.view().loaded, "the answer of the machine that was left");
}

#[test]
fn a_switch_applies_the_answer_or_says_why_not() {
    use ExtensionToggleRefusal::*;
    let c = with(AUTOMATIONS_EXTENSION, true);
    let set = |on, status, body: &str| {
        c.toggled(0, AUTOMATIONS_EXTENSION.into(), on, status, body.into())
    };
    assert_eq!(
        set(false, 403, r#"{"error":"extension_toggle_mac_only"}"#),
        Some(MacOnly)
    );
    assert_eq!(set(false, 409, ""), Some(Policy));
    assert_eq!(set(false, 404, ""), Some(Unknown));
    assert_eq!(
        set(false, 500, " \n"),
        Some(Other {
            text: "Request failed (500).".into()
        })
    );
    assert_eq!(
        set(false, 500, "disk full"),
        Some(Other {
            text: "disk full".into()
        })
    );
    assert!(on(&c, AUTOMATIONS_EXTENSION));
    let entry = json!({ "id": AUTOMATIONS_EXTENSION, "name": "Auto", "enabled": false });
    assert_eq!(set(false, 200, &entry.to_string()), None);
    assert!(!on(&c, AUTOMATIONS_EXTENSION) && c.view().extensions[0].name == "Auto");
    assert_eq!(set(true, 200, "?"), None);
    assert!(on(&c, AUTOMATIONS_EXTENSION));
    let wrapped = json!({ "extension": { "id": AUTOMATIONS_EXTENSION, "enabled": false } });
    assert_eq!(set(true, 200, &wrapped.to_string()), None);
    assert!(!on(&c, AUTOMATIONS_EXTENSION));
    let p = extension_toggle_plan(AUTOMATIONS_EXTENSION.into(), false);
    assert_eq!(
        (p.method, p.path.as_str()),
        (
            RequestMethod::Put,
            "/api/extensions/dev.fondation.automations"
        )
    );
    assert_eq!(body(&p), json!({ "enabled": false }));
}

#[test]
fn a_row_says_what_an_extension_may_do() {
    let row = |f: fn(&mut ExtensionInfo)| {
        let mut e = catalog(200, LIST).info(JUMPSPACE_EXTENSION.into()).unwrap();
        e.enabled = true;
        f(&mut e);
        extension_row(e)
    };
    let r = row(|_| ());
    assert_eq!(
        r.permissions,
        [
            "Record the screen",
            "Control the mouse and keyboard",
            "Local network and Connect relay"
        ]
    );
    assert_eq!(r.state_value, "enabled");
    // Another device may turn it off, never on.
    assert!(r.remote_can_turn_off && !r.remote_can_turn_on && r.remote_locked_text.is_none());
    let off = row(|e| e.enabled = false);
    assert!(!off.remote_can_turn_off && !off.remote_can_turn_on);
    assert_eq!(
        off.remote_locked_text.as_deref(),
        Some("Turn this on from the Mac.")
    );
    let direct = row(|e| e.can_toggle = true);
    assert!(direct.remote_can_turn_on && direct.remote_locked_text.is_none());
    let plain = row(|e| e.permissions = ExtensionPermissions::default());
    assert_eq!(plain.permissions_line, "No special permissions");
    assert_eq!(
        plain.remote_locked_text.as_deref(),
        Some("Change this on the Mac.")
    );
    let forced = row(|e| e.policy = "forced_off".into());
    assert!(forced.locked && !forced.remote_can_turn_off);
    assert_eq!(
        forced.policy_reason.as_deref(),
        Some("Turned off by your organization.")
    );
    assert_eq!(
        row(|e| e.state = "tripped".into()).state_line.as_deref(),
        Some("Stopped after repeated crashes")
    );
    let network = row(|e| e.permissions.network = vec!["lan".into(), "example.com".into()]);
    assert_eq!(
        network.permissions[2..],
        ["Local network", "Network: example.com"]
    );
}

// ---- Pieces ----

fn ids(
    kind: PieceKind,
    platform: UiPlatform,
    catalog: Option<Arc<ExtensionCatalog>>,
) -> Vec<String> {
    let all = contributions(kind, platform, catalog, vec![]);
    all.into_iter().map(|c| c.id).collect()
}

#[test]
fn the_pieces_of_the_apps_in_their_order() {
    use PieceKind::*;
    use UiPlatform::*;
    let desktop = [
        "diff", "files", "terminal", "browser", "pr", "linked", "mdevice", "sidechat", "agents",
    ];
    assert_eq!(ids(Surface, Desktop, None), desktop);
    let letters: Vec<_> = contributions(Surface, Desktop, None, vec![]);
    let letters: String = letters
        .into_iter()
        .filter_map(|c| c.shortcut_letter)
        .collect();
    assert_eq!(letters, "DFTRPLMSG");
    let phone = [
        "diff",
        "files",
        "terminal",
        "browser",
        "pr",
        "devices",
        "sideChat",
        "remote-desktop",
    ];
    assert_eq!(ids(Surface, Phone, None), phone);
    let pages = [
        "pullRequests",
        "issues",
        "usage",
        "workflows",
        "health",
        "bot",
        "automation",
    ];
    assert_eq!(ids(MainPage, Desktop, None), pages);
    assert_eq!(
        ids(MainPage, Tablet, None),
        ["settings", "pullRequests", "issues", "usage"]
    );
    let off = with(AUTOMATIONS_EXTENSION, false);
    assert!(!shows_main_page(
        "automation".into(),
        Desktop,
        Some(off.clone())
    ));
    assert!(shows_main_page("usage".into(), Desktop, Some(off)));
    assert!(!shows_main_page("workflows".into(), Phone, None));
}

#[test]
fn jumpspace_follows_its_extension() {
    use PieceKind::*;
    use UiPlatform::*;
    let on = || Some(with(JUMPSPACE_EXTENSION, true));
    let off = || Some(with(JUMPSPACE_EXTENSION, false));
    assert_eq!(ids(ChatsHeader, Phone, on()), ["remote-desktop-header"]);
    assert_eq!(ids(ComputersRow, Phone, on()), ["remote-desktop-computers"]);
    assert!(
        ids(ChatsHeader, Phone, off()).is_empty() && ids(ComputersRow, Tablet, off()).is_empty()
    );
    assert!(!ids(Surface, Phone, off()).contains(&"remote-desktop".to_string()));
    assert!(ids(ChatsHeader, Desktop, on()).is_empty());
}

#[test]
fn an_extension_adds_a_piece_while_it_is_on() {
    let piece = |id: &str, order| Contribution {
        id: id.into(),
        kind: PieceKind::Surface,
        title: id.to_uppercase(),
        symbol: "x".into(),
        icon: None,
        shortcut_letter: None,
        extension_id: Some(ECHO.into()),
        platforms: vec![UiPlatform::Desktop],
        order,
    };
    let own = || {
        vec![
            piece("echo", 4),
            piece("echo", 0),
            piece("diff", 0),
            piece("last", 99),
        ]
    };
    let shown = |c: Option<Arc<ExtensionCatalog>>| {
        let all = contributions(PieceKind::Surface, UiPlatform::Desktop, c, own());
        all.into_iter().map(|c| c.title).collect::<Vec<_>>()
    };
    let on = shown(Some(with(ECHO, true)));
    // Same order: the one declared first is first. An id that is taken stays with its first owner.
    assert_eq!(
        on[..6],
        [
            "Diff",
            "Files",
            "Terminal",
            "Browser",
            "Pull request",
            "ECHO"
        ]
    );
    assert_eq!((on.len(), on[10].as_str()), (11, "LAST"));
    for hidden in [Some(with(ECHO, false)), Some(catalog(404, "")), None] {
        assert_eq!(shown(hidden).len(), 9);
    }
}

// ---- Events and notices ----

#[test]
fn an_event_goes_where_it_is_wanted() {
    let c = catalog(200, LIST);
    let stores = || {
        vec![
            AUTOMATIONS_EXTENSION.to_string(),
            JUMPSPACE_EXTENSION.to_string(),
        ]
    };
    let event = |ty: &str| extension_event(json!({ "type": ty }).to_string(), stores(), &c);
    let e = event("extension.notice");
    assert!(e.reload && e.notice && e.stores == [AUTOMATIONS_EXTENSION]);
    assert!(event("extensions.changed").reload);
    let other = event("automation.updated");
    assert!(!other.reload && !other.notice && other.stores.len() == 1);
}

fn posted(step: Option<ExtensionNoticeStep>) -> AppNotice {
    match step {
        Some(ExtensionNoticeStep::Post { notice }) => notice,
        other => panic!("{other:?}"),
    }
}

fn withdrawn(id: &str) -> ExtensionNoticeStep {
    ExtensionNoticeStep::Withdraw {
        notice_id: id.into(),
    }
}

#[test]
fn the_notices_of_an_extension() {
    let c = with(ECHO, true);
    let n = ExtensionNotices::new();
    let event = |v: Value| n.event(v.to_string(), &c, 42);
    let asks = posted(event(
        json!({ "type": "extension.notice", "extension_id": ECHO,
        "source": "approval_request", "message": "Echo wants to ping", "request_id": "r1" }),
    ));
    assert_eq!(
        (asks.id.as_str(), asks.kind),
        ("extension-approval:r1", AppNoticeKind::ExtensionApproval)
    );
    assert_eq!(
        (asks.title.as_str(), asks.body.as_str(), asks.created_at_ms),
        ("Echo wants to ping", "", 42)
    );
    let titles: Vec<_> = asks.actions.iter().map(|a| a.title.as_str()).collect();
    assert_eq!(titles, ["Not now", "Allow"]);
    let plain = posted(event(
        json!({ "extension_id": ECHO, "source": "approval_request", "request_id": "r2" }),
    ));
    assert_eq!(
        (plain.title.as_str(), plain.source.as_deref()),
        ("Echo needs your OK", Some("Echo"))
    );
    let stopped = posted(event(
        json!({ "extension_id": "x", "source": "extension_tripped" }),
    ));
    assert_eq!(
        (stopped.id.as_str(), stopped.title.as_str()),
        ("extension-tripped:x", "x stopped")
    );
    assert!(stopped.actions.is_empty() && stopped.body.starts_with("It stopped after crashing"));
    let resolved =
        json!({ "extension_id": ECHO, "source": "approval_resolved", "request_id": "r1" });
    assert_eq!(event(resolved), Some(withdrawn("extension-approval:r1")));
    for nothing in [
        json!({ "extension_id": "x", "source": "later" }),
        json!({ "source": "approval_request" }),
        json!({ "extension_id": "x", "source": "approval_request" }),
    ] {
        assert_eq!(event(nothing), None);
    }
}

#[test]
fn an_approval_is_answered_once() {
    let c = with(ECHO, true);
    let n = ExtensionNotices::new();
    let read = |list: Value| n.pending(200, json!({ "approvals": list }).to_string(), &c, 42);
    let steps = read(json!([
        { "request_id": "r1", "extension_id": ECHO, "title": "Ping?", "detail": "Once", "created_at_ms": 1_700_000_000_000i64 },
        { "request_id": "r2", "extension_id": "e", "title": "T" }
    ]));
    let first = posted(steps.first().cloned());
    assert_eq!(
        (first.body.as_str(), first.created_at_ms),
        ("Once", 1_700_000_000_000)
    );
    assert_eq!(posted(steps.last().cloned()).created_at_ms, 42);
    let id = || "extension-approval:r1".to_string();
    let p = n.answer_plan(id(), "approve".into()).unwrap();
    assert_eq!(p.path, "/api/extensions/dev.fondation.echo/approvals/r1");
    assert_eq!(body(&p), json!({ "approved": true }));
    assert_eq!(
        body(&n.answer_plan(id(), "deny".into()).unwrap()),
        json!({ "approved": false })
    );
    assert!(n.answer_plan(id(), "open".into()).is_none());
    assert!(n.answer_plan("bot:r1".into(), "approve".into()).is_none());
    assert_eq!(n.answered(id(), 200), ExtensionAnswer::Done);
    assert_eq!(n.answered(id(), 500), ExtensionAnswer::Failed);
    assert_eq!(n.answered(id(), 404), ExtensionAnswer::Expired);
    assert!(n.answer_plan(id(), "approve".into()).is_none());
    // An older machine changes nothing; then the last request was answered elsewhere.
    assert!(n.pending(404, String::new(), &c, 0).is_empty());
    assert!(n.pending(200, "{}".into(), &c, 0).is_empty());
    assert_eq!(read(json!([])), [withdrawn("extension-approval:r2")]);
}

#[test]
fn the_hook_that_runs_now() {
    let text = |v: Value| provider_hook_text(v.to_string());
    let pi = json!({ "key": "pi", "text": "Indexing" });
    let hook = |text: &str| json!({ "key": "claude_hook", "text": text });
    assert_eq!(
        text(json!([pi, hook("Running Stop hook")])).as_deref(),
        Some("Running Stop hook")
    );
    assert_eq!(
        (text(json!([])), text(json!([pi])), text(json!([hook("")]))),
        (None, None, None)
    );
}

// ---- Interfaces described as data ----

#[test]
fn every_node_of_the_shared_fixture_is_read() {
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../apple/Packages/FondationKit/Tests/FondationKitTests/Fixtures/ui_nodes.json"
    );
    let all: Vec<Value> = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let nodes: Vec<UiNode> = all.iter().map(|v| ui_node(v.to_string())).collect();
    let text = |t: &str, style: Option<&str>| UiNode::Text {
        text: t.into(),
        style: style.map(Into::into),
    };
    assert_eq!(nodes.len(), 12);
    assert_eq!(nodes[0], text("hello from echo", Some("headline")));
    assert_eq!(
        nodes[1],
        UiNode::Items {
            items: vec![text("one", None)]
        }
    );
    let UiNode::Form { id, fields, submit } = &nodes[2] else {
        panic!()
    };
    assert_eq!((id.as_str(), submit.as_str()), ("settings", "save"));
    let kinds: Vec<_> = fields.iter().map(|f| f.kind).collect();
    assert_eq!(kinds, [UiFieldKind::Text, UiFieldKind::Toggle]);
    assert_eq!(
        nodes[3],
        UiNode::Button {
            title: "Ping".into(),
            action: "ping".into(),
            role: None
        }
    );
    let UiNode::TimeChart { series, unit } = &nodes[4] else {
        panic!()
    };
    assert_eq!((series[0].points.len(), unit.as_deref()), (2, Some("%")));
    assert_eq!(
        nodes[5],
        UiNode::Gauge {
            value: 0.4,
            min: 0.0,
            max: 1.0,
            label: "Memory".into()
        }
    );
    assert_eq!(
        nodes[6],
        UiNode::Table {
            columns: vec!["Name".into(), "Value".into()],
            rows: vec![vec!["a".into(), "1".into()]]
        }
    );
    assert_eq!(
        nodes[7],
        UiNode::Image {
            asset_url: "/ext/dev.fondation.echo/assets/logo.png".into(),
            alt: "Logo".into()
        }
    );
    assert_eq!(
        nodes[8],
        UiNode::VideoStream {
            stream_url: "/ext/dev.fondation.jumpspace/stream".into(),
            codec_hint: Some("h264".into())
        }
    );
    assert_eq!(
        nodes[9],
        UiNode::ApprovalCard {
            request_id: "req_1".into()
        }
    );
    assert_eq!(
        nodes[10],
        UiNode::Stack {
            horizontal: true,
            children: vec![text("left", None)]
        }
    );
    assert_eq!(nodes[11], UiNode::Unknown);
}

#[test]
fn a_node_that_cannot_be_read_leaves_the_rest() {
    let read = |v: Value| ui_node(v.to_string());
    for bad in [
        json!({ "type": "hologram", "depth": 3 }),
        json!({ "type": "text" }),
        json!(42),
        json!({ "type": "form", "id": "x" }),
    ] {
        assert_eq!(read(bad), UiNode::Unknown);
    }
    assert_eq!(ui_node("nope".into()), UiNode::Unknown);
    let list = read(
        json!({ "type": "list", "items": [{ "type": "hologram" }, 7, { "type": "text", "text": "ok" }] }),
    );
    let ok = UiNode::Text {
        text: "ok".into(),
        style: None,
    };
    assert_eq!(
        list,
        UiNode::Items {
            items: vec![UiNode::Unknown, UiNode::Unknown, ok]
        }
    );
    let stack = read(json!({ "type": "stack", "axis": "depth", "children": [] }));
    assert_eq!(
        stack,
        UiNode::Stack {
            horizontal: false,
            children: vec![]
        }
    );
    let mut deep = json!({ "type": "text", "text": "x" });
    for _ in 0..60 {
        deep = json!({ "type": "stack", "children": [deep] });
    }
    let mut at = read(deep);
    let mut depth = 0;
    while let UiNode::Stack { mut children, .. } = at {
        at = children.remove(0);
        depth += 1;
    }
    assert_eq!((depth, at), (32, UiNode::Unknown));
}

#[test]
fn a_form_starts_with_its_values() {
    let form = json!({ "type": "form", "id": "f", "submit": { "id": "save" }, "fields": [
        { "id": "name", "value": "echo" }, { "id": "loud", "kind": "toggle" }, { "id": "n", "kind": "later" }] });
    let UiNode::Form { fields, .. } = ui_node(form.to_string()) else {
        panic!()
    };
    assert_eq!(
        (fields[0].label.as_str(), fields[2].kind),
        ("name", UiFieldKind::Unknown)
    );
    let values = ui_form_values(fields);
    assert_eq!(
        (
            values["name"].as_str(),
            values["loud"].as_str(),
            values["n"].as_str()
        ),
        ("echo", "false", "")
    );
}

#[test]
fn a_panel_loads_and_sends_its_actions() {
    let p = extension_panel_plan(ECHO.into(), "main".into(), UiPlatform::Phone);
    assert_eq!(
        (p.path.as_str(), p.query[0].value.as_str(), p.timeout_ms),
        ("/ext/dev.fondation.echo/ui/main", "ios", 10_000)
    );
    let text = |t: &str| UiNode::Text {
        text: t.into(),
        style: None,
    };
    let ready = |t: &str| ExtensionPanel::Ready { node: text(t) };
    assert_eq!(
        extension_panel(200, r#"{"type":"text","text":"hello"}"#.into()),
        ready("hello")
    );
    let failed = |status| match extension_panel(status, String::new()) {
        ExtensionPanel::Failed { text } => text,
        other => panic!("{other:?}"),
    };
    assert_eq!(failed(404), "This extension is turned off.");
    assert_eq!(failed(0), "The Mac is not reachable.");
    assert_eq!(failed(502), "The extension did not answer (502).");
    let values = [("a".to_string(), "1".to_string())].into();
    let p = extension_action_plan(ECHO.into(), "main".into(), "ping".into(), values);
    assert_eq!(p.path, "/ext/dev.fondation.echo/actions/ping");
    assert_eq!(
        body(&p),
        json!({ "values": { "a": "1" }, "contribution_id": "main" })
    );
    let answer = |status, body: &str| extension_action_answer(status, body.into());
    assert_eq!(
        answer(200, r#"{"ui":{"type":"text","text":"pong"}}"#),
        Some(ready("pong"))
    );
    assert_eq!(
        (answer(204, ""), answer(200, r#"{"ui":null}"#)),
        (None, None)
    );
    assert!(matches!(
        answer(500, ""),
        Some(ExtensionPanel::Failed { .. })
    ));
}
