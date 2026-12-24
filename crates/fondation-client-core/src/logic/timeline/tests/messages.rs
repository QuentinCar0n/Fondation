use super::super::machines::derived_setup;
use super::super::message::{MessageContext, skill_mentions, user_message};
use super::*;

fn message_with(kind: Value, mobile: bool, skills: &[String]) -> TimelineUserMessage {
    let cx = MessageContext {
        mobile,
        running: false,
        has_checkpoint: true,
        unread_steer: true,
        expanded: false,
        skills,
    };
    user_message(&item("m1", kind), &cx)
}

fn message(text: &str) -> TimelineUserMessage {
    message_with(json!({ "type": "user_message", "text": text }), true, &[])
}

#[test]
fn a_message_splits_into_its_parts() {
    let quote = "[Assistant quote](fondation-citation://v1/e/t/m?text=hey&start=0&end=3)";
    let context = "[Context: a.rs](fondation-context://v1/ctx_1)";
    let health = "<health_summary days=\"30\">\nSteps: 1\n</health_summary>";
    let m = message(&format!("{quote}\n{context}\nWhy?\n\n{health}\n"));
    assert_eq!(m.citations[0].label, "hey");
    assert_eq!(m.contexts[0].context_id, "ctx_1");
    assert_eq!(m.text, "Why?");
    assert_eq!(m.health_summary.as_deref(), Some(health));
    assert!(m.shows_text && m.has_bubble && m.can_edit && m.can_revert_files);
    assert_eq!(m.link, "fondation://thread/t1?message=m1");
    assert!(!message(quote).shows_text);
    let only_health = message(health);
    assert!(!only_health.has_bubble);
    let quoted = "What does <health_summary> do?";
    assert_eq!(message(quoted).text, quoted);
}

#[test]
fn long_messages_are_cut_to_twelve_lines() {
    let limit = |text: String| {
        let m = message(&text);
        (m.is_long, m.line_limit)
    };
    assert_eq!(limit("é".repeat(900)), (false, None));
    assert_eq!(limit("é".repeat(901)), (true, Some(12)));
    assert_eq!(limit("a\n".repeat(13)), (false, None));
    assert_eq!(limit("a\n".repeat(14)), (true, Some(12)));
}

#[test]
fn senders_and_their_folds() {
    let from = |sender: Value, mobile| {
        let kind =
            json!({ "type": "user_message", "text": "\n  First line \nmore", "sender": sender });
        message_with(kind, mobile, &[]).sender
    };
    let agent = json!({ "attribution": "agent", "label": " Fix CI ", "thread_id": "t9" });
    let s = from(agent.clone(), true).unwrap();
    assert_eq!(
        (s.label.as_str(), s.thread_id.as_deref()),
        ("Fix CI", Some("t9"))
    );
    let fold = s.fold.unwrap();
    assert_eq!(fold.accessibility_label, "Fix CI: First line");
    assert_eq!(fold.hint_closed, "Double tap to show the message.");
    assert!(from(agent, false).unwrap().fold.is_none());
    let task = from(json!({ "attribution": "automation", "task_id": "k" }), true).unwrap();
    assert!(task.opens_automation);
    assert_eq!(
        (task.label.as_str(), task.fold.unwrap().summary.as_str()),
        ("Automation", "First line")
    );
    let named = from(
        json!({ "attribution": "automation", "label": "Daily" }),
        true,
    )
    .unwrap();
    assert_eq!(named.fold.unwrap().accessibility_label, "Automation: Daily");
    let guest = from(json!({ "attribution": "guest" }), true).unwrap();
    assert_eq!(
        (guest.accessibility_label.as_str(), guest.fold),
        ("Guest (guest)", None)
    );
    assert_eq!(
        from(json!({ "attribution": "app" }), true).unwrap().label,
        "Sent by Fondation"
    );
    assert!(from(json!({ "attribution": "user" }), true).is_none());
}

#[test]
fn skill_chips_start_a_word() {
    let skills = strings(&["test", "a:b.c"]);
    let found = |text: &str| -> Vec<(u32, u32, String)> {
        let m = skill_mentions(text, &skills);
        m.into_iter().map(|m| (m.start, m.end, m.name)).collect()
    };
    assert_eq!(
        found("$test and 👋 $a:b.c."),
        [(0, 5, "test".into()), (13, 19, "a:b.c".into())]
    );
    assert!(found("a$test \"$test\" $$test $testing $-test").is_empty());
    assert_eq!(found("x\n$test").len(), 1);
    assert!(skill_mentions("$test", &[]).is_empty());
}

fn asset(name: &str, mime: &str, size: u64) -> TimelineAsset {
    TimelineAsset {
        hash_blake3: "h".into(),
        filename: name.into(),
        mime: mime.into(),
        size_bytes: size,
    }
}

#[test]
fn attachments_in_words() {
    let words = |a: TimelineAsset, mobile| {
        let a = timeline_attachment(a, mobile);
        (a.value, a.accessibility_label)
    };
    let s = |a: &str, b: &str| (a.to_string(), b.to_string());
    let (mac, phone) = (false, true);
    assert_eq!(
        words(asset("r.PDF", "application/pdf", 1_234_567), mac),
        s("PDF, 1.2 MB", "File attachment, r.PDF, 1.2 MB")
    );
    assert_eq!(
        words(asset("a.png", "image/png", 2_000), phone),
        s("PNG, 2 KB", "Open a.png")
    );
    assert_eq!(
        words(asset("a.png", "image/png", 2_000), mac).1,
        "Image attachment, a.png, 2 KB"
    );
    assert_eq!(
        words(asset("a.mov", "video/quicktime", 2_000), mac).1,
        "Play a.mov"
    );
    assert_eq!(
        words(asset("LICENSE", "text/plain", 1), phone).0,
        "File, 1 byte"
    );
    assert_eq!(words(asset("a.extension", "x", 1), phone).0, "File, 1 byte");
    // Images come first.
    let kind = json!({ "type": "user_message", "text": "", "attachments": [
        asset("a.txt", "text/plain", 1), asset("b.png", "image/png", 1), asset("c.png", "image/png", 1)] });
    let names: Vec<_> = message_with(kind, true, &[])
        .attachments
        .into_iter()
        .map(|a| a.asset.filename)
        .collect();
    assert_eq!(names, ["b.png", "c.png", "a.txt"]);
}

#[test]
fn downloads_do_not_overwrite() {
    let name = |file: &str, taken: &[&str]| timeline_download_name(file.into(), strings(taken));
    assert_eq!(name("report.pdf", &[]), "report.pdf");
    assert_eq!(
        name("report.pdf", &["report.pdf", "report (1).pdf"]),
        "report (2).pdf"
    );
    assert_eq!(name("LICENSE", &["LICENSE"]), "LICENSE (1)");
}

#[test]
fn steer_markers() {
    let label = |unread, mobile| timeline_steer(unread, mobile, None, false).label;
    assert_eq!(
        label(true, false).as_deref(),
        Some("Steered · waiting to be read")
    );
    assert_eq!(label(false, false).as_deref(), Some("Steered"));
    assert_eq!(label(true, true).as_deref(), Some("Waiting to be read"));
    assert_eq!(label(false, true), None);
    let help = |unread, record: Option<&str>, queued| {
        timeline_steer(unread, true, record.map(Into::into), queued).help
    };
    assert_eq!(help(false, None, false), "Steered the active turn");
    assert!(help(true, None, false).ends_with("between steps, after a running command finishes."));
    assert_eq!(
        help(true, Some("Steered: urgent"), true),
        "Steered: urgent. Also queued to run after this turn."
    );
}

fn handoff_item(status: Option<&str>) -> Value {
    item_value(
        "h",
        "r1",
        1,
        0,
        json!({ "type": "handoff_request", "request_id": "q", "target_env_id": "b", "status": status,
        "candidates": [
            { "environment_id": "a", "label": "Mac", "linked": true, "has_project": true },
            { "environment_id": "b", "label": "Linux", "linked": true, "can_clone": true, "reason": "No project" },
            { "environment_id": "c", "label": "Old", "reason": "Offline" },
            { "environment_id": "d", "label": "New", "has_project": true }] }),
    )
}

#[test]
fn handoff_requests() {
    let request = |v: &Value| super::super::machines::handoff_request(&read(v));
    let r = request(&handoff_item(None));
    let titles: Vec<_> = r
        .options
        .iter()
        .map(|o| (o.title.as_str(), o.selectable))
        .collect();
    assert_eq!(
        titles,
        [
            ("Mac", true),
            ("Linux", true),
            ("Old: Offline", false),
            ("New", true)
        ]
    );
    assert_eq!(
        (r.selected.as_deref(), r.pending, r.answer),
        (Some("b"), true, None)
    );
    assert_eq!(
        request(&handoff_item(Some("declined"))).answer.as_deref(),
        Some("Not moved")
    );
    assert_eq!(
        request(&handoff_item(Some("accepted:a"))).answer.as_deref(),
        Some("Moving to Mac")
    );
    assert_eq!(
        request(&handoff_item(Some("accepted:z"))).answer.as_deref(),
        Some("Moving to z")
    );
    let action = |picked: Option<&str>| {
        let m = handoff_move(handoff_item(None).to_string(), picked.map(Into::into)).unwrap();
        (m.action, m.title, m.environment_id.is_some())
    };
    let s = |a: &str, t: &str, on| (a.to_string(), t.to_string(), on);
    assert_eq!(action(None), s("clone_move", "Add project and move", true));
    assert_eq!(action(Some("a")), s("move", "Move", true));
    assert_eq!(action(Some("d")), s("link_move", "Link and move", true));
    assert_eq!(action(Some("c")), s("move", "Move", false));
    let old = item_value(
        "h",
        "r1",
        1,
        0,
        json!({ "type": "handoff_request", "target_env_id": "env" }),
    );
    assert_eq!(request(&old).options[0].title, "env");
}

#[test]
fn access_levels() {
    let all = link_access_levels(false);
    let ids: Vec<_> = all.iter().map(|l| l.id.as_str()).collect();
    assert_eq!(
        ids,
        [
            "read-only",
            "approval-required",
            "auto-accept-edits",
            "auto",
            "full-access"
        ]
    );
    assert!(all[1].is_default && all.iter().filter(|l| l.is_default).count() == 1);
    assert_eq!(link_access_levels(true)[0].label, "Supervised");
}

#[test]
fn link_requests() {
    let title = |kind| super::super::machines::link_request(&item("l", kind)).title;
    let url = "https://mac.tail.ts.net:7433/x";
    assert_eq!(
        title(json!({ "type": "link_request", "url": url })),
        "Link mac.tail.ts.net to this environment"
    );
    assert_eq!(
        title(json!({ "type": "link_request", "url": "" })),
        "Link a machine to this environment"
    );
    assert_eq!(
        title(json!({ "type": "link_request", "url": url, "approved": true })),
        "Linked mac.tail.ts.net"
    );
    assert_eq!(
        title(json!({ "type": "link_request", "approved": true })),
        "Linked a machine"
    );
    assert_eq!(
        title(json!({ "type": "link_request", "approved": false })),
        "Declined"
    );
    assert_eq!(link_destination("  not a url ".into()), "not a url");
    // The host of the connection, not the one the text seems to name.
    for (address, host) in [
        ("https://evil.example\\@studio.local/", "evil.example"),
        ("https://studio.local@evil.example/", "evil.example"),
        ("http://[::1]:7433", "::1"),
    ] {
        assert_eq!(link_destination(address.into()), host);
    }
}

#[test]
fn link_sheet_is_ready_when_nothing_is_missing() {
    let machine = |id: &str, linked| LinkMachine {
        id: id.into(),
        label: id.into(),
        linked,
    };
    let peers = || vec![machine("mac", true)];
    let known = || vec![machine("mac", false), machine("pc", false)];
    let sheet = |input| link_sheet(peers(), known(), input);
    let none = LinkSheetInput::default;
    let start = sheet(none());
    assert_eq!(
        (start.machines.len(), start.selected.as_deref(), start.ready),
        (2, None, false)
    );
    assert!(start.machines[0].linked && start.picks_machine);
    let mac = sheet(LinkSheetInput {
        choice: Some("mac".into()),
        ..none()
    });
    assert!(mac.ready && mac.uses_existing);
    assert_eq!(
        (mac.button.as_str(), mac.title.as_str()),
        ("Use this link", "Link a machine")
    );
    let pc = LinkSheetInput {
        choice: Some("pc".into()),
        ..none()
    };
    let waiting = sheet(pc.clone());
    assert!(waiting.waiting && !waiting.ready);
    let typed = sheet(LinkSheetInput {
        manual_for: Some(waiting.target_key.clone()),
        code: "123".into(),
        code_for: waiting.target_key,
        ..pc
    });
    assert!(typed.ready && !typed.waiting);
    // The agent gave an address: a code typed for another target does not count.
    let url = LinkSheetInput {
        url: Some("https://a.b/".into()),
        address: " https://a.b/ ".into(),
        code: "123".into(),
        code_for: "other".into(),
        ..none()
    };
    let s = sheet(url.clone());
    assert_eq!(
        (s.title.as_str(), s.address_warning.as_deref()),
        ("Link a.b", Some("a.b"))
    );
    assert!(s.needs_address && !s.ready);
    assert!(
        sheet(LinkSheetInput {
            code_for: s.target_key,
            ..url
        })
        .ready
    );
    // The only machine is chosen.
    assert_eq!(
        link_sheet(peers(), vec![], none()).selected.as_deref(),
        Some("mac")
    );
}

#[test]
fn worktree_setups() {
    let setup = |phase: &str, script: &str| {
        let json = json!({ "phase": phase, "setup_script_name": "Bootstrap", "started_at_ms": 5, "stages": [
            { "id": "fetch", "status": "done" }, { "id": "x" }, { "id": "setup-script", "status": script, "tail": ["a"] }, { "id": "agent", "status": "pending" }] });
        worktree_setup(json.to_string()).unwrap()
    };
    let running = setup("running", "running");
    assert_eq!(
        (
            running.headline.as_str(),
            running.summary,
            running.setup_script_running
        ),
        ("Setting up worktree…", None, true)
    );
    let labels: Vec<_> = running.stages.iter().map(|s| s.label.as_str()).collect();
    assert_eq!(labels, ["Fetch base branch", "Bootstrap", "Start agent"]);
    let words = |phase, script| {
        let s = setup(phase, script);
        (s.headline, s.summary.unwrap_or_default())
    };
    let s = |a: &str, b: &str| (a.to_string(), b.to_string());
    assert_eq!(words("done", "done"), s("Worktree ready", ""));
    assert_eq!(
        words("done", "failed"),
        s("Setup script failed", "Worktree ready, setup script failed")
    );
    assert_eq!(
        words("failed", "done"),
        s("Worktree setup failed", "Worktree setup failed")
    );
    assert_eq!(
        words("cancelled", "done"),
        s("Worktree setup cancelled", "Worktree setup cancelled")
    );
    assert_eq!(worktree_setup(r#"{"phase":"done"}"#.into()), None);
    let mut t = thread(json!({ "kind": "idle" }));
    assert_eq!(derived_setup(&t, None), None);
    t.worktree_path = Some("/w".into());
    let d = derived_setup(&t, Some(" make ")).unwrap();
    assert_eq!(
        (d.setup_script_command.as_deref(), d.headline.as_str()),
        (Some("make"), "Worktree ready")
    );
    assert_eq!(
        derived_setup(&t, Some(" ")).unwrap().stages[3].status,
        "skipped"
    );
}

fn provider(id: &str, label: &str, driver: &str, has_color: bool) -> TimelineProvider {
    TimelineProvider {
        instance_id: id.into(),
        label: label.into(),
        driver_kind: driver.into(),
        has_color,
        models: vec![TimelineProviderModel {
            id: "opus".into(),
            label: "Claude Opus 5.5".into(),
        }],
    }
}

#[test]
fn handoffs_name_the_model_then_the_account() {
    let providers = vec![
        provider("c1", "Personal", "claudeCode", false),
        provider("c2", "Work", "claudeCode", false),
        provider("x", "Codex", "codex", false),
    ];
    let side = |id: &str, model: Option<&str>| TimelineHandoffSide {
        instance_id: id.into(),
        model: model.map(Into::into),
    };
    let show = |from, to| timeline_handoff(vec![from], to, false, providers.clone());
    let h = show(side("c1", Some("anthropic|opus")), side("c2", Some("opus")));
    assert_eq!(h.destination.label, "Opus 5.5");
    assert!(h.destination.shows_account && h.destination.shows_badge);
    assert_eq!(h.destination.color, Some(0xD97757));
    assert_eq!(
        h.accessibility_label,
        "Context handoff, Personal Opus 5.5 to Work Opus 5.5"
    );
    let h = show(side("c1", Some("Default")), side("x", Some("gpt")));
    assert_eq!(
        (h.sources[0].label.as_str(), h.destination.label.as_str()),
        ("Personal", "gpt")
    );
    assert!(
        !h.destination.shows_badge && !h.destination.shows_account && h.destination.color.is_none()
    );
    let pending = timeline_handoff(vec![], side("gone", None), true, vec![]);
    assert_eq!(pending.accessibility_label, "Context handoff pending, gone");
    let switch = json!({ "type": "handoff", "from_provider": "c1", "to_provider": "c1", "from_model": "opus", "to_model": "sonnet" });
    let h = super::super::handoff::item_handoff(&item("h", switch), &providers);
    assert!(h.is_model_switch);
    assert_eq!(h.note, "Opus 5.5 → sonnet");
    assert_eq!(h.accessibility_label, "Model changed: Opus 5.5 to sonnet");
}
