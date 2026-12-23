use super::super::status::*;
use super::*;

fn waiting(pending: u32, request: Option<&str>) -> Thread {
    let mut t = thread(json!({ "kind": "awaiting_input", "run_id": "r1" }));
    t.pending_approvals = pending;
    t.pending_request_kind = request.map(Into::into);
    t
}

const NONE: [Arc<Item>; 0] = [];

fn kind_of(l: Option<ThreadStatusLine>) -> Option<ThreadStatusKind> {
    l.map(|l| l.kind)
}

#[test]
fn idle_thread_has_no_line() {
    assert_eq!(line(&thread(json!({ "kind": "idle" })), &NONE, false), None);
}

#[test]
fn working_shows_timer_start_and_current_step() {
    let t = thread(json!({ "kind": "running", "run_id": "r1", "started_at_ms": 1_000_000 }));
    let items = [item(
        "a",
        json!({ "type": "command_execution", "command": "swift test\n--filter X" }),
    )];
    let l = line(&t, &items, false).unwrap();
    assert_eq!(
        (l.kind, l.title.as_str()),
        (ThreadStatusKind::Working, "Working")
    );
    assert_eq!(l.detail.as_deref(), Some("Running swift test"));
    assert_eq!((l.started_at_ms, l.needs_you), (Some(1_000_000), false));
    assert_eq!(l.announcement, "Working, Running swift test");
    let compacting = thread(json!({ "kind": "compacting", "run_id": "r1" }));
    let l = line(&compacting, &items, false).unwrap();
    assert_eq!(l.detail.as_deref(), Some("Compacting the conversation"));
}

#[test]
fn step_ignores_older_runs_and_prefers_active_todo() {
    let older = run_item(
        "o",
        "r0",
        json!({ "type": "file_change", "path": "/a/b/Old.swift" }),
    );
    assert_eq!(current_step(&[older], Some("r1")), None);
    let todo = json!({ "type": "todo_list", "items": [
        { "title": "Read code", "status": "completed" }, { "title": "Run tests", "status": "in_progress" }] });
    let items = [
        item("t", todo),
        item(
            "f",
            json!({ "type": "file_change", "path": "/a/b/New.swift" }),
        ),
    ];
    assert_eq!(
        current_step(&items, Some("r1")).as_deref(),
        Some("Run tests")
    );
    assert_eq!(
        current_step(&items[1..], Some("r1")).as_deref(),
        Some("Editing New.swift")
    );
}

#[test]
fn steps_in_words() {
    let long = "x".repeat(50);
    for (kind, words) in [
        (json!({ "type": "command_execution" }), "Running a command"),
        (
            json!({ "type": "command_execution", "command": long }),
            &format!("Running {}…", "x".repeat(39)),
        ),
        (json!({ "type": "file_change" }), "Editing files"),
        (json!({ "type": "file_search" }), "Searching files"),
        (json!({ "type": "web_search" }), "Searching the web"),
        (
            json!({ "type": "dynamic_tool", "name": "device_list" }),
            "Listing simulators and emulators",
        ),
        (
            json!({ "type": "dynamic_tool", "name": "mcp__x__go" }),
            "Using go",
        ),
        (json!({ "type": "dynamic_tool" }), "Using a tool"),
        (
            json!({ "type": "subagent", "role": "Explore" }),
            "Running Explore",
        ),
        (
            json!({ "type": "subagent", "subagent_name": "" , "role": "x"}),
            "Running a subagent",
        ),
        (json!({ "type": "reasoning" }), "Thinking"),
        (
            json!({ "type": "assistant_message", "streaming": true }),
            "Writing the reply",
        ),
        (
            json!({ "type": "compaction" }),
            "Compacting the conversation",
        ),
    ] {
        assert_eq!(
            current_step(&[item("i", kind)], None).as_deref(),
            Some(words)
        );
    }
    let done = item("i", json!({ "type": "assistant_message", "text": "x" }));
    assert_eq!(current_step(&[done], None), None);
}

fn approval() -> Arc<Item> {
    item(
        "c",
        json!({ "type": "approval_request", "request_id": "req1", "title": "Run a command",
        "command": "git push origin main" }),
    )
}

#[test]
fn open_approval_needs_you_with_target() {
    let t = waiting(1, Some("approval"));
    let l = line(&t, &[approval()], false).unwrap();
    assert_eq!(
        (l.kind, l.title.as_str()),
        (ThreadStatusKind::NeedsApproval, "Needs your OK")
    );
    assert_eq!(l.detail.as_deref(), Some("git push origin main"));
    assert!(l.needs_you);
    // Without the page, the summary still says it waits.
    assert_eq!(
        kind_of(line(&t, &NONE, false)),
        Some(ThreadStatusKind::NeedsApproval)
    );
    let decided = item(
        "c",
        json!({ "type": "approval_request", "request_id": "r", "decision": "approve_once" }),
    );
    assert!(open_approval(&[decided]).is_none());
}

#[test]
fn strip_stays_quiet_while_the_card_is_on_the_page() {
    let t = waiting(1, Some("approval"));
    assert_eq!(strip(&t, &[approval()], false, true), None);
    assert_eq!(
        kind_of(strip(&t, &NONE, false, true)),
        Some(ThreadStatusKind::NeedsApproval)
    );
    for kind in ["running", "starting"] {
        let w = thread(json!({ "kind": kind }));
        assert_eq!(
            kind_of(line(&w, &NONE, false)),
            Some(ThreadStatusKind::Working)
        );
        assert_eq!(strip(&w, &NONE, false, true), None);
    }
}

#[test]
fn question_and_placeholders() {
    let q = waiting(0, Some("user_input"));
    assert_eq!(line(&q, &NONE, false).unwrap().title, "Question for you");
    assert_eq!(placeholder(&q), Some("Type your answer"));
    assert_eq!(
        placeholder(&waiting(1, None)),
        Some("Answer above, or type to redirect")
    );
    assert_eq!(placeholder(&waiting(0, None)), Some("Type your answer"));
    assert_eq!(placeholder(&thread(json!({ "kind": "running" }))), None);
}

#[test]
fn question_counted_as_pending_is_still_a_question() {
    let q = waiting(1, Some("user_input"));
    let card = item(
        "q",
        json!({ "type": "user_input_request", "request_id": "req2" }),
    );
    let answer = Some(ThreadStatusKind::NeedsAnswer);
    assert_eq!(kind_of(line(&q, &NONE, false)), answer);
    assert_eq!(placeholder(&q), Some("Type your answer"));
    assert_eq!(
        kind_of(line(&q, std::slice::from_ref(&card), false)),
        answer
    );
    assert_eq!(strip(&q, &[card], false, true), None);
    assert_eq!(kind_of(strip(&q, &NONE, false, true)), answer);
}

#[test]
fn only_an_actionable_question_replaces_the_composer() {
    let t = waiting(1, Some("user_input"));
    let request = json!({ "type": "user_input_request", "request_id": "q1" });
    let live = item("current", request.clone());
    let stale = run_item("old", "r0", request);
    let answered = item(
        "answered",
        json!({ "type": "user_input_request", "request_id": "q2", "answer": "yes" }),
    );
    let card = |t: &Thread, items: &[Arc<Item>]| answer_card(t, items).map(|i| i.id.clone());
    assert_eq!(
        card(&t, &[stale.clone(), live.clone()]).as_deref(),
        Some("current")
    );
    assert_eq!(card(&t, &[stale, answered, approval()]), None);
    assert_eq!(card(&t, &[]), None);
    let running = thread(json!({ "kind": "running", "run_id": "r1" }));
    assert_eq!(card(&running, std::slice::from_ref(&live)), None);
    assert_eq!(
        card(&waiting(2, Some("approval")), &[approval(), live]),
        None
    );
}

#[test]
fn failure_row_owns_recovery_and_an_offscreen_failure_can_be_located() {
    let t = thread(json!({ "kind": "failed", "message": "boom", "run_id": "r1" }));
    let shown = |items: &[Arc<Item>], read_only, away| kind_of(strip(&t, items, read_only, away));
    let failed = Some(ThreadStatusKind::Failed);
    for code in ["provider_error", "daemon_restarted"] {
        let error = [item(
            "e",
            json!({ "type": "error", "code": code, "message": "Failed" }),
        )];
        assert_eq!(shown(&error, false, false), None);
        assert_eq!(shown(&error, false, true), failed);
        assert_eq!(shown(&error, true, false), Some(ThreadStatusKind::ReadOnly));
    }
    assert_eq!(shown(&[], false, false), failed);
    let previous = run_item(
        "old",
        "r0",
        json!({ "type": "error", "message": "Earlier" }),
    );
    assert_eq!(shown(&[previous], false, false), failed);
}

#[test]
fn failed_and_read_only() {
    let t = thread(json!({ "kind": "failed", "message": "boom" }));
    let l = line(&t, &NONE, false).unwrap();
    assert_eq!(
        (l.kind, l.title.as_str()),
        (ThreadStatusKind::Failed, "Failed")
    );
    assert!(l.detail.is_some_and(|d| !d.is_empty()));
    assert_eq!(
        line(&t, &NONE, true).unwrap().title,
        "View only on this connection"
    );
}

#[test]
fn working_becomes_last_seen_when_disconnected() {
    let t = thread(json!({ "kind": "running", "started_at_ms": 5 }));
    let l = line(&t, &NONE, false).unwrap();
    assert_eq!(l.clone().when_connected(true), l);
    let seen = l.when_connected(false);
    assert!(seen.stale);
    assert_eq!(
        (seen.title.as_str(), seen.started_at_ms, seen.detail),
        ("Last seen working", None, None)
    );
    let ask = line(&waiting(1, None), &NONE, false).unwrap();
    assert_eq!(ask.clone().when_connected(false), ask);
}

#[test]
fn a_thread_off_screen_has_its_line() {
    let json = thread_value(json!({ "kind": "running" })).to_string();
    let l = thread_status_line(json, false, false).unwrap().unwrap();
    assert_eq!(l.title, "Last seen working");
    assert!(thread_status_line("{".into(), false, true).is_err());
}

// InlineWorkingTests

#[test]
fn inline_row_carries_the_step() {
    let running = thread(json!({ "kind": "running", "run_id": "r1" }));
    let command = item(
        "c",
        json!({ "type": "command_execution", "command": "swift test" }),
    );
    let detail = |t: &Thread, items: &[Arc<Item>]| inline_detail(t, items);
    assert_eq!(
        detail(&running, std::slice::from_ref(&command)).as_deref(),
        Some("Running swift test")
    );
    assert_eq!(detail(&running, &[]), None);
    assert_eq!(
        detail(&running, &[item("r", json!({ "type": "reasoning" }))]),
        None
    );
    let starting = thread(json!({ "kind": "starting", "run_id": "r1" }));
    assert_eq!(detail(&starting, &[]).as_deref(), Some("Setting up"));
    assert_eq!(detail(&thread(json!({ "kind": "idle" })), &[command]), None);
}

// FondationTimelineStyleTests

#[test]
fn activity_label_follows_the_last_item() {
    let label = |kind| activity_label(Some(&item("i", kind)));
    assert_eq!(activity_label(None), "Working");
    for (kind, words) in [
        (
            json!({ "type": "command_execution", "command": "ls" }),
            "Running a command",
        ),
        (
            json!({ "type": "command_execution", "command": "ls", "exit_code": 0 }),
            "Working",
        ),
        (json!({ "type": "reasoning" }), "Thinking"),
        (
            json!({ "type": "file_change", "path": "a.swift" }),
            "Editing a file",
        ),
        (json!({ "type": "web_search" }), "Searching the web"),
        (json!({ "type": "file_search" }), "Searching files"),
        (
            json!({ "type": "dynamic_tool", "name": "x" }),
            "Using a tool",
        ),
        (
            json!({ "type": "mcp_tool_call", "name": "device_list", "status": "done" }),
            "Listed simulators and emulators",
        ),
        (json!({ "type": "subagent" }), "Running an agent"),
        (json!({ "type": "todo_list" }), "Planning"),
        (json!({ "type": "assistant_message" }), "Writing"),
        (json!({ "type": "checkpoint" }), "Working"),
    ] {
        assert_eq!(label(kind), words);
    }
    let detail = |kind| activity_detail(Some(&item("i", kind)));
    assert_eq!(
        detail(json!({ "type": "command_execution", "command": " ls -la " })).as_deref(),
        Some("ls -la")
    );
    assert_eq!(
        detail(json!({ "type": "mcp_tool_call", "name": "mcp__a__b" })).as_deref(),
        Some("b")
    );
    assert_eq!(detail(json!({ "type": "reasoning" })), None);
}
