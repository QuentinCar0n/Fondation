use super::*;

#[test]
fn a_bot_is_read_from_the_json_of_the_machine() {
    let b = bot();
    assert_eq!((b.id.as_str(), b.name.as_str()), ("bot_1", "Scout"));
    assert_eq!(b.engine, BotEngine::provider("claude", "opus"));
    assert_eq!(
        (b.mode, b.status),
        (BotMode::Auto, BotStatus::WaitingApproval)
    );
    assert_eq!(b.policy.allowed_apps, ["com.apple.Safari"]);
    assert_eq!(
        (
            b.policy.approval_timeout_secs,
            b.limits.max_actions_per_turn
        ),
        (1800, 300)
    );
    assert_eq!((b.home_thread_id.as_str(), b.pending), ("thr_1", Some(2)));
    assert_eq!(b.screen_holder.as_deref(), Some("bot_1"));
}

#[test]
fn unknown_values_and_fields_never_break_a_bot() {
    let json = json!({ "id": "bot_2", "name": "N", "engine": { "kind": "vm_engine", "extra": 1 },
        "mode": "turbo", "status": "hibernating", "homeThreadId": "t", "createdAt": 1,
        "updatedAt": 1, "newField": { "x": 1 } });
    let b = bot_record(json.to_string()).unwrap();
    assert_eq!(b.status, unknown("hibernating"));
    assert_eq!(bot_status_label(b.status), "Hibernating");
    assert_eq!(
        b.mode,
        BotMode::Unknown {
            raw: "turbo".into()
        }
    );
    assert_eq!((b.engine.kind.as_str(), b.pending), ("vm_engine", None));
    assert!(b.policy.auto_resume);
    assert_eq!(
        (b.policy.approval_timeout_secs, b.limits.max_turn_secs),
        (1800, 1800)
    );
    assert!(bot_record("[]".into()).is_err());
}

#[test]
fn labels_of_status_modes_and_templates() {
    for (status, label) in [
        (BotStatus::Idle, "Sleeping"),
        (BotStatus::WaitingApproval, "Needs you"),
        (BotStatus::Paused, "Paused"),
        (BotStatus::Blocked, "Needs you"),
        (BotStatus::Working, "Working"),
        (BotStatus::Stopped, "Stopped"),
    ] {
        assert_eq!(bot_status_label(status), label);
    }
    let titles: Vec<_> = bot_modes().into_iter().map(bot_mode_title).collect();
    assert_eq!(titles, ["Supervised", "Auto", "Full access"]);
    assert_eq!(BotMode::FullAccess.wire(), "full_access");
    let templates = bot_templates();
    let titles: Vec<_> = templates.iter().map(|t| t.title.as_str()).collect();
    assert_eq!(
        titles,
        ["Assistant", "Ops at night", "App operator", "Empty"]
    );
    let modes: Vec<_> = templates.iter().map(|t| t.mode.wire()).collect();
    assert_eq!(modes, ["auto", "auto", "supervised", "supervised"]);
    assert_eq!(
        templates[1].apps,
        [
            "com.apple.Terminal",
            "com.apple.dt.Xcode",
            "com.apple.iphonesimulator"
        ]
    );
    assert!(templates[2].apps.is_empty() && templates[3].persona.is_empty());
    assert!(templates.iter().all(|t| !t.sentence.contains("com.")));
}

#[test]
fn a_new_bot_sends_only_what_differs_from_its_template() {
    let mut new = NewBot {
        name: "Scout".into(),
        avatar: "S".into(),
        template: BotTemplate::OpsNight,
        engine: BotEngine::provider("claude", "opus"),
        persona: None,
        mode: None,
    };
    let engine = json!({ "kind": "provider", "providerInstanceId": "claude", "model": "opus" });
    let mut want =
        json!({ "name": "Scout", "avatar": "S", "template": "ops_night", "engine": engine });
    assert_eq!(new.json(), want);
    new.persona = some("Be brief.");
    new.mode = Some(BotMode::FullAccess);
    want["persona"] = json!("Be brief.");
    want["mode"] = json!("full_access");
    assert_eq!(new.json(), want);
    assert_eq!(bot_creation_texts(" Ops ".into()).create, "Create Ops");
    assert_eq!(bot_creation_texts("".into()).create, "Create bot");
}

#[test]
fn global_settings_fall_back_to_the_defaults() {
    let apps = |v: Option<&str>| bot_global_settings(v.map(Into::into), None).never_capture;
    let default = apps(None);
    assert_eq!(default.len(), 5);
    assert_eq!(apps(Some(r#"["com.a"]"#)), ["com.a"]);
    assert!(apps(Some("[]")).is_empty());
    assert_eq!(apps(Some("7")), default);
    let days =
        |v: Option<&str>| bot_global_settings(None, v.map(Into::into)).journal_retention_days;
    assert_eq!(
        (days(None), days(Some("30")), days(Some(r#""x""#))),
        (14, 30, 14)
    );
}

fn entry(o: Value) -> BotJournalEntry {
    bot_journal(json!([o]).to_string()).remove(0)
}

#[test]
fn the_journal_reads_every_word() {
    let e = entry(
        json!({ "id": "jrn_1", "botId": "bot_1", "inboxId": "inb_1", "tool": "click",
        "target": { "app": "Safari" }, "decision": "auto", "outcome": "ok", "durationMs": 42,
        "thumbPath": null, "createdAt": 99 }),
    );
    assert_eq!(
        (e.inbox_id.as_str(), e.duration_ms, e.has_thumb),
        ("inb_1", 42, false)
    );
    assert_eq!(
        (e.decision, e.outcome),
        (BotJournalDecision::Auto, BotJournalOutcome::Ok)
    );
    assert_eq!(e.target_json, r#"{"app":"Safari"}"#);
    let odd = entry(
        json!({ "id": "j", "decision": "magic", "outcome": "screen_busy", "thumbPath": "/x" }),
    );
    assert_eq!(bot_decision_label(odd.decision), "Magic");
    assert_eq!(odd.outcome, BotJournalOutcome::ScreenBusy);
    assert!(odd.has_thumb);
    assert!(entry(json!({ "id": "j", "hasThumb": true })).has_thumb);
    assert_eq!(
        BotJournalDecision::from_wire("approved_session"),
        BotJournalDecision::ApprovedSession
    );
    assert_eq!(
        BotJournalOutcome::from_wire("user_took_control"),
        BotJournalOutcome::UserTookControl
    );
}

#[test]
fn a_detail_has_its_queue_and_its_turn() {
    let json = json!({ "bot": bot_json(), "active": { "inboxId": "i", "actions": 3 },
        "screenHolder": null, "pending": [
            { "id": "inb_2", "botId": "bot_1", "source": "schedule", "sourceRef": "sch_1", "body": "b",
              "state": "pending", "createdAt": 1, "relaunchOf": "inb_1", "origin": "webhook" },
            { "id": "i", "botId": "b", "source": "carrier_pigeon", "body": "", "state": "queued",
              "createdAt": 1 }, 7] });
    let d = bot_detail(json.to_string()).unwrap();
    assert_eq!(
        (d.bot.id.as_str(), d.pending.len(), d.screen_holder),
        ("bot_1", 2, None)
    );
    assert_eq!(d.active.unwrap().actions, 3);
    let [new, old] = &d.pending[..] else { panic!() };
    assert_eq!(
        (&new.source, &new.state),
        (&BotInboxSource::Schedule, &BotInboxState::Pending)
    );
    assert_eq!(
        (&new.origin, new.relaunch_of.as_deref()),
        (&BotInboxOrigin::Webhook, Some("inb_1"))
    );
    assert_eq!(old.origin, BotInboxOrigin::Local);
    assert_eq!(old.source.wire(), "carrier_pigeon");
    assert_eq!(old.state.wire(), "queued");
}

#[test]
fn the_helper_says_what_it_may_do() {
    let read = |s: &str| bot_helper_status(s.into()).unwrap();
    let on =
        read(r#"{"running":true,"accessibility":true,"screenRecording":false,"version":"1.0"}"#);
    assert!(on.running && on.accessibility == Some(true) && on.screen_recording == Some(false));
    assert_eq!(
        (on.input_monitoring, on.version.as_deref()),
        (None, Some("1.0"))
    );
    let off = read(r#"{"running":false,"inputMonitoring":false}"#);
    assert_eq!(
        (off.running, off.accessibility, off.input_monitoring),
        (false, None, Some(false))
    );
}

#[test]
fn bot_projects_are_known_by_their_id() {
    assert!(is_bot_project("prj_bot_bot_1".into()));
    assert!(!is_bot_project("prj_123".into()));
}

// ---- The list and its events ----

fn list_with(bots: &[Value]) -> std::sync::Arc<BotList> {
    let list = BotList::new();
    let g = list.begin();
    assert_eq!(
        list.listed(g, 200, json!(bots).to_string()),
        BotListAnswer::Applied
    );
    list
}

fn send(list: &BotList, event: Value) -> bool {
    list.event(event.to_string())
}

#[test]
fn a_status_event_changes_the_bot_in_place_and_asks_for_one_read() {
    let list = list_with(&[bot_json()]);
    let blocked = json!({ "type": "bot.updated", "bot_id": "bot_1", "status": "blocked",
        "status_reason": "permission_missing" });
    assert!(send(&list, blocked));
    let b = list.bot("bot_1".into()).unwrap();
    assert_eq!(
        (b.status, b.status_reason.as_deref()),
        (BotStatus::Blocked, Some("permission_missing"))
    );
    let idle = json!({ "type": "bot.updated", "bot_id": "bot_1", "status": "idle", "status_reason": null });
    assert!(!send(&list, idle.clone()), "a read is asked already");
    let b = list.bot("bot_1".into()).unwrap();
    assert_eq!((b.status, b.status_reason), (BotStatus::Idle, None));
    list.begin();
    assert!(send(&list, idle));
    assert!(!send(&list, json!({ "type": "thread_upserted" })));
    assert!(!list.event("nope".into()));
}

#[test]
fn stop_screen_and_journal_events() {
    let list = list_with(&[bot_json()]);
    assert_eq!(list.view().screen_holder.as_deref(), Some("bot_1"));
    send(&list, json!({ "type": "bots.stopped", "stopped": true }));
    send(&list, json!({ "type": "bots.screen", "bot_id": null }));
    let v = list.view();
    assert!(v.all_stopped && v.screen_holder.is_none() && v.bots[0].screen_holder.is_none());
    send(&list, json!({ "type": "bots.screen", "bot_id": "bot_7" }));
    assert_eq!(list.view().bots[0].screen_holder.as_deref(), Some("bot_7"));
    for entry in [json!(null), json!("x"), json!(3), json!([1])] {
        send(
            &list,
            json!({ "type": "bot.journal", "bot_id": "bot_1", "entry": entry }),
        );
    }
    assert_eq!(list.last_action("bot_1".into()), None);
    let entry = json!({ "id": "jrn_9", "botId": "bot_1", "outcome": "screen_busy" });
    send(
        &list,
        json!({ "type": "bot.journal", "bot_id": "bot_1", "entry": entry }),
    );
    assert_eq!(list.last_action("bot_1".into()).unwrap().id, "jrn_9");
}

#[test]
fn a_deleted_bot_leaves_with_its_journal_and_the_screen() {
    let mut other = bot_json();
    other["id"] = json!("bot_2");
    let list = list_with(&[bot_json(), other]);
    let entry = json!({ "id": "j", "botId": "bot_1" });
    send(
        &list,
        json!({ "type": "bot.journal", "bot_id": "bot_1", "entry": entry }),
    );
    send(&list, json!({ "type": "bot.deleted", "bot_id": "bot_1" }));
    let v = list.view();
    assert_eq!((v.bots.len(), v.bots[0].id.as_str()), (1, "bot_2"));
    assert_eq!((v.screen_holder, &v.bots[0].screen_holder), (None, &None));
    assert_eq!(list.last_action("bot_1".into()), None);
    send(&list, json!({ "type": "bots.screen", "bot_id": "bot_2" }));
    send(&list, json!({ "type": "bot.deleted", "botId": "bot_9" }));
    assert_eq!(list.view().screen_holder.as_deref(), Some("bot_2"));
}

#[test]
fn the_newest_list_wins_and_a_failure_changes_nothing() {
    let list = BotList::new();
    let (older, newer) = (list.begin(), list.begin());
    let body = json!([bot_json(), 7]).to_string();
    assert_eq!(list.listed(newer, 200, body), BotListAnswer::Applied);
    assert_eq!(list.listed(older, 200, "[]".into()), BotListAnswer::Stale);
    for status in [0, 500] {
        assert_eq!(
            list.listed(newer, status, String::new()),
            BotListAnswer::Failed
        );
    }
    assert_eq!(list.view().bots.len(), 1);
    let g = list.begin();
    list.reset();
    assert_eq!(list.view(), BotList::new().view());
    assert_eq!(list.listed(g, 200, "[]".into()), BotListAnswer::Stale);
    // An older machine has no bots.
    let g = list.begin();
    assert_eq!(list.listed(g, 404, String::new()), BotListAnswer::Applied);
}

#[test]
fn the_state_gives_the_stop_and_the_holder() {
    let list = list_with(&[bot_json()]);
    assert!(list.state_read(200, r#"{"stopped":true,"screenHolder":"bot_7"}"#.into()));
    let v = list.view();
    assert!(v.all_stopped);
    assert_eq!(v.bots[0].screen_holder.as_deref(), Some("bot_7"));
    assert!(list.state_read(200, r#"{"stopped":false,"screenHolder":null}"#.into()));
    assert_eq!(
        (list.view().all_stopped, list.view().screen_holder),
        (false, None)
    );
    list.set_all_stopped(true);
    assert!(!list.state_read(404, String::new()));
    assert!(list.state_read(0, String::new()));
    assert!(list.view().all_stopped);
    list.stopped_value(404, String::new());
    assert!(!list.view().all_stopped);
    list.stopped_value(200, "true".into());
    list.stopped_value(0, String::new());
    assert!(list.view().all_stopped);
}

#[test]
fn a_saved_bot_keeps_what_only_the_list_knows() {
    let list = list_with(&[bot_json()]);
    let saved = Bot {
        name: "New".into(),
        pending: None,
        screen_holder: None,
        ..bot()
    };
    list.saved(saved);
    let b = list.bot("bot_1".into()).unwrap();
    assert_eq!((b.name.as_str(), b.pending), ("New", Some(2)));
    assert_eq!(b.screen_holder.as_deref(), Some("bot_1"));
    list.removed("bot_1".into());
    assert!(list.view().bots.is_empty());
    assert_eq!(bot_list("[{\"id\":\"a\"},7]".into()).len(), 1);
}

#[test]
fn feeds_hide_what_was_answered_until_the_machine_agrees() {
    let feeds = BotFeeds::new();
    let feed = |ids: &[&str]| {
        let items: Vec<_> = ids
            .iter()
            .map(|i| json!({ "kind": "memory", "id": i }))
            .collect();
        json!({ "botId": "b", "needsYou": items }).to_string()
    };
    let shown = || {
        feeds
            .needs_you("b".into())
            .iter()
            .map(BotNeedsYou::key)
            .collect::<Vec<_>>()
    };
    assert!(feeds.begin("b".into()));
    assert!(!feeds.begin("b".into()));
    assert!(feeds.read("b".into(), 200, feed(&["1", "2"])));
    assert!(feeds.begin("b".into()));
    assert!(
        !feeds.read("b".into(), 0, String::new()),
        "a failure keeps the feed"
    );
    feeds.hide("memory:1".into());
    assert_eq!(shown(), ["memory:2"]);
    feeds.show_again("memory:1".into());
    assert_eq!(shown().len(), 2);
    // The machine dropped it: the key is forgotten, so the same item can come back.
    feeds.hide("memory:1".into());
    feeds.read("b".into(), 200, feed(&["2"]));
    feeds.read("b".into(), 200, feed(&["1", "2"]));
    assert_eq!(shown().len(), 2);
    assert!(
        !feeds.read("b".into(), 200, feed(&["1", "2"])),
        "the same feed again"
    );
    feeds.keep(vec![]);
    assert!(feeds.feed("b".into()).is_none());
}
