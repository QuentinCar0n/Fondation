//! Written from the Swift code: it has no tests for this area.

use serde_json::{Value, json};

use super::*;
use crate::logic::plan::CallPlan;
use crate::logic::state::DeviceState;

fn body(p: &CallPlan) -> Value {
    serde_json::from_str(p.body.as_deref().unwrap_or("null")).unwrap()
}

fn live(sign_in: &str, unavailable: Option<&str>) -> McpSignInState {
    let json = json!({ "name": "Linear", "sign_in": sign_in, "unavailable": unavailable });
    mcp_sign_in_state(200, json.to_string()).unwrap()
}

#[test]
fn states_of_the_servers() {
    let json = r#"{"servers":[{"name":"Linear","sign_in":"signed-in","signed_in_at_ms":5},{"name":"X","sign_in":"unreachable"}]}"#;
    let states = mcp_sign_in_states(json.into()).unwrap();
    assert_eq!((states.len(), states[0].signed_in_at_ms), (2, Some(5)));
    assert!(mcp_sign_in_states("[]".into()).is_none());
    assert!(mcp_sign_in_state(500, "{}".into()).is_none());
    let p = mcp_plan(McpCall::Check {
        server: "Linear".into(),
    });
    assert_eq!(
        (p.path.as_str(), p.timeout_ms),
        ("/api/mcp-oauth/check", 30_000)
    );
    assert_eq!(body(&p), json!({ "server": "Linear" }));
}

#[test]
fn a_server_is_turned_off_with_its_settings_kept() {
    let servers =
        json!([{ "name": "a" }, { "name": "Linear", "url": "https://x", "enabled": true }]);
    let off = |name: &str| mcp_turn_off_plan(servers.to_string(), name.into());
    let want = json!({ "name": "Linear", "url": "https://x", "enabled": false });
    assert_eq!(body(&off("Linear").unwrap()), want);
    assert!(off("other").is_none());
}

#[test]
fn a_notice_follows_the_sign_in() {
    use McpNoticeState::*;
    let state = DeviceState::in_memory();
    let notice = |summary: Option<&str>, live: Option<McpSignInState>, off| {
        mcp_notice(&state, "Linear".into(), summary.map(Into::into), live, off)
    };
    let asks = notice(Some("Read your issues"), None, false);
    assert_eq!(
        (asks.state, asks.label.as_str(), asks.status.as_str()),
        (Asks, "Read your issues", "Sign in")
    );
    assert_eq!(asks.spoken, "Sign in to Linear");
    assert_eq!(
        notice(Some(""), None, false).label,
        "Linear needs a sign-in"
    );
    assert_eq!(notice(None, None, true).line, "Linear is turned off");
    assert_eq!(
        notice(None, Some(live("signed-out", Some("turned-off"))), false).state,
        TurnedOff
    );
    let signed = notice(None, Some(live("signed-in", None)), true);
    assert_eq!(
        (signed.state, signed.spoken.as_str()),
        (SignedIn, "Linear needs a sign-in, signed in")
    );
    mute_mcp_sign_in(&state, "Other".into()).unwrap();
    mute_mcp_sign_in(&state, "Linear".into()).unwrap();
    mute_mcp_sign_in(&state, "Linear".into()).unwrap();
    assert_eq!(
        state.pref("fondation.mcp.signin.muted"),
        Some(json!("Other\nLinear"))
    );
    assert_eq!(notice(None, None, false).state, Muted);
    // A sign-in made elsewhere on this device shows even on a muted notice.
    mark_mcp_signed_in(&state, "Linear".into()).unwrap();
    assert_eq!(notice(None, None, false).line, "Signed in to Linear");
}

#[test]
fn the_sheet_goes_to_the_browser_and_back() {
    let s = McpSignInSheet::new("Linear".into());
    let start = s.start().unwrap();
    assert_eq!(start.path, "/api/mcp-oauth/sign-in/start");
    assert!(s.start().is_none(), "one at a time");
    let url = "https://linear.app/oauth?x=1";
    let page = json!({ "authorization_url": url }).to_string();
    assert_eq!(s.started(200, page).as_deref(), Some(url));
    assert!(s.start().is_none() && s.finish("  ".into()).is_none());
    s.page_not_opened();
    assert_eq!(
        s.view().error.as_deref(),
        Some("Could not open the sign-in page.")
    );
    let p = s
        .finish(" http://127.0.0.1:9/callback?code=1\n".into())
        .unwrap();
    let want = json!({ "server": "Linear", "callback_url": "http://127.0.0.1:9/callback?code=1" });
    assert_eq!(body(&p), want);
    assert!(s.finish("again".into()).is_none());
    assert!(!s.finished(400, r#"{"detail":"Wrong code."}"#.into()));
    let v = s.view();
    assert_eq!(
        (v.phase, v.error.as_deref(), v.try_again),
        (McpSheetPhase::Ready, Some("Wrong code."), false)
    );
    assert!(s.finish("x".into()).is_some() && s.finished(200, "{}".into()));
    assert_eq!(s.view().phase, McpSheetPhase::Done);
}

#[test]
fn a_sign_in_that_does_not_start_can_be_tried_again() {
    let s = McpSignInSheet::new("Linear".into());
    for (status, body, text) in [
        (0, "", "Couldn't reach this environment."),
        (500, "", "Something went wrong. Try again."),
        (200, "{}", "Couldn't find how to sign in to Linear."),
        (
            200,
            r#"{"authorization_url":"file:///etc/passwd"}"#,
            "Couldn't find how to sign in to Linear.",
        ),
    ] {
        assert!(s.start().is_some());
        assert_eq!(s.started(status, body.into()), None);
        assert_eq!(
            (s.view().error.as_deref(), s.view().try_again),
            (Some(text), true)
        );
    }
}

// ---- Apps ----

fn message(h: &McpAppHost, method: &str, params: Value) -> McpAppStep {
    let m = json!({ "jsonrpc": "2.0", "id": 7, "method": method, "params": params });
    h.message(m.to_string())
}

/// The message a script brings to the page.
fn sent(script: &str) -> Value {
    let json = script.strip_prefix("window.__mcpHostReply(").unwrap();
    let v: Value = serde_json::from_str(json.strip_suffix(')').unwrap()).unwrap();
    assert_eq!(
        (&v["jsonrpc"], &v["__fromHost"]),
        (&json!("2.0"), &json!(true))
    );
    v
}

fn replied(step: McpAppStep) -> Value {
    match step {
        McpAppStep::Reply { script } => sent(&script),
        other => panic!("{other:?}"),
    }
}

fn asked(step: McpAppStep) -> McpAppQuestion {
    match step {
        McpAppStep::Ask { question } => question,
        other => panic!("{other:?}"),
    }
}

#[test]
fn an_app_starts_and_pings() {
    let h = McpAppHost::new("Linear".into());
    let v = replied(message(
        &h,
        "ui/initialize",
        json!({ "protocolVersion": "2027" }),
    ));
    assert_eq!(
        (&v["id"], &v["result"]["protocolVersion"]),
        (&json!(7), &json!("2027"))
    );
    assert_eq!(v["result"]["hostContext"]["displayMode"], "inline");
    let v = replied(message(&h, "ui/initialize", json!({})));
    assert_eq!(v["result"]["protocolVersion"], "2026-01-26");
    assert_eq!(
        replied(message(&h, "ping", json!(null)))["result"],
        json!({})
    );
    let v = replied(message(&h, "ui/later", json!({})));
    assert_eq!(
        v["error"],
        json!({ "code": -32601, "message": "Method not found: ui/later" })
    );
    for quiet in [
        r#"{"jsonrpc":"2.0","method":"ui/later"}"#,
        "x",
        r#"{"id":1}"#,
    ] {
        assert_eq!(h.message(quiet.into()), McpAppStep::Nothing);
    }
}

#[test]
fn a_tool_is_never_run_by_the_app() {
    let h = McpAppHost::new("Linear".into());
    let call = || {
        asked(message(
            &h,
            "tools/call",
            json!({ "name": "close", "arguments": { "id": 1 } }),
        ))
    };
    let q = call();
    assert_eq!(
        (q.title.as_str(), q.action.as_str()),
        ("Allow Linear to run close?", "Allow")
    );
    assert_eq!(q.detail, "{\n  \"id\": 1\n}");
    let v = sent(&h.answer(q.id, true).unwrap().script);
    assert_eq!(
        v["error"]["message"],
        "The agent runs this tool. Ask it in the conversation."
    );
    assert!(h.answer(q.id, true).is_none(), "answered already");
    let v = sent(&h.answer(call().id, false).unwrap().script);
    assert_eq!(
        v["error"],
        json!({ "code": -32000, "message": "Declined by the user." })
    );
}

#[test]
fn messages_and_links_wait_for_the_user() {
    let h = McpAppHost::new("Linear".into());
    let parts = json!({ "content": [{ "type": "text", "text": "a" }, { "type": "image" }, { "text": "b" }] });
    let q = asked(message(&h, "ui/message", parts));
    assert_eq!(
        (q.title.as_str(), q.detail.as_str()),
        ("Send this message from Linear?", "a\nb")
    );
    let a = h.answer(q.id, true).unwrap();
    assert_eq!(
        (a.message.as_deref(), &sent(&a.script)["result"]),
        (Some("a\nb"), &json!({}))
    );
    let one = asked(message(
        &h,
        "ui/message",
        json!({ "content": { "text": "c" } }),
    ));
    assert_eq!(one.detail, "c");
    assert!(h.answer(one.id, false).unwrap().message.is_none());
    for bad in ["javascript:alert(1)", "file:///x", "nope", ""] {
        let v = replied(message(&h, "ui/open-link", json!({ "url": bad })));
        assert_eq!(
            v["error"],
            json!({ "code": -32602, "message": "Only http(s) links can be opened." })
        );
    }
    let q = asked(message(
        &h,
        "ui/open-link",
        json!({ "url": "HTTPS://x.com/a" }),
    ));
    assert_eq!(
        (q.detail.as_str(), q.action.as_str()),
        ("HTTPS://x.com/a", "Open")
    );
    assert_eq!(
        h.answer(q.id, true).unwrap().open_url.as_deref(),
        Some("HTTPS://x.com/a")
    );
}

#[test]
fn files_are_saved_under_a_safe_name() {
    let h = McpAppHost::new("Linear".into());
    let ask = |contents: Value| message(&h, "ui/download-file", json!({ "contents": contents }));
    let file = |name: Option<&str>, uri: &str, text: &str| json!({ "type": "resource", "resource": { "name": name, "uri": uri, "text": text } });
    let q = asked(ask(json!([
        file(Some("../../a.txt"), "", "hi"),
        file(None, "ui://x/b%2Fc%20d.csv?q", "1"),
        file(None, "", ""),
        file(Some("..\\..\\e.bat"), "", ""),
        { "type": "resource", "resource": { "name": "..", "blob": "aGk=" } }
    ])));
    assert_eq!(q.detail, "a.txt, c d.csv, download, e.bat, download");
    let files = h.answer(q.id, true).unwrap().files;
    assert_eq!(
        (files.len(), &files[0].bytes[..], &files[4].bytes[..]),
        (5, &b"hi"[..], &b"hi"[..])
    );
    let link = json!([{ "type": "resource_link", "uri": "https://x/y.pdf" }]);
    let q = asked(ask(link));
    let a = h.answer(q.id, true).unwrap();
    assert_eq!(
        sent(&a.script)["error"]["message"],
        "y.pdf has no contents."
    );
    let q = asked(ask(json!([file(
        Some("big"),
        "",
        &"x".repeat(25 * 1024 * 1024 + 1)
    )])));
    let a = h.answer(q.id, true).unwrap();
    assert_eq!(
        sent(&a.script)["error"]["message"],
        "big is too large to save."
    );
    assert!(a.files.is_empty());
    let q = asked(ask(json!([file(Some("a"), "", "")])));
    assert_eq!(
        sent(&h.answer(q.id, false).unwrap().script)["result"],
        json!({ "isError": true })
    );
    for bad in [json!([]), json!(null), json!([{ "type": "image" }])] {
        assert_eq!(replied(ask(bad))["error"]["code"], -32602);
    }
}

#[test]
fn the_size_and_the_place_of_an_app() {
    let h = McpAppHost::new("Linear".into());
    let mode = |m: &str| match message(&h, "ui/request-display-mode", json!({ "mode": m })) {
        McpAppStep::Display { mode, script } => (mode, sent(&script)["result"]["mode"].clone()),
        other => panic!("{other:?}"),
    };
    assert_eq!(
        mode("fullscreen"),
        (McpAppDisplay::FullScreen, json!("fullscreen"))
    );
    assert_eq!(
        mode("pip"),
        (McpAppDisplay::FullScreen, json!("fullscreen"))
    );
    h.set_display(McpAppDisplay::Inline);
    assert_eq!(mode("pip").0, McpAppDisplay::Inline);
    let size = |h_: Value| message(&h, "ui/notifications/size-changed", json!({ "height": h_ }));
    assert_eq!(size(json!(20)), McpAppStep::Resize { height: 80.0 });
    assert_eq!(size(json!(5000)), McpAppStep::Resize { height: 900.0 });
    assert_eq!(size(json!("x")), McpAppStep::Nothing);
    assert_eq!(
        message(&h, "ui/notifications/request-teardown", json!({})),
        McpAppStep::Close
    );
    assert!(mcp_app_may_navigate("about:blank".into(), true));
    assert!(mcp_app_may_navigate("https://x".into(), false));
    assert!(!mcp_app_may_navigate("https://x".into(), true));
    let script = mcp_app_script("host.post".into());
    assert!(script.contains("host.post(JSON.stringify(m))") && script.contains("__mcpHostReply"));
}

#[test]
fn a_link_opens_only_an_app_of_the_thread() {
    use crate::logic::timeline::{TimelineFolds, TimelineLoad, TimelineModel};
    let tool = |id: &str, extra: Value| {
        let mut kind = json!({ "type": "dynamic_tool", "title": "t" });
        kind.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        json!({ "id": id, "thread_id": "t1", "run_id": "r", "ordinal": 1, "created_at_ms": 1,
            "updated_at_ms": 1, "kind": kind })
    };
    let items = json!([
        tool("app", json!({ "server": "Linear", "app_html": "<p>" })),
        tool("bare", json!({ "app_html": "" })),
        tool("plain", json!({ "server": "Linear" }))
    ]);
    let page = json!({ "thread": { "id": "t1", "project_id": "p", "title": "T",
        "provider_instance_id": "claude", "run_state": { "kind": "idle" }, "pending_approvals": 0 },
        "items": items, "has_earlier": false, "total_items": 3 });
    let model = TimelineModel::new(
        Default::default(),
        std::sync::Arc::new(TimelineFolds::new()),
    );
    model
        .load(page.to_string(), TimelineLoad::Recent, false)
        .unwrap();
    let page = |thread: &str, item: &str| mcp_app_page(&model, thread.into(), item.into());
    let app = page("t1", "app").unwrap();
    assert_eq!((app.title.as_str(), app.html.as_str()), ("Linear", "<p>"));
    let bare = page("t1", "bare").unwrap();
    assert_eq!((bare.title.as_str(), bare.server.as_str()), ("App", "MCP"));
    assert!(
        page("t1", "plain").is_none() && page("t2", "app").is_none() && page("", "app").is_none()
    );
    let text = mcp_app_problem_text("Linear".into(), McpAppProblem::Closed);
    assert_eq!(text, "The Linear app was closed");
}
