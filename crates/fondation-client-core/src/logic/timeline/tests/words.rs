use super::super::agents::{is_live, wait_note};
use super::super::cards::{compaction_label, notice, plain_card};
use super::super::tools::{bare_name, label};
use super::*;

// ToolActivityLabelsTests

#[test]
fn claude_prefix_and_status_pick_the_form() {
    for (name, status, words) in [
        (
            "mcp__fondation-browser__preview_status",
            "running",
            "Getting preview browser status",
        ),
        ("preview_status", "completed", "Got preview browser status"),
        (
            "preview_set_appearance",
            "in_progress",
            "Setting preview browser appearance",
        ),
        (
            "preview_recording_stop",
            "running",
            "Stopping recording the preview browser",
        ),
        (
            "device_list",
            "error",
            "Failed to list simulators and emulators",
        ),
        (
            "list_scheduled_tasks",
            "denied",
            "Declined to list scheduled tasks",
        ),
        (
            "fondation_thread_transfer",
            "interrupted",
            "Stopped using thread transfers",
        ),
        (
            "unwatch_pull_request",
            "canceled",
            "Stopped unwatching a pull request",
        ),
        (
            "unwatch_pull_request",
            "ok",
            "Stopped watching a pull request",
        ),
    ] {
        assert_eq!(label(name, None, Some(status)).as_deref(), Some(words));
    }
}

#[test]
fn preview_act_reads_its_action() {
    let act = |input: &str, status| label("preview_act", Some(input), Some(status)).unwrap();
    assert_eq!(
        act(r#"{"action":"hover","locator":"aria-ref=e3"}"#, "running"),
        "Hovering in the preview browser"
    );
    assert_eq!(
        act(r#"{"action": "drag","x":1}"#, "completed"),
        "Dragged in the preview browser"
    );
    assert_eq!(
        act(r#"{"action":"click"}"#, "running"),
        "Using the preview browser"
    );
    assert_eq!(act("", "stopped"), "Stopped using the preview browser");
}

#[test]
fn unknown_tools_keep_their_name() {
    assert_eq!(
        label("mcp__github__create_issue_comment", None, Some("running")),
        None
    );
    assert_eq!(
        bare_name("mcp__fondation__t3_thread_send"),
        "fondation_thread_send"
    );
    assert_eq!(
        (bare_name("Bash"), bare_name("mcp__x")),
        ("Bash".into(), "x".into())
    );
}

// AgentRunRowTests

#[test]
fn status_line_says_what_the_agent_does() {
    use AgentRunState as S;
    let say = |state, start, end, now, note: Option<&str>| {
        agent_run_status(state, start, end, now, note.map(Into::into))
    };
    let start = Some(1_000_000);
    assert_eq!(
        say(S::Working, start, None, 1_130_000, None),
        "Working · 2m 10s"
    );
    assert_eq!(say(S::Working, None, None, 0, None), "Working");
    assert_eq!(
        say(S::Waiting, start, None, 0, Some("on Mac mini")),
        "Waiting for you · on Mac mini"
    );
    assert_eq!(
        say(S::Completed, start, Some(1_065_000), 0, None),
        "Done in 1m 5s"
    );
    assert_eq!(say(S::Completed, None, None, 0, None), "Done");
    assert_eq!(
        say(S::WaitingForSlot, None, None, 0, Some("")),
        "Waiting for a slot"
    );
    let words =
        [S::Failed, S::Stopped, S::Queued, S::Paused, S::Idle].map(|s| say(s, None, None, 0, None));
    assert_eq!(
        words,
        ["Failed", "Stopped", "Waiting to start", "Paused", "Idle"]
    );
}

#[test]
fn title_drops_the_role_prefix_until_the_model_title_arrives() {
    let clean =
        |t: Option<&str>, r: Option<&str>| agent_clean_title(t.map(Into::into), r.map(Into::into));
    assert_eq!(
        clean(Some("[Explore] Map the repo"), Some("Explore")),
        "Map the repo"
    );
    assert_eq!(
        clean(Some("Fix reconnect skeleton"), Some("Explore")),
        "Fix reconnect skeleton"
    );
    assert_eq!(clean(None, Some("Reviewer")), "Reviewer");
    assert_eq!(clean(Some("[x]"), None), "Subagent");
}

#[test]
fn card_status_maps_to_a_row_state() {
    use AgentRunState as S;
    for (status, state) in [
        (None, S::Working),
        (Some("pending"), S::Working),
        (Some("waiting"), S::Waiting),
        (Some("waiting_for_input"), S::Waiting),
        (Some("completed"), S::Completed),
        (Some("failed"), S::Failed),
        (Some("cancelled"), S::Stopped),
        (Some("waiting_to_start"), S::Queued),
        (Some("paused"), S::Paused),
        (Some("waiting_for_slot"), S::WaitingForSlot),
        (Some("other"), S::Idle),
    ] {
        assert_eq!(AgentRunState::of_card(status), state);
    }
    let of = |v| agent_run_state(thread_value(v).to_string());
    assert_eq!(of(json!({ "kind": "compacting" })), S::Working);
    assert_eq!(of(json!({ "kind": "interrupted" })), S::Stopped);
    assert_eq!(of(json!({ "kind": "idle" })), S::Idle);
}

#[test]
fn coordinator_card_words_match_the_daemon_values() {
    assert_eq!(wait_note(Some("user_input")), Some("Has a question"));
    assert_eq!(wait_note(Some("approval")), Some("Needs approval"));
    assert_eq!(wait_note(None), None);
    let outcome = |o: &str| match plain_card(&item(
        "r",
        json!({ "type": "subagent_report", "outcome": o }),
    )) {
        Some(TimelineCard::SubagentReport { report }) => report.outcome,
        c => panic!("{c:?}"),
    };
    assert_eq!(
        ["completed", "failed", "cancelled"].map(outcome),
        ["Done", "Failed", "Stopped"]
    );
}

#[test]
fn a_card_is_live_once_the_daemon_writes_its_times() {
    let live = |kind| is_live(&item("s", kind).kind);
    assert!(live(json!({ "type": "subagent", "started_at_ms": 1 })));
    assert!(live(
        json!({ "type": "subagent", "status": "waiting_to_start" })
    ));
    assert!(!live(json!({ "type": "subagent", "status": "running" })));
    assert!(!live(
        json!({ "type": "subagent", "status": "promoted", "started_at_ms": 1 })
    ));
}

// Notices

#[test]
fn notices() {
    let short = notice(Some("info"), None, Some("Merged back from main"));
    assert_eq!(
        (short.label.as_str(), short.body, short.is_warning),
        ("Merged back from main", None, false)
    );
    let text = "Permission prompt was skipped. ".repeat(4);
    let long = notice(Some("warning"), None, Some(&text));
    assert_eq!(
        (long.label.as_str(), long.body.as_deref()),
        ("Warning", Some(text.trim()))
    );
    assert_eq!(
        (long.symbol.as_str(), long.is_warning),
        ("exclamationmark.triangle", true)
    );
    let titled = notice(None, Some("Claude Code notice"), Some("Body"));
    assert_eq!(
        (titled.label.as_str(), titled.body.as_deref()),
        ("Claude Code notice", Some("Body"))
    );
    assert_eq!(notice(None, None, None).label, "Notice");
}

fn card(kind: Value) -> TimelineCard {
    plain_card(&item("i", kind)).unwrap()
}

#[test]
fn cards_by_kind() {
    let notice_label = |kind| match card(kind) {
        TimelineCard::Notice { notice } => notice.label,
        c => panic!("{c:?}"),
    };
    assert_eq!(
        notice_label(json!({ "type": "unknown" })),
        "This item needs a newer Fondation."
    );
    assert_eq!(
        notice_label(json!({ "type": "notification", "body": "Hi" })),
        "Hi"
    );
    assert_eq!(
        card(json!({ "type": "system_notice", "level": "fresh_session" })),
        TimelineCard::FreshSession
    );
    assert_eq!(
        card(
            json!({ "type": "system_notice", "level": "mcp_sign_in", "message": "Linear\nSign in\nx" })
        ),
        TimelineCard::McpSignIn {
            server: "Linear".into(),
            summary: Some("Sign in".into())
        }
    );
    assert_eq!(
        card(json!({ "type": "dynamic_tool", "app_html": "<p>" })),
        TimelineCard::McpApp {
            server: "MCP".into(),
            html: "<p>".into()
        }
    );
    assert_eq!(
        card(json!({ "type": "html_visual" })),
        TimelineCard::HtmlVisual {
            title: "Visual".into(),
            html: "".into(),
            height: 240
        }
    );
    for empty in [
        "run_interrupt_request",
        "a_kind_of_tomorrow",
        "workflow_opening",
        "mcp_tool_call",
    ] {
        assert_eq!(
            card(json!({ "type": empty })),
            TimelineCard::Empty,
            "{empty}"
        );
    }
    let rollback = |git_ref: &str| match card(
        json!({ "type": "checkpoint", "checkpoint_id": "cp", "git_ref": git_ref }),
    ) {
        TimelineCard::Checkpoint { rollback_id, .. } => rollback_id,
        c => panic!("{c:?}"),
    };
    assert_eq!(
        (rollback("abc").as_deref(), rollback("none")),
        (Some("cp"), None)
    );
}

#[test]
fn lifecycle_lines() {
    let line = |kind| match card(kind) {
        TimelineCard::Lifecycle {
            label,
            action,
            thread_id,
            ..
        } => (label, action, thread_id),
        c => panic!("{c:?}"),
    };
    let s = |v: &str| Some(v.to_string());
    assert_eq!(
        line(json!({ "type": "fork", "target_thread_id": "t2", "source_thread_id": "t0" })),
        ("Conversation fork".into(), s("Open fork"), s("t2"))
    );
    assert_eq!(
        line(json!({ "type": "fork", "source_thread_id": "t0" })),
        (
            "Forked from conversation".into(),
            s("Open source conversation"),
            s("t0")
        )
    );
    assert_eq!(line(json!({ "type": "fork" })).1, None);
    assert_eq!(
        compaction_label(Some(120_000), Some(8_000)),
        "Context compaction 120,000 → 8,000 tokens"
    );
    assert_eq!(
        compaction_label(Some(999), None),
        "Context compaction 999 → 0 tokens"
    );
    assert_eq!(compaction_label(None, Some(5)), "Context compaction");
}

#[test]
fn tool_lines() {
    let line = |kind| match card(kind) {
        TimelineCard::Tool { line } => (line.symbol, line.text, line.is_sentence, line.summary),
        c => panic!("{c:?}"),
    };
    let s = |v: &str| Some(v.to_string());
    assert_eq!(
        line(json!({ "type": "web_search", "query": "rust", "summary": "3 results" })),
        ("globe".into(), "rust".into(), false, s("3 results"))
    );
    assert_eq!(line(json!({ "type": "file_search" })).1, "file_search");
    assert_eq!(
        line(
            json!({ "type": "dynamic_tool", "name": "device_list", "summary": "{}", "status": "done" })
        ),
        (
            "wrench.and.screwdriver".into(),
            "Listed simulators and emulators".into(),
            true,
            None
        )
    );
    assert_eq!(
        line(json!({ "type": "dynamic_tool", "name": "mcp__x__y", "summary": "z" })),
        (
            "wrench.and.screwdriver".into(),
            "mcp__x__y".into(),
            false,
            s("z")
        )
    );
}

#[test]
fn created_threads() {
    let created = |kind| match card(kind) {
        TimelineCard::CreatedThread { created } => created,
        c => panic!("{c:?}"),
    };
    let c = created(
        json!({ "type": "created_thread", "title": " Fix it ", "side_chat": true, "target_thread_id": "t2" }),
    );
    assert_eq!(
        (c.title.as_deref(), c.help.as_str()),
        (Some("Fix it"), "Open Fix it")
    );
    assert_eq!(
        (c.symbol.as_str(), c.thread_id.as_deref()),
        ("bubble.left.and.text.bubble.right", Some("t2"))
    );
    let c = created(json!({ "type": "created_thread", "title": " " }));
    assert_eq!((c.title, c.help.as_str()), (None, "Open created thread"));
    assert_eq!(c.accessibility_label, "Open thread Created thread");
}

#[test]
fn workflow_opening() {
    let member = |status: &str| json!({ "id": "m", "title": "M", "status": status, "progress": " `a`\n b " });
    let kind = json!({ "type": "workflow_opening", "workflow": {
        "title": "W", "agents": "3 agents", "script": "x",
        "phases": [{ "title": "P", "members": [member("running"), member("failed"), member("completed")] },
                   { "title": "Empty", "members": [] }],
        "unphased_members": [member("pending")] } });
    let TimelineCard::Workflow { workflow } = card(kind) else {
        panic!("no workflow")
    };
    assert_eq!(workflow.phases.len(), 1);
    assert_eq!(workflow.phases[0].count, "2/3");
    let symbols: Vec<_> = workflow.phases[0]
        .members
        .iter()
        .map(|m| m.symbol.as_deref())
        .collect();
    assert_eq!(
        symbols,
        [None, Some("xmark.circle"), Some("checkmark.circle")]
    );
    assert_eq!(workflow.members[0].symbol.as_deref(), Some("circle.dashed"));
    assert_eq!(workflow.members[0].detail.as_deref(), Some("a b"));
}

#[test]
fn proposed_plans() {
    let plan = |kind| match card(kind) {
        TimelineCard::ProposedPlan { plan } => plan,
        c => panic!("{c:?}"),
    };
    let p = plan(json!({ "type": "proposed_plan", "markdown": "\n# Do it\n\nFirst.\n# Two\n\n" }));
    assert_eq!(
        (p.title.as_str(), p.heading.as_str()),
        ("Proposed plan", "Do it")
    );
    assert_eq!(p.body, "First.\n# Two");
    assert_eq!(p.copied, "\n# Do it\n\nFirst.\n# Two\n");
    assert!(!p.is_long && p.approved.is_none() && p.decision_label.is_none());
    let p = plan(
        json!({ "type": "proposed_plan", "title": "T", "approved": false, "markdown": "Intro\n# X" }),
    );
    assert_eq!((p.heading.as_str(), p.body.as_str()), ("X", "Intro\n# X"));
    assert_eq!(p.decision_label.as_deref(), Some("Revision asked"));
    let lines = |n: usize| {
        plan(json!({ "type": "proposed_plan", "markdown": vec!["a"; n].join("\n") })).is_long
    };
    assert!(!lines(14) && lines(15));
}

#[test]
fn commands_and_their_output() {
    let command = |kind| match card(kind) {
        TimelineCard::Command { command } => command,
        c => panic!("{c:?}"),
    };
    let c = command(
        json!({ "type": "command_execution", "command": "make", "exit_code": 2, "duration_ms": 640 }),
    );
    assert_eq!(
        (c.duration.as_deref(), c.shows_duration),
        (Some("640 ms"), false)
    );
    assert_eq!(c.accessibility_label, "make, tool call failed");
    let c = command(json!({ "type": "command_execution", "command": "ls", "duration_ms": 2_449 }));
    assert_eq!(
        (c.duration.as_deref(), c.shows_duration, c.failed),
        (Some("2.4s"), true, false)
    );

    let output = |o: Option<&str>, e: Option<&str>| {
        let out = timeline_command_output(o.map(Into::into), e.map(Into::into), Some(2), 100);
        out.message.or(out.exit_line).unwrap()
    };
    assert_eq!(output(Some("text"), None), "Exit code 2");
    assert_eq!(output(None, None), "Loading output…");
    assert_eq!(output(Some(""), None), "No output.");
    assert_eq!(
        output(Some(""), Some("fondation.output-gone:101")),
        "Output is no longer available."
    );
    assert_eq!(
        output(None, Some("fondation.output-gone:100")),
        "No output."
    );
    assert_eq!(
        output(None, Some("HTTP 500")),
        "Couldn't load output: HTTP 500"
    );
    let cut = |n: usize| timeline_command_output(Some("x".repeat(n)), None, Some(0), 0);
    assert!(cut(1024 * 1024 - 4).is_cut && !cut(1024 * 1024 - 5).is_cut);
    assert_eq!(cut(1).exit_line, None);
}

#[test]
fn retry_results_and_ages() {
    use TimelineRetryOutcome as O;
    let result = |status| {
        let r = timeline_retry_result(status);
        (r.outcome, r.shows_refusal)
    };
    assert_eq!(result(200), (O::Started, false));
    assert_eq!(result(404), (O::Unsupported, false));
    assert_eq!(
        (result(409), result(429)),
        ((O::Refused, false), (O::Refused, true))
    );
    assert_eq!(
        (result(422), result(500)),
        ((O::Refused, true), (O::Refused, false))
    );
    let age = |s: i64| timeline_failure_age(0, s * 1000);
    assert_eq!(age(20).as_deref(), Some("now"));
    assert_eq!(age(300).as_deref(), Some("5 min ago"));
    assert_eq!(age(7_200).as_deref(), Some("2 hr ago"));
    assert_eq!(age(86_400), None);
}

#[test]
fn working_row() {
    use WorkingIndicator as W;
    let auto = |theme, id: &str| working_indicator(W::Auto, theme, id.into());
    assert_eq!(
        working_indicator(W::Minimal, TimelineTheme::Claude, "x".into()),
        W::Minimal
    );
    assert_eq!(auto(TimelineTheme::Codex, "claude"), W::Codex);
    assert_eq!(auto(TimelineTheme::Fondation, "My-OpenAI"), W::Codex);
    assert_eq!(auto(TimelineTheme::Fondation, "anthropic-2"), W::Claude);
    assert_eq!(auto(TimelineTheme::Fondation, "gemini"), W::Fondation);

    let hint = |style, layout, elapsed, tokens| {
        working_row_text(style, layout, Some(0.0), elapsed, tokens, "".into()).hint
    };
    let (mac, phone) = (TimelineLayout::Desktop, TimelineLayout::Mobile);
    assert_eq!(
        hint(W::Codex, mac, Some(15), None),
        "(15s • esc to interrupt)"
    );
    assert_eq!(hint(W::Codex, mac, None, None), "(esc to interrupt)");
    assert_eq!(hint(W::Codex, phone, Some(15), None), "(15s)");
    assert_eq!(hint(W::Codex, phone, None, None), "");
    assert_eq!(
        hint(W::Claude, mac, Some(12), Some(1_240)),
        "(12s · ↑ 1.2k tokens · esc to interrupt)"
    );
    assert_eq!(
        hint(W::Claude, phone, Some(12), Some(940)),
        "(12s · ↑ 940 tokens)"
    );
    assert_eq!(hint(W::Claude, phone, None, None), "");
    assert_eq!(hint(W::Minimal, mac, Some(65), None), "1m 5s");

    let row = |t, seed: &str| working_row_text(W::Claude, phone, t, None, None, seed.into());
    // "ab" is 97 + 98 = 195, and 195 % 22 is 19.
    assert_eq!(row(Some(0.0), "ab").word, "Finagling…");
    assert_eq!(row(Some(3.3), "ab").word, "Hatching…");
    assert_eq!(row(Some(0.3), "").mark.as_deref(), Some("✳"));
    assert_eq!(row(None, "").mark.as_deref(), Some("✻"));
}

#[test]
fn mark_and_sizes() {
    assert_eq!(working_mark_angle(0.0, 0.0), 0.0);
    assert!((working_mark_angle(0.625, 0.0) - 180.0).abs() < 1e-9);
    assert_eq!(working_mark_angle(2.0, 0.0), 360.0);
    assert!((working_mark_angle(-1.975, 0.0) - 180.0).abs() < 1e-9);
    assert!((working_word_band(1.2, 2.4) - 0.5).abs() < 1e-9);
    let phone = reading_metrics(TimelineLayout::Mobile, 1.1);
    assert_eq!(
        (phone.message, phone.reply_actions_gap, phone.timeline_gap),
        (19.0, 12.0, 22.0)
    );
    let mac = reading_metrics(TimelineLayout::Desktop, 1.25);
    assert_eq!((mac.message, mac.reply_actions_gap), (19.0, 8.0));
}
