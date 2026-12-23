use super::*;

fn running() -> Value {
    json!({ "kind": "running", "run_id": "r2", "started_at_ms": 5_000 })
}

fn idle() -> Value {
    json!({ "kind": "idle" })
}

/// Two turns: the second one runs.
fn two_turns() -> Vec<Value> {
    let kinds = [
        (
            "u1",
            "r1",
            json!({ "type": "user_message", "text": "First" }),
        ),
        (
            "c1",
            "r1",
            json!({ "type": "command_execution", "command": "ls", "exit_code": 0 }),
        ),
        (
            "k1",
            "r1",
            json!({ "type": "checkpoint", "git_ref": "abc" }),
        ),
        (
            "a1",
            "r1",
            json!({ "type": "assistant_message", "text": "Done" }),
        ),
        (
            "u2",
            "r2",
            json!({ "type": "user_message", "text": "Second" }),
        ),
        (
            "t2",
            "r2",
            json!({ "type": "reasoning", "text": "Hmm\n so" }),
        ),
        (
            "a2",
            "r2",
            json!({ "type": "assistant_message", "text": "Look", "streaming": true }),
        ),
    ];
    let one = |(i, (id, run, kind)): (usize, (&str, &str, Value))| {
        item_value(id, run, i as u64 + 1, i as i64 * 1_000, kind)
    };
    kinds.into_iter().enumerate().map(one).collect()
}

fn row_ids(u: &TimelineUpdate) -> Vec<&str> {
    u.rows.iter().map(|r| r.id.as_str()).collect()
}

fn entry(row: &TimelineRow) -> &TimelineEntry {
    match &row.content {
        TimelineRowContent::Item { entry } => entry,
        c => panic!("{c:?}"),
    }
}

fn work(row: &TimelineRow) -> &TimelineWork {
    match &row.content {
        TimelineRowContent::Work { work } => work,
        c => panic!("{c:?}"),
    }
}

fn message(row: &TimelineRow) -> &TimelineUserMessage {
    match &entry(row).card {
        TimelineCard::User { message } => message,
        c => panic!("{c:?}"),
    }
}

#[test]
fn a_page_gives_its_rows_then_only_what_changed() {
    let model = model_with(TimelineOptions::default(), running(), &two_turns());
    let first = model.update();
    assert_eq!(
        row_ids(&first),
        ["u1", "work_r1_c1", "a1", "u2", "work_r2_t2"]
    );
    assert_eq!((first.from, first.removed, first.total), (0, 0, 5));
    let none = model.update();
    assert_eq!((none.rows.len(), none.removed, none.total), (0, 0, 5));

    // Text added to the reply changes its fold only.
    assert!(model.append_text("a2".into(), 4, " here".into(), 7_000));
    assert!(
        !model.append_text("a2".into(), 4, "x".into(), 7_000),
        "not the end of the text"
    );
    assert!(!model.append_text("zz".into(), 0, "x".into(), 7_000));
    let grown = model.update();
    assert_eq!(
        (grown.from, grown.removed, row_ids(&grown)),
        (4, 1, vec!["work_r2_t2"])
    );
    let json: Value = serde_json::from_str(&model.item_json("a2".into()).unwrap()).unwrap();
    assert_eq!(json["kind"]["text"], "Look here");

    // A row in the middle.
    let mut decided = two_turns()[4].clone();
    decided["updated_at_ms"] = 4_500.into();
    decided["kind"]["text"] = "Edited".into();
    assert!(model.upsert(decided.to_string()).unwrap());
    let middle = model.update();
    assert_eq!(
        (middle.from, middle.removed, row_ids(&middle)),
        (3, 1, vec!["u2"])
    );
    assert_eq!(model.rows().rows.len(), 5);

    let mut other = decided;
    other["thread_id"] = "t9".into();
    assert!(!model.upsert(other.to_string()).unwrap());
    assert!(model.upsert("{}".into()).is_err());
}

#[test]
fn the_end_of_a_turn_shows_the_answer() {
    let model = model_with(TimelineOptions::default(), running(), &two_turns());
    model.update();
    let mut done = two_turns()[6].clone();
    done["kind"]["streaming"] = false.into();
    done["updated_at_ms"] = 20_000.into();
    model.upsert(done.to_string()).unwrap();
    model.set_thread(thread_value(idle()).to_string()).unwrap();
    let update = model.update();
    assert_eq!(row_ids(&update).last(), Some(&"a2"));
    assert_eq!(update.total, 6);
    let fold = work(&update.rows[4 - update.from as usize]);
    assert_eq!(
        (fold.label.as_str(), fold.item_count),
        ("Worked for 16s", 1)
    );
    let TimelineCard::Assistant { reply } = &entry(update.rows.last().unwrap()).card else {
        panic!("no reply")
    };
    assert!(reply.shows_actions && reply.pins_actions && !reply.streaming);
}

#[test]
fn an_open_fold_carries_its_items() {
    let folds = Arc::new(TimelineFolds::new());
    let model = TimelineModel::new(TimelineOptions::default(), folds.clone());
    model
        .load(
            page_json(running(), &two_turns()),
            TimelineLoad::Recent,
            false,
        )
        .unwrap();
    let closed = model.update();
    assert!(work(&closed.rows[4]).entries.is_empty());
    assert_eq!(
        work(&closed.rows[1]).hint,
        "Double tap to show 2 tool calls."
    );
    folds.set_work_open("r2".into(), "t2".into(), true, true);
    let open = model.update();
    assert_eq!((open.from, open.rows.len()), (4, 1));
    let fold = work(&open.rows[0]);
    let TimelineCard::Reasoning { reasoning } = &fold.entries[0].card else {
        panic!("no reasoning")
    };
    assert!(reasoning.in_progress);
    assert_eq!(
        (reasoning.label.as_str(), reasoning.summary.as_deref()),
        ("Thinking", Some("Hmm so"))
    );
}

#[test]
fn messages_know_the_checkpoints_and_the_run() {
    let mut items = two_turns();
    items.truncate(5);
    items.push(item_value(
        "s",
        "r2",
        6,
        6_000,
        json!({ "type": "user_message", "text": "Wait", "is_steer": true }),
    ));
    let model = model_with(TimelineOptions::default(), running(), &items);
    let rows = model.update().rows;
    let (first, second) = (message(&rows[0]), message(&rows[3]));
    assert!(!first.can_revert_files && second.can_revert_files && !second.can_edit);
    assert!(message(&rows[4]).steer.as_ref().unwrap().unread);
    // The agent answers: the steer was read.
    let step = item_value("c", "r2", 7, 7_000, json!({ "type": "reasoning" }));
    model.upsert(step.to_string()).unwrap();
    let update = model.update();
    assert_eq!(update.from, 4);
    assert!(!message(&update.rows[0]).steer.as_ref().unwrap().unread);
}

#[test]
fn simple_mode_hides_the_running_fold() {
    let simple = |working_indicator| TimelineOptions {
        simple_mode: true,
        working_indicator,
        ..Default::default()
    };
    let mut items = two_turns();
    items.pop();
    let model = model_with(simple(WorkingIndicator::Auto), running(), &items);
    let update = model.update();
    assert_eq!(row_ids(&update), ["u1", "work_r1_c1", "a1", "u2"]);
    assert_eq!(work(&update.rows[1]).label, "Ran 1 command");
    assert!(!work(&update.rows[1]).shows_stats);
    let working = update.working.unwrap();
    assert_eq!(
        (working.mode, working.label.as_str()),
        (TimelineWorkingMode::Activity, "Thinking")
    );
    let model = model_with(simple(WorkingIndicator::Minimal), running(), &items);
    let update = model.update();
    assert_eq!(update.total, 5);
    assert_eq!(update.working.unwrap().mode, TimelineWorkingMode::Indicator);
}

#[test]
fn the_working_row_steps_aside() {
    let mut items = two_turns();
    let model = model_with(TimelineOptions::default(), running(), &items);
    assert_eq!(model.update().working, None, "a reply is being written");
    items[6] = item_value(
        "c2",
        "r2",
        7,
        6_000,
        json!({ "type": "command_execution", "command": "make" }),
    );
    let model = model_with(TimelineOptions::default(), running(), &items);
    let row = model.update().working.unwrap();
    assert_eq!(
        (row.detail.as_deref(), row.started_at_ms),
        (Some("Running make"), Some(5_000))
    );
    assert_eq!(
        row.indicator,
        WorkingIndicator::Claude,
        "the account is claude"
    );
    model.set_connected(false);
    let row = model.update().working.unwrap();
    assert_eq!(
        (row.mode, row.label.as_str(), row.started_at_ms),
        (TimelineWorkingMode::LastSeen, "Last seen working", None)
    );
    model
        .set_thread(thread_value(json!({ "kind": "compacting", "run_id": "r2" })).to_string())
        .unwrap();
    let update = model.update();
    assert!(update.compacting && update.working.is_none());
    model.set_thread(thread_value(idle()).to_string()).unwrap();
    assert_eq!(model.update().working, None);
}

#[test]
fn skipped_turns_are_marked_and_loaded() {
    let model = model_with(TimelineOptions::default(), idle(), &two_turns());
    let far = item_value(
        "z",
        "r9",
        40,
        90_000,
        json!({ "type": "user_message", "text": "Later" }),
    );
    model.upsert(far.to_string()).unwrap();
    let update = model.update();
    let gap = update.rows.last().unwrap().gap.unwrap();
    assert_eq!((gap.after, gap.before), (7, 40));
    let middle: Vec<Value> = (8..40)
        .map(|o| {
            item_value(
                &format!("m{o}"),
                "r5",
                o,
                80_000,
                json!({ "type": "notification", "body": "x" }),
            )
        })
        .collect();
    let load = TimelineLoad::Skipped {
        after: 7,
        before: 40,
    };
    model.load(page_json(idle(), &middle), load, false).unwrap();
    assert!(model.update().rows.last().unwrap().gap.is_none());
}

#[test]
fn a_page_of_another_thread_starts_over() {
    let model = model_with(TimelineOptions::default(), idle(), &two_turns());
    model.update();
    let page = page_json(
        idle(),
        &[item_value(
            "n",
            "r",
            1,
            0,
            json!({ "type": "user_message" }),
        )],
    );
    model
        .load(
            page.replace("\"t1\"", "\"t2\""),
            TimelineLoad::Recent,
            false,
        )
        .unwrap();
    let update = model.update();
    assert_eq!((update.removed, row_ids(&update)), (6, vec!["n"]));
}

#[test]
fn truncation_drops_the_message_and_what_follows() {
    let model = model_with(TimelineOptions::default(), idle(), &two_turns());
    model.update();
    model.truncate(5, 3);
    let update = model.update();
    assert_eq!(
        (
            update.from,
            update.removed,
            update.total,
            update.total_items
        ),
        // The first answer is the latest again: its actions stay in view.
        (2, 4, 3, 4)
    );
}

fn failing() -> Vec<Value> {
    vec![
        item_value(
            "u1",
            "r1",
            1,
            0,
            json!({ "type": "user_message", "text": "Go" }),
        ),
        item_value(
            "e1",
            "r1",
            2,
            1_000,
            json!({ "type": "error", "code": "auth", "provider_instance_id": "claude-work",
            "message": "Not signed in for the account in ~/.claude-work.",
            "detail": "Exit code: 1\nstderr (last lines):\nNot logged in" }),
        ),
    ]
}

fn failure_of(model: &TimelineModel) -> TimelineFailure {
    let rows = model.rows().rows;
    let last = entry(rows.last().unwrap());
    match &last.card {
        TimelineCard::Failure { failure } => failure.clone(),
        c => panic!("{c:?}"),
    }
}

#[test]
fn a_failure_reads_as_one_sentence_with_details() {
    let work = TimelineProvider {
        instance_id: "claude-work".into(),
        label: "Claude Work".into(),
        driver_kind: "claude".into(),
        has_color: false,
        models: vec![],
    };
    let options = TimelineOptions {
        can_operate: true,
        providers: vec![work],
        ..Default::default()
    };
    let model = model_with(options, idle(), &failing());
    let f = failure_of(&model);
    assert_eq!(f.title, "Sign in to Claude Work");
    assert_eq!(f.reason, "Not signed in for the account in ~/.claude-work.");
    assert!(
        f.suggests_switch && f.retry.is_none(),
        "the thread has another account now"
    );
    assert_eq!(
        f.details,
        "Sign in to Claude Work: Not signed in for the account in ~/.claude-work.\n\n\
         Exit code: 1\nstderr (last lines):\nNot logged in\n\n\
         Provider: claude-work\nModel: opus\nCode: auth\nThread: t1\nRun: r1"
    );
}

#[test]
fn retry_is_offered_while_nothing_happened_since() {
    let options = |can_operate| TimelineOptions {
        can_operate,
        ..Default::default()
    };
    let mut items = failing();
    items[1]["kind"]["provider_instance_id"] = "claude".into();
    let retry = |run_state, items: &[Value], can| {
        failure_of(&model_with(options(can), run_state, items)).retry
    };
    let r = retry(idle(), &items, true).unwrap();
    assert_eq!((r.resumes, r.text.as_str()), (false, "Go"));
    assert_eq!(r.help, "Send the same message again to Claude");
    assert_eq!(retry(idle(), &items, false), None);
    assert_eq!(
        retry(json!({ "kind": "running", "run_id": "r9" }), &items, true),
        None
    );
    items[1]["kind"]["code"] = "daemon_restarted".into();
    let f = failure_of(&model_with(options(true), idle(), &items));
    assert!(f.is_restart && f.retry.as_ref().unwrap().resumes && !f.suggests_switch);
    assert_eq!(f.title, "Interrupted by restart");
    assert_eq!(
        f.retry.unwrap().help,
        "Resume Claude's session where it stopped"
    );
    // A newer run was a retry already.
    let mut later = items.clone();
    later.push(item_value(
        "e2",
        "r2",
        3,
        2_000,
        json!({ "type": "error", "code": "other" }),
    ));
    let model = model_with(options(true), idle(), &later);
    let TimelineCard::Failure { failure } = &entry(&model.update().rows[1]).card.clone() else {
        panic!("no failure")
    };
    assert_eq!(failure.retry, None);
}

#[test]
fn a_usage_limit_says_when_it_resets() {
    let limit = |reset: i64| {
        let kind =
            json!({ "type": "error", "code": "usage_limit", "message": "x", "reset_at_ms": reset });
        failure_of(&model_with(
            TimelineOptions::default(),
            idle(),
            &[item_value("e", "r", 1, 0, kind)],
        ))
    };
    assert_eq!(limit(77).resets_at_ms, Some(77));
    let f = limit(0);
    assert_eq!(
        (f.resets_at_ms, f.reason.as_str()),
        (None, "Try again later.")
    );
}

#[test]
fn sub_agents_follow_their_thread_until_the_card_is_live() {
    let agent = |kind: Value| {
        let model = model_with(
            TimelineOptions::default(),
            idle(),
            &[item_value("s", "r", 1, 9, kind)],
        );
        let mut child =
            thread_value(json!({ "kind": "completed", "started_at_ms": 100, "duration_ms": 50 }));
        child["id"] = "t2".into();
        child["title"] = "[Explore] Map".into();
        model.set_child_threads(json!([child]).to_string()).unwrap();
        match &model.update().rows[0].content {
            TimelineRowContent::Agents { entries } => match &entries[0].card {
                TimelineCard::Subagent { agent } => agent.clone(),
                c => panic!("{c:?}"),
            },
            c => panic!("{c:?}"),
        }
    };
    use AgentRunState as S;
    let a = agent(
        json!({ "type": "subagent", "child_thread_id": "t2", "status": "running", "title": "x" }),
    );
    assert_eq!((a.title.as_str(), a.state), ("Map", S::Completed));
    assert_eq!(
        (a.started_at_ms, a.ended_at_ms, a.can_promote),
        (Some(100), Some(150), true)
    );
    let live = json!({ "type": "subagent", "child_thread_id": "t2", "status": "waiting", "started_at_ms": 7, "pending_request_kind": "secret" });
    let a = agent(live);
    assert_eq!(
        (a.state, a.started_at_ms, a.ended_at_ms),
        (S::Waiting, Some(7), None)
    );
    assert_eq!(a.note.as_deref(), Some("Needs a secret"));
    let a = agent(
        json!({ "type": "subagent", "child_thread_id": "t2", "status": "promoted", "started_at_ms": 7 }),
    );
    assert_eq!(
        (a.note.as_deref(), a.can_promote, a.state),
        (Some("Opened as a chat"), false, S::Completed)
    );
    let a = agent(json!({ "type": "subagent", "role": "Reviewer" }));
    assert_eq!(
        (a.title.as_str(), a.state, a.started_at_ms),
        ("Reviewer", S::Working, Some(9))
    );
}

#[test]
fn themes_bots_and_streaming_change_the_words() {
    let mut items = two_turns();
    let codex = TimelineOptions {
        theme: TimelineTheme::Codex,
        layout: TimelineLayout::Desktop,
        streaming: TimelineStreaming::Turn,
        ..Default::default()
    };
    let model = model_with(codex, running(), &items);
    assert_eq!(work(&model.update().rows[4]).label, "Working (2s)");
    items.truncate(4);
    let bot = page_json(idle(), &items).replace("\"p1\"", "\"prj_bot_1\"");
    let model = TimelineModel::new(TimelineOptions::default(), Arc::new(TimelineFolds::new()));
    model.load(bot, TimelineLoad::Recent, false).unwrap();
    let rows = model.update().rows;
    assert_eq!(
        (work(&rows[1]).label.as_str(), work(&rows[1]).shows_time),
        ("Worked", false)
    );
}

#[test]
fn interrupted_runs_offer_retry_when_the_setup_failed() {
    let items = [
        item_value(
            "u",
            "r1",
            1,
            0,
            json!({ "type": "user_message", "text": "Go" }),
        ),
        item_value(
            "x",
            "r1",
            2,
            0,
            json!({ "type": "run_interrupt_result", "message": "m" }),
        ),
    ];
    let model = model_with(TimelineOptions::default(), idle(), &items);
    let can_retry = || match &entry(&model.rows().rows[1]).card {
        TimelineCard::RunInterrupted { can_retry, .. } => *can_retry,
        c => panic!("{c:?}"),
    };
    assert!(!can_retry() && model.retry_after_setup().is_none());
    model.set_worktree_setup(Some(r#"{"phase":"failed","stages":[]}"#.into()));
    assert!(can_retry());
    assert_eq!(model.retry_after_setup().unwrap().text, "Go");
}

#[test]
fn the_minimap_has_a_tick_per_row() {
    let mut items = two_turns();
    let handoff = json!({ "type": "handoff", "from_provider": "old", "to_provider": "new" });
    items.push(item_value("h", "r3", 8, 0, handoff));
    items.push(item_value(
        "ask",
        "r3",
        9,
        0,
        json!({ "type": "secret_request" }),
    ));
    let model = model_with(TimelineOptions::default(), idle(), &items);
    model.update();
    let shown: Vec<String> = model
        .minimap()
        .iter()
        .map(|e| {
            format!(
                "{:?} {} {}",
                e.kind,
                e.preview,
                e.driver_kind.as_deref().unwrap_or("-")
            )
        })
        .collect();
    assert_eq!(
        shown,
        [
            "User First -",
            "Work Worked · 2 steps · ls -",
            "Assistant Done old",
            "User Second -",
            "Work Worked · 1 step -",
            "Assistant Look old",
            "Other Handoff -",
            "Attention Secret Request -",
        ]
    );
    assert_eq!(model.scroll_rows()[1].item_ids, ["c1", "k1"]);
}

#[test]
fn the_status_of_the_open_thread() {
    let ask = item_value(
        "q",
        "r2",
        8,
        0,
        json!({ "type": "user_input_request", "request_id": "x" }),
    );
    let mut items = two_turns();
    items.push(ask);
    let state = json!({ "kind": "awaiting_input", "run_id": "r2" });
    let s = model_with(TimelineOptions::default(), state, &items).status(false, false);
    assert_eq!(s.line.unwrap().title, "Question for you");
    assert_eq!((s.strip, s.answer_item_id.as_deref()), (None, Some("q")));
    assert_eq!(s.placeholder.as_deref(), Some("Type your answer"));
}

/// Applying the updates one by one shows what a new timeline shows at once.
#[test]
fn updates_equal_a_fresh_build() {
    let kinds = [
        json!({ "type": "user_message", "text": "Go $test" }),
        json!({ "type": "user_message", "text": "Go $test" }),
        json!({ "type": "user_message", "text": "Steer", "is_steer": true }),
        json!({ "type": "assistant_message", "text": "Reply" }),
        json!({ "type": "assistant_message", "text": "Reply", "streaming": true }),
        json!({ "type": "command_execution", "command": "ls", "exit_code": 0 }),
        json!({ "type": "command_execution", "command": "make" }),
        json!({ "type": "file_change", "path": "a", "added": 1 }),
        json!({ "type": "reasoning", "text": "x" }),
        json!({ "type": "todo_list", "items": [{ "title": "A", "status": "pending" }] }),
        json!({ "type": "todo_list", "items": [] }),
        json!({ "type": "error", "code": "auth", "message": "x" }),
        json!({ "type": "error", "code": "auth", "message": "x" }),
        json!({ "type": "checkpoint", "git_ref": "abc" }),
        json!({ "type": "handoff", "from_provider": "a", "to_provider": "claude" }),
        json!({ "type": "subagent", "child_thread_id": "t2" }),
        json!({ "type": "approval_request", "request_id": "q" }),
    ];
    // A small generator: the same sequence at each run.
    let mut seed = 7_u64;
    let mut next = move |n: usize| {
        seed = seed
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        (seed >> 33) as usize % n
    };
    for layout in [TimelineLayout::Mobile, TimelineLayout::Desktop] {
        let options = |tool_calls, simple_mode| TimelineOptions {
            layout,
            tool_calls,
            simple_mode,
            can_operate: true,
            skills: strings(&["test"]),
            ..Default::default()
        };
        let folds = Arc::new(TimelineFolds::new());
        let model = TimelineModel::new(options(TimelineToolCalls::ShowAll, false), folds.clone());
        model
            .load(page_json(idle(), &[]), TimelineLoad::Recent, false)
            .unwrap();
        let mut current = options(TimelineToolCalls::ShowAll, false);
        let mut state = idle();
        let mut shown: Vec<TimelineRow> = Vec::new();
        let mut items: Vec<Value> = Vec::new();
        for clock in 1..600_i64 {
            let run = format!("r{}", items.len() / 5);
            match next(14) {
                0..=5 => {
                    let ordinal = items.len() as u64 + 1 + u64::from(next(20) == 0);
                    let ordinal =
                        ordinal.max(items.last().map_or(0, |i| i["ordinal"].as_u64().unwrap()) + 1);
                    let v = item_value(
                        &format!("i{ordinal}"),
                        &run,
                        ordinal,
                        clock * 1_000,
                        kinds[next(kinds.len())].clone(),
                    );
                    model.upsert(v.to_string()).unwrap();
                    items.push(v);
                }
                6 if !items.is_empty() => {
                    let at = next(items.len());
                    items[at]["kind"] = kinds[next(kinds.len())].clone();
                    items[at]["updated_at_ms"] = (clock * 1_000).into();
                    model.upsert(items[at].to_string()).unwrap();
                }
                7 => {
                    state = match next(3) {
                        0 => idle(),
                        1 => json!({ "kind": "running", "run_id": run }),
                        _ => json!({ "kind": "starting", "run_id": run }),
                    };
                    model
                        .set_thread(thread_value(state.clone()).to_string())
                        .unwrap();
                }
                8 => {
                    let modes = [
                        TimelineToolCalls::ShowAll,
                        TimelineToolCalls::Zen,
                        TimelineToolCalls::HideSuccessful,
                    ];
                    current = options(modes[next(3)], next(2) == 0);
                    model.set_options(current.clone());
                }
                10.. => {
                    let streams = |i: &&mut Value| i["kind"]["streaming"] == true;
                    if let Some(reply) = items.iter_mut().rev().find(streams) {
                        let text = reply["kind"]["text"].as_str().unwrap().to_string();
                        let id = reply["id"].as_str().unwrap().to_string();
                        assert!(model.append_text(
                            id,
                            text.len() as u64,
                            " é".into(),
                            clock * 1_000
                        ));
                        reply["kind"]["text"] = format!("{text} é").into();
                        reply["updated_at_ms"] = (clock * 1_000).into();
                    }
                }
                _ => {
                    let id = format!("i{}", next(items.len() + 1));
                    let (open, running) = (next(2) == 0, next(2) == 0);
                    folds.set_message_open(id.clone(), open);
                    folds.set_plan_open(id.clone(), open);
                    folds.set_work_open(run, id, running, open);
                }
            }
            let u = model.update();
            let from = u.from as usize;
            shown.splice(from..from + u.removed as usize, u.rows);
            assert_eq!(shown.len(), u.total as usize);
            let fresh = TimelineModel::new(current.clone(), folds.clone());
            fresh
                .load(
                    page_json(state.clone(), &items),
                    TimelineLoad::Recent,
                    false,
                )
                .unwrap();
            assert_eq!(shown, fresh.update().rows, "step {clock}, {layout:?}");
        }
    }
}
