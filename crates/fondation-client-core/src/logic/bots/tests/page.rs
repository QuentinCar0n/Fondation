use std::sync::Arc;

use super::approval::{card_words, page};
use super::words::{bundle_id_in, tint_of};
use super::*;
use crate::logic::clock::utc;
use crate::logic::state::DeviceState;
use crate::logic::timeline::{Item, Thread};

fn item(id: &str, run: &str, ordinal: u64, kind: Value) -> Arc<Item> {
    let json = json!({ "id": id, "thread_id": "thr_1", "run_id": run, "ordinal": ordinal,
        "created_at_ms": 1, "updated_at_ms": 1, "kind": kind });
    Arc::new(Item::read(&json.to_string()).unwrap())
}

fn card(id: &str, ordinal: u64, title: &str) -> Arc<Item> {
    let kind =
        json!({ "type": "approval_request", "request_id": format!("botreq_{id}"), "title": title });
    item(id, "run_1", ordinal, kind)
}

fn said(id: &str, run: &str, ordinal: u64, text: &str) -> Arc<Item> {
    item(
        id,
        run,
        ordinal,
        json!({ "type": "assistant_message", "text": text }),
    )
}

fn thread(run_state: Value) -> Thread {
    serde_json::from_value(json!({ "id": "thr_1", "project_id": "p", "title": "Ops",
        "provider_instance_id": "claude", "run_state": run_state, "pending_approvals": 0 }))
    .unwrap()
}

fn running() -> Thread {
    thread(json!({ "kind": "running", "run_id": "run_1" }))
}

#[test]
fn the_card_shows_the_last_message_of_the_turn() {
    let read = "I'll read the invoices in Mail, then write the summary in TextEdit.";
    let items = [
        said("a0", "run_0", 1, "Older turn."),
        item(
            "u1",
            "run_1",
            2,
            json!({ "type": "user_message", "text": "Summarize the invoices" }),
        ),
        said("a1", "run_1", 3, "Looking."),
        said("a2", "run_1", 4, read),
        card("c1", 5, "open_app in com.apple.TextEdit"),
        said("a3", "run_1", 6, "After the card."),
    ];
    assert_eq!(card_words(&items[4], &items, &bot()).message, read);
    let c = card("c1", 5, "Open com.apple.TextEdit");
    let items = [
        said("a0", "run_0", 1, "Another turn."),
        said("a1", "run_1", 2, "  "),
        c.clone(),
    ];
    assert_eq!(card_words(&c, &items, &bot()).message, "Open TextEdit");
}

#[test]
fn the_card_names_an_app_new_for_the_bot() {
    let with = |app: &str| {
        let mut b = bot();
        b.name = "Ops".into();
        b.policy.allowed_apps = vec![app.into()];
        b
    };
    let c = card("c1", 1, "type_text in com.apple.TextEdit");
    let words = card_words(&c, &[], &with("com.apple.Mail"));
    assert_eq!(words.app.as_deref(), Some("com.apple.TextEdit"));
    assert_eq!(words.new_app.as_deref(), Some("TextEdit is new for Ops"));
    let allowed = card_words(&c, &[], &with("com.apple.textedit"));
    assert!(allowed.already_allowed && allowed.new_app.is_none());
    let wait = card_words(&card("c2", 2, "Wait"), &[], &with("com.apple.Mail"));
    assert_eq!((wait.app, wait.new_app), (None, None));
}

#[test]
fn the_current_action_is_the_step_that_runs() {
    let working = with_status(BotStatus::Working);
    let step = |title: &str, status: &str| {
        item(
            "t",
            "run_1",
            2,
            json!({ "type": "dynamic_tool", "title": title, "status": status }),
        )
    };
    let action = |items: &[Arc<Item>], bot: &Bot| page(&running(), items, bot).current_action;
    let reading = step("Reading invoices", "in_progress");
    let items = [said("a1", "run_1", 1, "Ok."), reading.clone()];
    assert_eq!(
        action(&items, &working).as_deref(),
        Some("Reading invoices")
    );
    assert_eq!(
        action(
            &[reading.clone(), step("Read invoices", "completed")],
            &working
        ),
        None
    );
    assert_eq!(action(&items, &with_status(BotStatus::Idle)), None);
    let long = step(&"a".repeat(61), "running");
    assert_eq!(action(&[long], &working).unwrap().chars().count(), 60);
    let elsewhere = Bot {
        home_thread_id: "thr_9".into(),
        ..working
    };
    assert_eq!(page(&running(), &items, &elsewhere), BotPage::default());
}

#[test]
fn open_cards_wait_for_an_answer() {
    let answered = item(
        "c0",
        "run_1",
        1,
        json!({ "type": "approval_request", "request_id": "r0", "title": "x", "decision": "approved" }),
    );
    let items = [
        answered,
        card("c1", 2, "x"),
        said("a", "run_1", 3, "y"),
        card("c2", 4, "z"),
    ];
    let open = |t: &Thread, status| page(t, &items, &with_status(status)).open_cards;
    assert_eq!(open(&running(), BotStatus::WaitingApproval), ["c1", "c2"]);
    let waits = thread(json!({ "kind": "awaiting_input", "run_id": "run_1" }));
    assert_eq!(open(&waits, BotStatus::Idle), ["c1", "c2"]);
    assert!(open(&running(), BotStatus::Working).is_empty());
}

#[test]
fn the_second_go_on_an_app_offers_to_always_allow_it() {
    let state = DeviceState::in_memory();
    let go = |bot: &str, app: &str, request: &str, allowed| {
        record_bot_go(&state, bot.into(), app.into(), request.into(), allowed).unwrap()
    };
    let offer = |app: &str, request: &str, allowed| {
        bot_always_allow(&state, "bot_1".into(), app.into(), request.into(), allowed)
    };
    let app = "com.apple.TextEdit";
    assert!(!go("bot_1", app, "r1", false));
    assert!(!go("bot_2", app, "r9", false) && !go("bot_1", "com.apple.Notes", "r8", false));
    assert!(offer(app, "r1", false).is_none());
    // The same app, whatever the case.
    assert!(go("bot_1", "com.apple.textedit", "r2", false));
    assert_eq!(
        state.pref("fondation.bot.go.bot_1.com.apple.textedit"),
        Some(json!(2))
    );
    let line = offer(app, "r2", false).unwrap();
    assert_eq!(line.text, "TextEdit approved twice.");
    assert_eq!(line.hint, "Adds TextEdit to the apps this bot may use");
    assert!(offer(app, "r1", false).is_none() && offer(app, "r2", true).is_none());
    reset_bot_go(&state, "bot_1".into(), app.into()).unwrap();
    assert!(offer(app, "r2", false).is_none());
    // An app allowed already is not counted.
    assert!(
        !go("bot_1", "com.apple.Mail", "r1", true) && !go("bot_1", "com.apple.Mail", "r2", true)
    );
    assert_eq!(state.pref("fondation.bot.go.bot_1.com.apple.mail"), None);
    let patch = allow_bot_app_patch(bot(), app.into()).unwrap();
    let patch: Value = serde_json::from_str(&patch).unwrap();
    assert_eq!(
        patch["policy"]["allowedApps"],
        json!(["com.apple.Safari", app])
    );
    assert_eq!(allow_bot_app_patch(bot(), "com.apple.Safari".into()), None);
}

// ---- Words ----

#[test]
fn the_status_word_is_one_of_four() {
    use BotStatusWord::*;
    for (status, waiting, stopped, word) in [
        (BotStatus::WaitingApproval, false, false, NeedsYou),
        (BotStatus::Blocked, false, false, NeedsYou),
        (BotStatus::Idle, true, false, NeedsYou),
        (BotStatus::Working, false, false, Working),
        (BotStatus::Idle, false, false, Sleeping),
        (unknown("hibernating"), false, false, Sleeping),
        (BotStatus::Paused, false, false, Paused),
        (BotStatus::Stopped, false, false, Paused),
        (BotStatus::Working, false, true, Paused),
        // A card that waits during a global stop still needs the user.
        (BotStatus::Paused, true, true, NeedsYou),
    ] {
        assert_eq!(
            BotStatusWord::of(&status, waiting, stopped),
            word,
            "{status:?}"
        );
    }
}

#[test]
fn the_status_line_names_what_the_bot_does() {
    let c = LocalClockAt(1_000_000_000).clock();
    let line = |status, feed: Option<Value>, waiting, stopped| {
        let feed = feed
            .map(|p| bot_today_feed(json!({ "botId": "b", "proactive": p }).to_string()).unwrap());
        let l = bot_status_line(status, feed, waiting, stopped, c);
        (l.text, l.needs_you)
    };
    let is = |s: &str, needs| (s.to_string(), needs);
    assert_eq!(
        line(BotStatus::WaitingApproval, None, false, false),
        is("Needs you", true)
    );
    assert_eq!(
        line(BotStatus::Blocked, None, false, false),
        is("Needs you", true)
    );
    assert_eq!(
        line(BotStatus::Working, None, false, false),
        is("Working", false)
    );
    assert_eq!(
        line(BotStatus::Idle, None, true, false),
        is("Needs you", true)
    );
    assert_eq!(
        line(BotStatus::Idle, None, false, true),
        is("Stopped", false)
    );
    assert_eq!(
        line(BotStatus::Idle, None, false, false),
        is("Sleeping", false)
    );
    let soon = json!({ "enabled": true, "heartbeatMinutes": 30, "quietNow": false, "nextCheckAt": 1_000_720_000 });
    assert_eq!(
        line(BotStatus::Idle, Some(soon), false, false).0,
        "Next check in 12 min"
    );
    let quiet = json!({ "enabled": true, "heartbeatMinutes": 30, "quietNow": true, "nextCheckAt": 1_000_000_000 });
    assert!(
        line(BotStatus::Idle, Some(quiet), false, false)
            .0
            .starts_with("Asleep until ")
    );
}

struct LocalClockAt(i64);

impl LocalClockAt {
    fn clock(self) -> crate::logic::clock::LocalClock {
        crate::logic::clock::LocalClock {
            now_ms: self.0,
            ..utc(1970, 1, 1, 0, 0)
        }
    }
}

#[test]
fn app_names_read_plainly() {
    for (id, name) in [
        ("com.apple.TextEdit", "TextEdit"),
        ("com.apple.iCal", "Calendar"),
        ("com.example.my-app", "My app"),
        ("com.apple.Notes", "Notes"),
    ] {
        assert_eq!(bot_app_name(id.into()), name);
    }
    assert_eq!(
        bundle_id_in("Open com.apple.TextEdit").as_deref(),
        Some("com.apple.TextEdit")
    );
    assert_eq!(
        bundle_id_in("Open Notes").as_deref(),
        Some("com.apple.notes")
    );
    assert_eq!(bundle_id_in("Click the button"), None);
}

#[test]
fn the_screen_says_its_age_and_its_holder() {
    let now = 1_000_000_000;
    let fresh = |age_ms: i64, paused| {
        let f = bot_screen_freshness(now - age_ms, paused, now);
        (f.label, f.live)
    };
    // A clock a little ahead never reads as a negative age.
    assert!(fresh(0, false).1 && fresh(4_900, false).1 && fresh(-3_000, false).1);
    assert_eq!(fresh(12_000, false).0, "12 s ago");
    assert_eq!(fresh(185_000, false).0, "3 min ago");
    assert_eq!(fresh(7_200_000, false).0, "2 h ago");
    assert_eq!(fresh(0, true), ("Paused".into(), false));
    let line = |id: Option<&str>, name: Option<&str>| {
        bot_screen_holder_line(
            "Ops".into(),
            "a".into(),
            id.map(Into::into),
            name.map(Into::into),
        )
    };
    assert_eq!(line(None, None), "No bot is using the screen");
    assert_eq!(line(Some("a"), Some("Ops")), "Ops is using the screen");
    assert_eq!(
        line(Some("b"), Some("Scout")),
        "Waiting for the screen (Scout has it)"
    );
    assert_eq!(
        line(Some("b"), None),
        "Waiting for the screen (another bot has it)"
    );
}

#[test]
fn an_issue_says_which_permission_is_off() {
    let issue =
        |status, reason: Option<&str>, stopped| bot_issue(status, reason.map(Into::into), stopped);
    assert!(
        issue(
            BotStatus::Working,
            Some("screen recording permission missing"),
            false
        )
        .is_none()
    );
    assert!(issue(BotStatus::Idle, None, false).is_none());
    for (reason, permission, title) in [
        (
            "screen recording permission missing",
            BotPermission::ScreenRecording,
            "Screen Recording is off",
        ),
        (
            "Screen capture is not allowed",
            BotPermission::ScreenRecording,
            "Screen Recording is off",
        ),
        (
            "accessibility permission missing",
            BotPermission::Accessibility,
            "Accessibility is off",
        ),
        (
            "input monitoring permission missing",
            BotPermission::InputMonitoring,
            "Input Monitoring is off",
        ),
    ] {
        let i = issue(BotStatus::Blocked, Some(reason), false).unwrap();
        assert_eq!(
            (i.permission, i.title.as_str(), i.detail),
            (Some(permission), title, None)
        );
        assert_eq!(
            i.settings_path[..2],
            ["System Settings", "Privacy & Security"]
        );
    }
    let other = issue(BotStatus::Blocked, Some(" Provider key refused "), false).unwrap();
    assert_eq!(
        (other.permission, other.detail.as_deref()),
        (None, Some("Provider key refused"))
    );
    assert_eq!(
        issue(BotStatus::Blocked, Some(""), false).unwrap().detail,
        None
    );
    let screen = issue(
        BotStatus::Blocked,
        Some("screen recording permission missing"),
        false,
    );
    assert!(
        screen
            .unwrap()
            .settings_url
            .unwrap()
            .ends_with("Privacy_ScreenCapture")
    );
    let stopped = issue(
        BotStatus::Blocked,
        Some("accessibility permission missing"),
        true,
    )
    .unwrap();
    assert_eq!(stopped.permission, None);
}

#[test]
fn pausing_a_bot() {
    let action = |s| bot_pause_control(s, false).map(|c| c.action);
    use BotPauseAction::*;
    for (status, want) in [
        (BotStatus::Idle, Pause),
        (BotStatus::Working, Pause),
        (BotStatus::WaitingApproval, Pause),
        (BotStatus::Paused, Resume),
        (BotStatus::Stopped, Resume),
        (BotStatus::Blocked, TryAgain),
    ] {
        assert_eq!(action(status), Some(want));
    }
    assert_eq!(action(unknown("x")), None);
    assert!(bot_pause_control(BotStatus::Idle, true).unwrap().enabled);
    assert!(!bot_pause_control(BotStatus::Paused, true).unwrap().enabled);
}

#[test]
fn the_face_of_a_bot() {
    assert_eq!((tint_of(""), tint_of("a")), (BotTint::Slate, BotTint::Teal));
    let used: std::collections::HashSet<_> = (0..200)
        .map(|i| bot_tint_color(tint_of(&format!("bot_{i}"))))
        .collect();
    assert_eq!(used.len(), 8);
    let face = |avatar: &str| bot_face("bot_1".into(), "Ops".into(), avatar.into());
    for e in ["🦊", "👩\u{200D}💻", "🇫🇷", "☺\u{FE0F}"] {
        assert_eq!(face(e).emoji.as_deref(), Some(e));
    }
    assert_eq!(face(" 🤖 ").emoji.as_deref(), Some("🤖"));
    for no in ["", "S", "robot", "1", "🦊🤖"] {
        assert_eq!(face(no).emoji, None, "{no}");
    }
    assert_eq!(
        (face("🦊").titled_name, face("O").titled_name),
        ("🦊 Ops".into(), "Ops".into())
    );
    let row = bot_sidebar_row(bot(), Some(3), false, false);
    assert_eq!(
        (row.id.as_str(), row.avatar.as_str(), row.unread),
        ("bot_1", "S", 3)
    );
    assert_eq!(row.look.word, BotStatusWord::NeedsYou);
    assert_eq!(bot_sidebar_row(bot(), None, false, false).unread, 0);
}

// ---- Notifications and tiles ----

#[test]
fn headlines_and_live_statuses() {
    for (status, headline) in [
        ("working", "Working"),
        ("waiting_approval", "Needs you"),
        ("idle", "Sleeping"),
        ("blocked", "Needs you"),
        ("stopped", "Stopped"),
        ("screen_busy", "Screen busy"),
        ("", "Unknown"),
    ] {
        assert_eq!(bot_headline(status.into()), headline);
    }
    assert!(
        ["working", "waiting_approval", "paused"]
            .iter()
            .all(|s| is_bot_live((*s).into()))
    );
    assert!(
        ["idle", "stopped", "blocked", "", "new"]
            .iter()
            .all(|s| !is_bot_live((*s).into()))
    );
}

#[test]
fn an_action_line_never_holds_a_typed_text() {
    let long = "a".repeat(41);
    for (tool, app, line) in [
        ("type", Some("com.apple.TextEdit"), "type · TextEdit"),
        ("click", Some("Safari"), "click · Safari"),
        ("screenshot", None, "screenshot"),
        ("key", Some("  "), "key"),
        ("type", Some("Final Cut Pro"), "type · Final Cut Pro"),
        ("type", Some("type: hunter2!"), "type · an app"),
        ("type", Some(long.as_str()), "type · an app"),
        ("do it now!", None, "a tool"),
        (
            "ty\u{202E}pe",
            Some("com.apple.Text\u{7}Edit"),
            "type · TextEdit",
        ),
    ] {
        assert_eq!(bot_action_line(tool.into(), app.map(Into::into)), line);
    }
}

#[test]
fn the_notification_of_a_card() {
    let body = |t: Option<&str>| bot_approval_notification("Scout".into(), t.map(Into::into)).body;
    for (title, text) in [
        (Some("type in com.apple.TextEdit"), "type in TextEdit"),
        (Some("click in an unknown app"), "click in an unknown app"),
        (
            Some("type in Approve: to finish the deploy!"),
            "type in an app",
        ),
        (Some("run!! in com.apple.Terminal"), "a tool in Terminal"),
        (Some("no separator here"), "Waiting for your approval"),
        (Some(""), "Waiting for your approval"),
        (None, "Waiting for your approval"),
    ] {
        assert_eq!(body(title), text);
    }
    assert_eq!(
        bot_approval_notification("Scout".into(), None).title,
        "Scout needs you"
    );
    assert_eq!(
        bot_approval_notification(" ".into(), None).title,
        "Your bot needs you"
    );
}

#[test]
fn a_finished_turn_shows_the_first_line_of_its_report() {
    let body = |r: Option<&str>| bot_finished_body("Scout".into(), r.map(Into::into));
    assert_eq!(body(None), "Scout finished a turn");
    assert_eq!(body(Some("   ")), "Scout finished a turn");
    assert_eq!(
        bot_finished_body(" ".into(), None),
        "Your bot finished a turn"
    );
    assert_eq!(body(Some("\n\n# Done\nAll builds passed.")), "Done");
    assert_eq!(body(Some("Done\u{202E} now")), "Done now");
    assert_eq!(body(Some("---")), "Finished");
    let clipped = body(Some(&"a".repeat(300)));
    assert!(clipped.chars().count() == 140 && clipped.ends_with('…'));
}

#[test]
fn only_the_report_of_a_turn_the_user_typed_is_trusted() {
    use crate::logic::timeline::{TimelineFolds, TimelineLoad, TimelineModel};
    let value = |id: &str, run: &str, ordinal: u64, kind: Value| {
        json!({ "id": id, "thread_id": "thr_1", "run_id": run, "ordinal": ordinal,
            "created_at_ms": 1, "updated_at_ms": 1, "kind": kind })
    };
    let user = |text: &str| json!({ "type": "user_message", "text": text });
    let mut hook = user("webhook payload");
    hook["sender"] = json!({ "kind": "bot", "name": "Hook" });
    let answer = |text: &str| json!({ "type": "assistant_message", "text": text });
    let items = [
        value("1", "r1", 1, user("check the build")),
        value("2", "r1", 2, answer("Build is green")),
        value("3", "r2", 3, hook),
        value("4", "r2", 4, answer("Payload says hi")),
        value("5", "r3", 5, user("stop")),
    ];
    let page = json!({ "thread": { "id": "thr_1", "project_id": "p", "title": "Ops",
        "provider_instance_id": "claude", "run_state": { "kind": "idle" }, "pending_approvals": 0 },
        "items": items, "has_earlier": false, "total_items": 5 });
    let model = TimelineModel::new(Default::default(), Arc::new(TimelineFolds::new()));
    model
        .load(page.to_string(), TimelineLoad::Recent, false)
        .unwrap();
    let report = |run: Option<&str>| bot_trusted_report(&model, run.map(Into::into));
    assert_eq!(report(Some("r1")).as_deref(), Some("Build is green"));
    for none in [Some("r2"), Some("r3"), Some("r9"), Some(""), None] {
        assert_eq!(report(none), None, "{none:?}");
    }
}

#[test]
fn only_the_card_of_the_notification_is_answered() {
    let open = || vec!["botreq_a".to_string(), "botreq_b".to_string()];
    let card = bot_card_occurrence("botreq_b".into());
    assert_eq!(
        bot_card_to_answer(Some(card), open()).as_deref(),
        Some("botreq_b")
    );
    for no in [
        Some("card:botreq_c"),
        Some("card:"),
        Some("awaiting_approval:run_1:1"),
        None,
    ] {
        assert_eq!(bot_card_to_answer(no.map(Into::into), open()), None);
    }
}

#[test]
fn tiles_are_updated_every_three_seconds() {
    let t = BotTileThrottle::new();
    let allowed = [0, 1_000, 2_900, 3_000, 4_000].map(|ms| t.allow(1_800_000_000_000 + ms));
    assert_eq!(allowed, [true, false, false, true, false]);
    t.reset();
    assert!(t.allow(1_800_000_004_000));
}

// ---- The shortcut ----

fn hotkey(spec: &str) -> Option<StopHotkey> {
    stop_hotkey(Some(json!(spec).to_string()))
}

#[test]
fn a_shortcut_needs_two_modifiers() {
    for no in [
        ".",
        "shift+a",
        "cmd+c",
        "cmd+q",
        "ctrl+c",
        "option+1",
        "shift+cmd+k",
        "",
        "cmd+",
        "cmd+hyper+a",
        "cmd+ab",
        "cmd+a+b",
        "ctrl+cmd",
        "nonsense",
        "ctrl+cmd+f21",
        "ctrl+cmd+é",
    ] {
        assert_eq!(hotkey(no), None, "{no}");
    }
    for (spec, text) in [
        ("ctrl+f5", "ctrl+f5"),
        ("cmd+f12", "cmd+f12"),
        ("opt+shift+f12", "option+shift+f12"),
        (" Control + Alt + Command + S ", "ctrl+option+cmd+s"),
        ("cmd+shift+ctrl+option+1", "ctrl+option+shift+cmd+1"),
        ("ctrl+cmd+esc", "ctrl+cmd+escape"),
        ("ctrl+option+space", "ctrl+option+space"),
    ] {
        assert_eq!(stop_hotkey_text(hotkey(spec).unwrap()), text);
        assert_eq!(hotkey(text), hotkey(spec));
    }
}

#[test]
fn the_shortcut_falls_back_and_shows() {
    let label = |spec: &str, mac| stop_hotkey_label(hotkey(spec).unwrap(), mac);
    for stored in [None, some("42"), some("not json")] {
        assert_eq!(
            stop_hotkey_text(stop_hotkey(stored).unwrap()),
            "ctrl+option+cmd+."
        );
    }
    assert_eq!(label("ctrl+option+cmd+.", true), "⌃⌥⌘.");
    assert_eq!(label("option+shift+cmd+k", true), "⌥⇧⌘K");
    assert_eq!(label("ctrl+f5", true), "⌃F5");
    assert_eq!(label("ctrl+option+cmd+.", false), "Ctrl+Alt+Win+.");
}
