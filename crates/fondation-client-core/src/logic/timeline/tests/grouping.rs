use super::super::blocks::{Block, build, stats};
use super::super::filter::{FailureStreaks, failed_provider, fold_proactive, hide_tool_calls};
use super::super::plans::{arrange, latest_per_run, place, plan, source_id, step_state};
use super::super::status::handled_since;
use super::*;

// FondationTimelineStyleTests

#[test]
fn todo_status_maps_to_step_state() {
    use PlanStepState as S;
    for (status, state) in [
        ("in_progress", S::Active),
        ("inProgress", S::Active),
        ("in-progress", S::Active),
        ("completed", S::Done),
        ("done", S::Done),
        ("pending", S::Pending),
        ("", S::Pending),
    ] {
        assert_eq!(step_state(status), state, "{status}");
    }
}

fn steps(states: &[&str]) -> Value {
    let step = |(i, s): (usize, &&str)| json!({ "title": format!("S{}", i + 1), "status": s });
    states.iter().enumerate().map(step).collect()
}

#[test]
fn checklist_keeps_order_and_repeated_titles() {
    let entries = json!([{ "title": "A", "status": "completed" }, { "title": "A", "status": "in_progress" }, { "title": "B", "status": "pending" }]);
    let p = plan(
        &item("p", json!({ "type": "todo_list", "items": entries })),
        None,
        None,
    );
    let shown: Vec<_> = p
        .steps
        .iter()
        .map(|s| (s.title.as_str(), s.spoken.as_str()))
        .collect();
    assert_eq!(shown, [("A", "Done"), ("A", "Paused"), ("B", "To do")]);
}

#[test]
fn work_sentence() {
    let items = [
        item(
            "a",
            json!({ "type": "command_execution", "command": "a", "exit_code": 0 }),
        ),
        item(
            "b",
            json!({ "type": "command_execution", "command": "b", "exit_code": 1 }),
        ),
        item("c", json!({ "type": "file_change", "path": "x" })),
        item("d", json!({ "type": "web_search", "query": "q" })),
    ];
    assert_eq!(
        stats(&items).sentence,
        "Ran 2 commands, edited 1 file, used 1 tool, 1 failed"
    );
    assert_eq!(
        stats(&[item("r", json!({ "type": "reasoning" }))]).sentence,
        ""
    );
}

#[test]
fn stats_count_commands_files_lines_tools_and_failures() {
    let items = [
        item(
            "a",
            json!({ "type": "command_execution", "command": "ls", "exit_code": 0 }),
        ),
        item(
            "b",
            json!({ "type": "command_execution", "command": "false", "exit_code": 1 }),
        ),
        item(
            "c",
            json!({ "type": "file_change", "path": "x.swift", "added": 5, "removed": 2 }),
        ),
        item(
            "d",
            json!({ "type": "file_change", "path": "x.swift", "added": 1, "removed": 0 }),
        ),
        item(
            "e",
            json!({ "type": "file_change", "path": "y.swift", "added": 0, "removed": 3 }),
        ),
        item("f", json!({ "type": "web_search" })),
        item("g", json!({ "type": "reasoning", "text": "…" })),
    ];
    let s = stats(&items);
    assert_eq!((s.commands, s.failed, s.files), (2, 1, 2));
    assert_eq!((s.added, s.removed, s.tools), (6, 5, 1));
}

#[test]
fn only_the_latest_plan_of_a_turn_stays() {
    let todo = || json!({ "type": "todo_list", "items": [] });
    let mut items = vec![
        item("p1", todo()),
        item("c", json!({ "type": "command_execution", "command": "ls" })),
        item("p2", todo()),
        run_item("q1", "r2", todo()),
    ];
    latest_per_run(&mut items);
    assert_eq!(ids(&items), ["c", "p2", "q1"]);
}

/// A row in a short form: `work(a,b)`, `agents(a)`, or the id of the item.
fn shape(blocks: &[Block]) -> Vec<String> {
    let row = |b: &Block| {
        let list = ids(b.items()).join(",");
        match b {
            Block::Item(_) => list,
            Block::Work { .. } => format!("work({list})"),
            Block::Agents(_) => format!("agents({list})"),
        }
    };
    blocks.iter().map(row).collect()
}

#[test]
fn plan_leaves_the_fold_and_running_fold_hides() {
    let work = [
        item(
            "p",
            json!({ "type": "todo_list", "items": steps(&["pending"]) }),
        ),
        item("c", json!({ "type": "command_execution", "command": "ls" })),
        item("a", json!({ "type": "assistant_message", "text": "hi" })),
    ];
    let rows = |run, hide| shape(&build(&work, run, hide, TimelineLayout::Mobile));
    assert_eq!(rows(None, true), ["work(c)", "p", "a"]);
    assert_eq!(rows(Some("r1"), true), ["p", "a"]);
    assert_eq!(rows(Some("r1"), false), ["work(c,a)", "p"]);
}

#[test]
fn a_turn_folds_between_its_message_and_its_answer() {
    let user = json!({ "type": "user_message", "text": "Go" });
    let cmd = json!({ "type": "command_execution", "command": "ls", "exit_code": 0 });
    let answer = json!({ "type": "assistant_message", "text": "ok" });
    let values = [
        item_value("u", "r1", 1, 1_000, user),
        item_value("c1", "r1", 2, 5_000, cmd.clone()),
        item_value("n", "r1", 3, 6_000, answer.clone()),
        item_value(
            "ask",
            "r1",
            4,
            7_000,
            json!({ "type": "approval_request", "request_id": "q" }),
        ),
        item_value("c2", "r1", 5, 9_000, cmd),
        item_value("a", "r1", 6, 9_500, answer),
    ];
    let items: Vec<_> = values.iter().map(|v| Arc::new(read(v))).collect();
    let rows = build(&items, None, false, TimelineLayout::Mobile);
    assert_eq!(shape(&rows), ["u", "work(c1)", "n", "ask", "work(c2)", "a"]);
    let durations: Vec<i64> = rows
        .iter()
        .filter_map(|b| match b {
            Block::Work { duration_ms, .. } => Some(*duration_ms),
            _ => None,
        })
        .collect();
    // The first fold counts from the message, the next one its own span.
    assert_eq!(durations, [5_000, 500]);
    assert_eq!(rows[1].id(), "work_r1_c1");
}

#[test]
fn a_checkpoint_may_know_a_longer_duration() {
    let items = [
        item("c", json!({ "type": "command_execution", "command": "ls" })),
        item(
            "k",
            json!({ "type": "checkpoint", "git_ref": "abc", "duration_ms": 42_000 }),
        ),
    ];
    let rows = build(&items, None, false, TimelineLayout::Desktop);
    assert!(matches!(
        rows[0],
        Block::Work {
            duration_ms: 42_000,
            ..
        }
    ));
}

#[test]
fn sub_agents_group_on_a_phone_and_stand_alone_on_a_computer() {
    let agent = |child: Option<&str>| json!({ "type": "subagent", "child_thread_id": child });
    let items = [
        item("s1", agent(Some("t2"))),
        item("s2", agent(None)),
        run_item("s3", "r2", agent(Some("t3"))),
        run_item(
            "n",
            "r2",
            json!({ "type": "system_notice", "level": "fresh_session" }),
        ),
        run_item("k", "r2", json!({ "type": "thread_created" })),
        run_item(
            "m",
            "r2",
            json!({ "type": "dynamic_tool", "app_html": "<p>" }),
        ),
    ];
    let rows = |layout| shape(&build(&items, None, false, layout));
    assert_eq!(
        rows(TimelineLayout::Mobile),
        ["agents(s1,s2)", "agents(s3)", "n", "m"]
    );
    assert_eq!(
        rows(TimelineLayout::Desktop),
        ["s1", "work(s2)", "s3", "work(n)", "m"]
    );
}

// PlanCardTests

fn plan_item(id: &str, run: &str, at: i64, updated: i64, states: &[&str]) -> Arc<Item> {
    let mut v = item_value(
        id,
        run,
        at as u64,
        at,
        json!({ "type": "todo_list", "items": steps(states) }),
    );
    v["updated_at_ms"] = updated.into();
    Arc::new(read(&v))
}

fn at(id: &str, run: &str, at: i64, ty: &str) -> Arc<Item> {
    Arc::new(read(&item_value(
        id,
        run,
        at as u64,
        at,
        json!({ "type": ty }),
    )))
}

/// A first turn that left its plan open, then a second message.
fn second_turn(states: &[&str]) -> Vec<Arc<Item>> {
    vec![
        at("u1", "r1", 1, "user_message"),
        plan_item("p1", "r1", 2, 2, states),
        at("a1", "r1", 3, "assistant_message"),
        at("u2", "r2", 10, "user_message"),
        at("c2", "r2", 11, "command_execution"),
    ]
}

const OPEN: [&str; 3] = ["completed", "in_progress", "pending"];

fn arranged(mut items: Vec<Arc<Item>>, run: Option<&str>) -> Vec<Arc<Item>> {
    arrange(&mut items, run);
    items
}

#[test]
fn an_open_plan_follows_the_next_message_while_the_agent_works() {
    let out = arranged(second_turn(&OPEN), Some("r2"));
    assert_eq!(ids(&out), ["u1", "a1", "u2", "c2", "plan_carried_p1"]);
    let p = &out[4];
    assert_eq!(
        (p.run_id.as_str(), p.created_at_ms, p.ordinal),
        ("r2", 10, 11)
    );
    assert_eq!(place(p, Some("r2")), PlanPlace::Carried);
    assert_eq!(source_id(&p.id), "p1");
}

#[test]
fn the_plan_goes_back_when_the_turn_ends() {
    let items = second_turn(&OPEN);
    assert_eq!(arranged(items.clone(), None), items);
    assert_eq!(place(&items[1], None), PlanPlace::Still);
}

#[test]
fn a_finished_plan_stays_where_it_is() {
    let items = second_turn(&["completed", "done"]);
    assert_eq!(arranged(items.clone(), Some("r2")), items);
}

#[test]
fn a_new_plan_replaces_the_carried_one() {
    let mut items = second_turn(&OPEN);
    items.push(plan_item("p2", "r2", 12, 12, &["in_progress"]));
    assert_eq!(arranged(items.clone(), Some("r2")), items);
    assert_eq!(place(&items[5], Some("r2")), PlanPlace::Live);
}

#[test]
fn a_plan_the_agent_left_for_a_whole_turn_is_not_carried_again() {
    let mut items = second_turn(&OPEN);
    items.push(at("u3", "r3", 20, "user_message"));
    assert_eq!(arranged(items.clone(), Some("r3")), items);
}

#[test]
fn a_message_sent_during_the_turn_keeps_the_plan_below_it() {
    let last = |updated| {
        let items = vec![
            at("u1", "r1", 1, "user_message"),
            plan_item("p1", "r1", 2, updated, &["in_progress", "pending"]),
            at("steer", "r1", 10, "user_message"),
        ];
        arranged(items, Some("r1")).pop().unwrap()
    };
    assert_eq!(place(&last(5), Some("r1")), PlanPlace::Carried);
    let after = last(15);
    assert_eq!(after.id, "plan_moved_p1");
    assert_eq!(place(&after, Some("r1")), PlanPlace::Live);
    assert_eq!(source_id(&after.id), "p1");
}

#[test]
fn an_emptied_plan_has_no_row() {
    let items = vec![
        at("u1", "r1", 1, "user_message"),
        plan_item("p1", "r1", 2, 2, &[]),
    ];
    assert_eq!(ids(&arranged(items, Some("r1"))), ["u1"]);
}

#[test]
fn the_summary_names_the_current_step() {
    let summary = |states: &[&str]| plan(&plan_item("p", "r1", 1, 1, states), None, None);
    let open = summary(&OPEN);
    assert_eq!((open.count.as_str(), open.current), ("1 of 3", Some(2)));
    assert_eq!(open.current_title.as_deref(), Some("S2"));
    assert_eq!(
        summary(&["completed", "pending", "pending"]).current,
        Some(2)
    );
    let done = summary(&["completed", "done"]);
    assert_eq!(
        (done.count.as_str(), done.current, done.current_title),
        ("All done", None, None)
    );
}

#[test]
fn folds_are_kept_per_plan_and_message() {
    let folds = TimelineFolds::new();
    assert_eq!(folds.plan_open("p1"), None);
    folds.set_plan_open("p1".into(), false);
    assert_eq!(
        (folds.plan_open("p1"), folds.plan_open("p2")),
        (Some(false), None)
    );
    folds.set_message_open("m".into(), true);
    assert!(folds.is_message_open("m"));
    folds.set_message_open("m".into(), false);
    assert!(!folds.is_message_open("m"));
}

// WorkFoldExpansionTests

#[test]
fn a_running_fold_stays_open_when_its_first_item_changes() {
    let folds = TimelineFolds::new();
    let set = |first: &str, open| folds.set_work_open("r1".into(), first.into(), true, open);
    assert!(!folds.is_work_open("r1", "a", true));
    set("a", true);
    assert!(folds.is_work_open("r1", "b", true));
    assert!(folds.is_work_open("r1", "a", false));
    assert!(!folds.is_work_open("r2", "a", true));
    set("b", false);
    assert!(!folds.is_work_open("r1", "c", true));
}

#[test]
fn a_finished_fold_does_not_follow_the_live_one() {
    let folds = TimelineFolds::new();
    folds.set_work_open("r1".into(), "late".into(), true, true);
    assert!(!folds.is_work_open("r1", "early", false));
}

// TimelineDisplayPrefsTests

fn mixed() -> Vec<Arc<Item>> {
    vec![
        item("u", json!({ "type": "user_message", "text": "Go" })),
        item("think", json!({ "type": "reasoning", "text": "Hmm" })),
        item(
            "ok",
            json!({ "type": "command_execution", "command": "ls", "exit_code": 0 }),
        ),
        item(
            "ko",
            json!({ "type": "command_execution", "command": "make", "exit_code": 2 }),
        ),
        item(
            "note",
            json!({ "type": "assistant_message", "text": "Looking" }),
        ),
        item(
            "edit",
            json!({ "type": "file_change", "path": "a.swift", "status": "modified" }),
        ),
        item(
            "ask",
            json!({ "type": "approval_request", "request_id": "q" }),
        ),
        item("app", json!({ "type": "dynamic_tool", "app_html": "<p>" })),
        item(
            "final",
            json!({ "type": "assistant_message", "text": "Done" }),
        ),
    ]
}

fn visible(mut items: Vec<Arc<Item>>, mode: TimelineToolCalls, run: Option<&str>) -> String {
    hide_tool_calls(&mut items, mode, run);
    ids(&items).join(" ")
}

#[test]
fn tool_call_modes() {
    use TimelineToolCalls as T;
    assert_eq!(
        visible(mixed(), T::ShowAll, None),
        "u think ok ko note edit ask app final"
    );
    assert_eq!(
        visible(mixed(), T::HideSuccessful, None),
        "u think ko note ask app final"
    );
    assert_eq!(
        visible(mixed(), T::HideAll, None),
        "u think note ask app final"
    );
    assert_eq!(visible(mixed(), T::Zen, None), "u ask app final");
}

#[test]
fn hide_successful_keeps_what_still_runs() {
    let run = |kind| vec![item("run", kind)];
    let command = json!({ "type": "command_execution", "command": "sleep 9" });
    let mode = TimelineToolCalls::HideSuccessful;
    assert_eq!(visible(run(command.clone()), mode, Some("r1")), "run");
    assert_eq!(visible(run(command), mode, None), "");
    for (status, shown) in [("running", "run"), ("denied", "run"), ("completed", "")] {
        let tool = json!({ "type": "mcp_tool_call", "status": status });
        assert_eq!(visible(run(tool), mode, None), shown);
    }
}

#[test]
fn stored_values_fall_back_to_defaults() {
    use TimelineToolCalls as T;
    let mode = |s: &str| timeline_tool_calls(Some(s.into()));
    assert_eq!(timeline_tool_calls(None), T::ShowAll);
    assert_eq!(
        (mode("zen"), mode("bogus"), mode("hide-all")),
        (T::Zen, T::ShowAll, T::HideAll)
    );
    assert_eq!(
        (mode("hideSuccessful"), mode("hide-successful")),
        (T::HideSuccessful, T::HideSuccessful)
    );
    use TimelineStreaming as S;
    let mode = |s: &str| timeline_streaming(Some(s.into()));
    assert_eq!(
        (timeline_streaming(None), mode("bogus")),
        (S::Live, S::Live)
    );
    assert_eq!((mode("paragraph"), mode("turn")), (S::Paragraph, S::Turn));
}

#[test]
fn a_streaming_reply_shows_by_mode() {
    let show = |mode, text: &str| timeline_streaming_text(mode, text.into());
    use TimelineStreaming as S;
    let one = "Step 1 done. Step 2 done. Step 3 do";
    assert_eq!(show(S::Live, one), one);
    assert_eq!(show(S::Paragraph, one), "");
    assert_eq!(show(S::Turn, "Hello\n\nWorld"), "");
    assert_eq!(show(S::Paragraph, "First one.\n\nSecond"), "First one.");
    assert_eq!(show(S::Paragraph, "A\n\nB\n\nC"), "A\n\nB");
    let open = "Intro.\n\n```swift\nlet a = 1\n\nlet b = 2\n";
    assert_eq!(show(S::Paragraph, open), "Intro.");
    let closed = format!("{open}```\nAfter");
    assert_eq!(
        show(S::Paragraph, &closed),
        "Intro.\n\n```swift\nlet a = 1\n\nlet b = 2\n```"
    );
}

// BotProactiveTests

#[test]
fn quiet_checks_of_a_bot_leave() {
    let invite = "[Fondation heartbeat · 10:00] Anything to do?";
    let message = |id: &str, run: &str, ty: &str, text: &str| {
        run_item(id, run, json!({ "type": ty, "text": text }))
    };
    let mut items = vec![
        message("u1", "r1", "user_message", "Hello"),
        message("a1", "r1", "assistant_message", "Hi"),
        message("p2", "r2", "user_message", invite),
        message("a2", "r2", "assistant_message", " **NOTHING.** "),
        message("p3", "r3", "user_message", invite),
        message("a3", "r3", "assistant_message", "3 meetings today."),
    ];
    let proactive = fold_proactive(&mut items);
    assert_eq!(ids(&items), ["u1", "a1", "a3"]);
    assert_eq!(proactive.into_iter().collect::<Vec<_>>(), ["a3"]);
    let mut running = vec![
        message("p2", "r2", "user_message", invite),
        run_item(
            "a2",
            "r2",
            json!({ "type": "assistant_message", "text": "", "streaming": true }),
        ),
    ];
    assert!(fold_proactive(&mut running).is_empty());
    assert_eq!(ids(&running), ["a2"]);
}

// TimelineFailureRowTests

fn numbered(id: &str, run: &str, ordinal: u64, kind: Value) -> Arc<Item> {
    Arc::new(read(&item_value(
        id,
        run,
        ordinal,
        ordinal as i64 * 1_000,
        kind,
    )))
}

fn user(id: &str, o: u64) -> Arc<Item> {
    said(id, o, &format!("message {id}"))
}

fn said(id: &str, o: u64, text: &str) -> Arc<Item> {
    let kind =
        json!({ "type": "user_message", "text": text, "attachments": [], "is_steer": false });
    numbered(id, &format!("run_{id}"), o, kind)
}

fn failure(id: &str, o: u64, message: &str, provider: Option<&str>) -> Arc<Item> {
    let kind = json!({ "type": "error", "code": "cli_option", "message": message, "provider_instance_id": provider });
    numbered(id, &format!("run_{id}"), o, kind)
}

fn failed(id: &str, o: u64) -> Arc<Item> {
    failure(id, o, "Claude Code rejected the option `--x`.", None)
}

fn reply(id: &str, o: u64) -> Arc<Item> {
    numbered(
        id,
        &format!("run_{id}"),
        o,
        json!({ "type": "assistant_message", "text": "ok", "streaming": false }),
    )
}

/// The ids left, and the counts.
fn streaks(items: &[Arc<Item>]) -> (String, Vec<(String, u32)>) {
    let s = FailureStreaks::new(items);
    let mut left = items.to_vec();
    s.hide(&mut left);
    (ids(&left).join(" "), s.counts.into_iter().collect())
}

#[test]
fn identical_failures_in_a_row_collapse_into_the_last_one() {
    let items = [
        user("u1", 1),
        failed("e1", 2),
        user("u2", 3),
        failed("e2", 4),
        user("u3", 5),
        failed("e3", 6),
    ];
    assert_eq!(
        streaks(&items),
        ("u1 u2 u3 e3".into(), vec![("e3".into(), 3)])
    );
}

#[test]
fn copies_of_the_failed_message_sent_by_retry_leave_the_feed() {
    let q = "Look at my steps over the last 30 days.";
    let items = [
        said("u1", 1, q),
        failed("e1", 2),
        said("u2", 3, q),
        failed("e2", 4),
    ];
    assert_eq!(streaks(&items), ("u1 e2".into(), vec![("e2".into(), 2)]));
    let worked = [
        said("u1", 1, q),
        failed("e1", 2),
        said("u2", 3, q),
        reply("a1", 5),
    ];
    assert_eq!(streaks(&worked).0, "u1 e1 a1");
}

#[test]
fn the_same_text_asked_again_after_an_answer_stays() {
    let items = [
        said("u1", 1, "again?"),
        reply("a1", 2),
        said("u2", 3, "again?"),
        failed("e2", 4),
    ];
    assert_eq!(streaks(&items).0, "u1 a1 u2 e2");
}

#[test]
fn a_retry_run_counts_as_handled() {
    let (u1, e1) = (user("u1", 1), failed("e1", 2));
    assert!(!handled_since(&e1, &[u1.clone(), e1.clone()]));
    assert!(handled_since(
        &e1,
        &[u1.clone(), e1.clone(), failure("e2", 3, "again", None)]
    ));
    assert!(handled_since(&e1, &[u1, e1.clone(), user("u2", 3)]));
}

#[test]
fn steps_of_the_failed_runs_keep_the_streak_and_leave_with_it() {
    let step = |id: &str, o, run: &str| {
        numbered(
            id,
            run,
            o,
            json!({ "type": "reasoning", "text": "thinking" }),
        )
    };
    let items = [
        user("u1", 1),
        step("s1", 2, "run_e1"),
        failed("e1", 3),
        user("u2", 4),
        step("s2", 5, "run_e2"),
        failed("e2", 6),
    ];
    assert_eq!(
        streaks(&items),
        ("u1 u2 s2 e2".into(), vec![("e2".into(), 2)])
    );
}

#[test]
fn a_reply_or_another_cause_breaks_the_streak() {
    let items = [
        user("u1", 1),
        failed("e1", 2),
        user("u2", 3),
        reply("a1", 4),
        user("u3", 5),
        failed("e3", 6),
        user("u4", 7),
        failure("e4", 8, "Not signed in.", None),
    ];
    assert_eq!(streaks(&items), ("u1 e1 u2 a1 u3 e3 u4 e4".into(), vec![]));
}

#[test]
fn different_accounts_are_different_failures() {
    let items = [
        user("u1", 1),
        failure("e1", 2, "x", Some("claude-default")),
        user("u2", 3),
        failure("e2", 4, "x", Some("claude-work")),
    ];
    assert_eq!(streaks(&items).0, "u1 e1 u2 e2");
}

#[test]
fn older_failures_take_the_account_the_thread_left_at_the_next_handoff() {
    let switch = json!({ "type": "handoff", "from_provider": "x", "to_provider": "x" });
    let handoff = json!({ "type": "handoff", "from_provider": "claude-default", "to_provider": "claude-work" });
    let after = [
        user("u2", 3),
        numbered("m", "r", 4, switch),
        numbered("h1", "r", 5, handoff),
        user("u3", 6),
    ];
    let current = Some("claude-work");
    let e1 = failed("e1", 2);
    assert_eq!(
        failed_provider(&e1, &after, current),
        Some("claude-default")
    );
    assert_eq!(failed_provider(&e1, &after[..1], current), current);
    let tagged = failure("e9", 1, "x", Some("claude-personal"));
    assert_eq!(
        failed_provider(&tagged, &after, current),
        Some("claude-personal")
    );
}
