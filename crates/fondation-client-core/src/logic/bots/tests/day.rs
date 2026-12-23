use super::*;
use crate::logic::clock::{LocalClock, utc};

const DAY: i64 = 1_766_016_000;

/// 2025-12-18 at h:m UTC.
fn at(h: i64, m: i64) -> i64 {
    (DAY + h * 3600 + m * 60) * 1000
}

fn clock(h: i64, m: i64) -> LocalClock {
    LocalClock {
        now_ms: at(h, m),
        ..utc(2025, 12, 18, 0, 0)
    }
}

fn done(id: &str, kind: &str, at: i64, title: &str) -> BotDoneItem {
    BotDoneItem {
        id: id.into(),
        kind: kind.into(),
        at,
        title: title.into(),
        text: None,
        inbox_id: String::new(),
        delivered_via: None,
        source: None,
    }
}

fn feed() -> BotTodayFeed {
    bot_today_feed(r#"{"botId":"b"}"#.into()).unwrap()
}

fn input(feed: Option<BotTodayFeed>, status: BotStatus) -> BotDayInput {
    BotDayInput {
        bot_name: "Ops".into(),
        status,
        feed,
        needs_you: vec![],
        waiting_elsewhere: 0,
        cost: None,
        shows_spend: false,
        queued: 0,
    }
}

fn sentences(d: &BotDay) -> Vec<&str> {
    d.highlights.iter().map(|h| h.sentence.as_str()).collect()
}

fn hours(times: &[i64]) -> BotTodayFeed {
    let items = times.iter().enumerate();
    let items = items.map(|(i, h)| done(&i.to_string(), "turn", at(*h, i as i64), "T"));
    BotTodayFeed {
        done: items.collect(),
        ..feed()
    }
}

#[test]
fn an_empty_day_is_quiet() {
    let d = bot_day(input(None, BotStatus::Idle), clock(10, 0));
    assert_eq!((d.done_count, d.next_run_at, d.hourly.len()), (0, None, 24));
    assert_eq!(
        d.ring,
        BotRing {
            done: 0.0,
            running: 0.0,
            waiting: 0.0
        }
    );
    assert_eq!(sentences(&d), ["Ops has a quiet day so far"]);
    assert_eq!(d.calm.as_deref(), Some("Nothing waiting, nothing planned"));
    assert_eq!(d.ring_label, "0 done today");
}

#[test]
fn a_day_counts_its_hours_its_ring_and_its_highlights() {
    let mut f = feed();
    f.done = vec![
        done("1", "turn", at(9, 5), "Shipped PR"),
        done("2", "turn", at(9, 40), "Triage"),
        done("3", "proactive", at(14, 0), "Heads up"),
    ];
    f.proactive.enabled = true;
    f.upcoming.next_check_at = Some(at(15, 0));
    f.upcoming.evening_briefing_at = Some(at(18, 0));
    let mut i = input(Some(f), BotStatus::Working);
    i.needs_you = vec![BotNeedsYou::Approval {
        request_id: "r".into(),
        thread_id: "t".into(),
        title: "Push to main".into(),
        detail: String::new(),
        opened_at: at(14, 48),
    }];
    let d = bot_day(i, clock(15, 0));
    assert_eq!(
        (d.done_count, d.proactive_count, d.hourly[9], d.hourly[14]),
        (3, 1, 2, 1)
    );
    assert!((d.ring.done - 0.6).abs() < 0.001 && (d.ring.running - 0.2).abs() < 0.001);
    assert_eq!(
        (d.next_run_at, d.next_run_title.as_deref()),
        (Some(at(15, 0)), Some("Next check"))
    );
    assert_eq!(
        sentences(&d),
        [
            "Waiting for your OK for 12 min",
            "Did 3 things today",
            "Spoke first once"
        ]
    );
    use BotEventKind::*;
    let kinds: Vec<_> = d.events.iter().map(|e| e.kind).collect();
    assert_eq!(
        kinds,
        [Done, Done, Proactive, Waiting, NextCheck, NextBriefing]
    );
    assert_eq!(d.events.iter().filter(|e| e.past).count(), 4);
    let facts: Vec<_> = d
        .facts
        .iter()
        .map(|f| (f.value.as_str(), f.label.as_str()))
        .collect();
    assert_eq!(
        facts,
        [
            ("1", "needs you"),
            ("Working", "now"),
            ("1", "more planned today"),
            ("Now", "next check")
        ]
    );
    assert_eq!(d.calm, None);
}

#[test]
fn the_budget_warns_before_its_limit() {
    let cost = r#"{"day":"2026-12-18","usd":4.5,"limitUsd":5,"inputTokens":0,"outputTokens":0,"requests":3}"#;
    let mut i = input(Some(feed()), BotStatus::Idle);
    i.cost = bot_day_cost(cost.into());
    i.shows_spend = true;
    let d = bot_day(i, clock(10, 0));
    assert_eq!(d.budget_share, Some(0.9));
    assert_eq!(sentences(&d), ["Used 90% of today's spend cap"]);
    assert_eq!(d.facts[0].value, "4.50 $");
    assert_eq!(d.ring_label, "0 done today, spent 4.50 dollars of 5.00");
    assert_eq!(
        (bot_usd_text(None), bot_usd_text(Some(1.234))),
        ("\u{2013}".into(), "1.23 $".into())
    );
}

#[test]
fn durations_and_times() {
    let texts = [12, 60, 65].map(bot_duration_text);
    assert_eq!(texts, ["12 min", "1 hr", "1 hr 5 min"]);
    let c = clock(10, 0);
    assert_eq!(bot_when_text(at(10, 12), c), "in 12 min");
    assert_eq!(bot_when_text(at(9, 0), c), "now");
    assert_eq!(bot_when_text(at(18, 0), c), "at 18:00");
}

#[test]
fn hour_windows() {
    let d = bot_day(
        input(Some(hours(&[9, 9, 14])), BotStatus::Idle),
        clock(15, 1),
    );
    assert_eq!((d.active_hours.len(), d.active_hours[1]), (8, 2));
    assert_eq!(
        (d.last_hours.len(), d.last_hours[5], d.last_hours[10]),
        (12, 2, 1)
    );
    let early = bot_day(input(None, BotStatus::Idle), clock(2, 0));
    assert_eq!((early.last_hours.len(), early.active_hours.len()), (12, 3));
    assert!(
        d.highlights
            .iter()
            .any(|h| h.kind == BotHighlightKind::Busiest)
    );
    let one_hour = bot_day(input(Some(hours(&[22; 4])), BotStatus::Idle), clock(23, 0));
    assert!(
        one_hour
            .highlights
            .iter()
            .all(|h| h.kind != BotHighlightKind::Busiest)
    );
}

#[test]
fn cards_of_the_home_thread_wait_too() {
    let mut i = input(Some(feed()), BotStatus::WaitingApproval);
    i.waiting_elsewhere = 2;
    let d = bot_day(i, clock(9, 0));
    assert_eq!((d.waiting_count, d.approvals_waiting), (2, 0));
    assert_eq!(d.facts[0].label, "need you");
}

#[test]
fn titles_drop_the_slash_command() {
    use super::digest::done_title;
    for (raw, title) in [
        (
            "/echo Shipped the release notes",
            "Shipped the release notes",
        ),
        ("/echo shipped it", "Shipped it"),
        ("/summarize", "Summarize"),
        ("/daily_report", "Daily report"),
        ("Plain request\nsecond line", "Plain request"),
        ("", "Turn"),
        ("/", "Turn"),
    ] {
        assert_eq!(done_title(raw), title, "{raw}");
    }
}

#[test]
fn sources_in_words_or_none() {
    use super::digest::source_text;
    let text = |s: Option<&str>, kind| source_text(s, kind);
    assert_eq!(text(Some("app"), "turn").as_deref(), Some("You"));
    assert_eq!(text(Some("schedule"), "turn").as_deref(), Some("Scheduled"));
    assert_eq!(text(Some("telegram"), "turn").as_deref(), Some("Telegram"));
    assert_eq!(text(None, "proactive").as_deref(), Some("On its own"));
    assert_eq!(
        (text(None, "briefing"), text(Some("mystery"), "turn")),
        (None, None)
    );
}

#[test]
fn the_usual_day_and_the_pace() {
    use super::digest::{pace_sentence, usual, usual_text};
    assert_eq!(usual(&[0, 0, 0, 0, 0, 2, 4]), None);
    assert_eq!(usual(&[1, 0, 0, 0, 0, 2, 4]), Some(1.0));
    assert_eq!([3.26, 3.67, 4.0].map(usual_text), ["3", "4", "4"]);
    for (done, to_do, usual, text) in [
        (0, 0, None, "Quiet day so far"),
        (4, 0, None, "Everything asked today is done"),
        (1, 2, None, "2 things still to do"),
        (1, 1, None, "1 thing still to do"),
        (6, 0, Some(4.0), "Busier than usual"),
        (4, 0, Some(4.0), "A usual day's work, done"),
        (3, 0, Some(4.0), "On its usual pace"),
        (1, 0, Some(4.0), "Quieter than usual so far"),
    ] {
        assert_eq!(pace_sentence(done, to_do, usual), text);
    }
}

#[test]
fn the_goal_is_the_usual_day_or_the_plan() {
    let mut f = feed();
    let item = done("1", "turn", at(9, 0), "/echo Shipped it");
    f.done = vec![BotDoneItem {
        source: some("app"),
        ..item
    }];
    let plain = bot_day(input(Some(f.clone()), BotStatus::Working), clock(10, 0));
    assert_eq!(
        (plain.usual, plain.goal, plain.goal_share),
        (None, 2.0, 0.5)
    );
    assert_eq!(plain.sentence, "1 thing still to do");
    f.history = vec![2, 0, 3, 0, 5, 0, 4];
    let d = bot_day(input(Some(f), BotStatus::Idle), clock(10, 0));
    assert_eq!((d.usual, d.goal, d.goal_share), (Some(2.0), 2.0, 0.5));
    let first = &d.events[0];
    assert_eq!(
        (first.title.as_str(), first.detail.as_deref()),
        ("Shipped it", Some("You"))
    );
}

#[test]
fn the_week_needs_three_active_days() {
    let with = |history: &[i64]| BotTodayFeed {
        history: history.into(),
        ..feed()
    };
    let day = |f| bot_day(input(Some(f), BotStatus::Idle), clock(15, 0)).chart;
    assert_eq!(day(with(&[0, 0, 0, 0, 0, 1, 2])), None);
    let week = day(with(&[1, 0, 0, 0, 3, 1, 2])).unwrap();
    assert!(week.by_day && week.points.len() == 7 && week.span == "Last 7 days");
    assert_eq!(week.points[6].at_ms, at(0, 0));
    let hourly = day(hours(&[9, 11, 14])).unwrap();
    assert!(!hourly.by_day && hourly.points.len() == 7 && hourly.points[0].value == 1.0);
}

#[test]
fn the_journal_in_words_and_numbers() {
    let looks = ["read_window", "app_list", "custom_tool"].map(|t| bot_action_look(t.into()).text);
    assert_eq!(looks, ["Read window", "List apps", "Custom tool"]);
    assert_eq!(bot_action_look("click".into()).symbol, "cursorarrow.click");
    let rows = json!([
        { "id": "a", "tool": "click", "decision": "auto", "outcome": "ok", "durationMs": 100, "createdAt": 1000 },
        { "id": "b", "tool": "type", "decision": "approved_once", "outcome": "ok", "durationMs": 300, "createdAt": 2000 },
        { "id": "c", "tool": "key", "decision": "denied", "outcome": "error", "durationMs": 200, "createdAt": 3000 }]);
    let s = bot_journal_summary(bot_journal(rows.to_string()));
    assert_eq!(
        (s.actions, s.asked, s.problems, s.median_ms),
        (3, 2, 1, Some(200))
    );
    assert_eq!((s.buckets.len(), s.buckets.iter().sum::<u32>()), (16, 3));
    assert_eq!(bot_journal_summary(vec![]).median_ms, None);
}

// ---- Today feed ----

const FEED: &str = r#"{"botId":"bot_a","generatedAt":1765890000000,
 "proactive":{"enabled":true,"heartbeatMinutes":30,"quietNow":false,"nextCheckAt":1765890720000},
 "needsYou":[
   {"kind":"approval","requestId":"botreq_1","threadId":"thr_1","title":"click on this Mac","detail":"Mail","openedAt":1},
   {"kind":"memory","id":"sug_1","text":"Prefers meetings after 10:00","reason":"declined 3 invites","status":"pending","createdAt":2},
   {"kind":"loop","id":"loop_1","title":"Follow up with the landlord","dueAt":1765880000000,"status":"open","createdAt":3},
   {"kind":"future_kind","id":"x"}],
 "done":[
   {"id":"pro_1","kind":"proactive","at":1765880000000,"title":"Ops finished the build","inboxId":"inb_1","deliveredVia":"imessage"},
   {"id":"inb_3","kind":"turn","at":1765860000000,"title":"Rename the files","inboxId":"inb_3","source":"app"}],
 "quietChecks":{"count":6,"since":1765850000000},
 "upcoming":{"nextCheckAt":1765890720000,"morningBriefingAt":null,"eveningBriefingAt":1765904400000,
   "quietHours":{"enabled":true,"start":"22:00","end":"08:00"},
   "schedules":[{"id":"sch_1","title":"Nightly build"}],
   "loops":[{"id":"loop_2","title":"Renew passport","status":"open","createdAt":4}]}}"#;

#[test]
fn the_today_feed_skips_what_it_does_not_know() {
    let f = bot_today_feed(FEED.into()).unwrap();
    let keys: Vec<_> = f.needs_you.iter().map(BotNeedsYou::key).collect();
    assert_eq!(keys, ["approval:botreq_1", "memory:sug_1", "loop:loop_1"]);
    assert!(f.proactive.enabled);
    assert_eq!(
        (f.done.len(), f.done[0].delivered_via),
        (2, Some(BotDelivery::Imessage))
    );
    assert_eq!((f.quiet_checks, f.upcoming.morning_briefing_at), (6, None));
    assert_eq!(f.upcoming.schedules[0].title, "Nightly build");
    assert_eq!(f.upcoming.loops[0].title, "Renew passport");
    assert!(bot_today_feed("[]".into()).is_none());
}

#[test]
fn proactive_settings_go_both_ways() {
    let empty = bot_proactive_settings("{}".into()).unwrap();
    assert!(!empty.enabled && empty.heartbeat_minutes == 30 && empty.quiet_hours.enabled);
    let json = r#"{"enabled":true,"heartbeatMinutes":15,"quietHours":{"enabled":false,"start":"23:00","end":"07:00"},"sources":["mail_calendar","web","unknown_source"],"instructions":"Family first.","delivery":"telegram","briefings":{"morning":{"enabled":true,"time":"07:30"},"evening":{"enabled":false,"time":"18:00"}}}"#;
    let s = bot_proactive_settings(json.into()).unwrap();
    assert_eq!(
        s.sources,
        [BotProactiveSource::MailCalendar, BotProactiveSource::Web]
    );
    assert_eq!(
        (s.delivery, s.morning.time.as_str()),
        (BotDelivery::Telegram, "07:30")
    );
    let wire = bot_proactive_settings_json(s.clone());
    assert_eq!(bot_proactive_settings(wire.clone()).unwrap(), s);
    let mut want: Value = serde_json::from_str(json).unwrap();
    want["sources"] = json!(["mail_calendar", "web"]);
    assert_eq!(serde_json::from_str::<Value>(&wire).unwrap(), want);
}

#[test]
fn templates_that_speak_first() {
    let a = bot_template_proactive(BotTemplate::Assistant).unwrap();
    assert!(a.enabled && a.morning.enabled && a.quiet_hours.enabled);
    assert_eq!(
        a.sources,
        [
            BotProactiveSource::MailCalendar,
            BotProactiveSource::Channels
        ]
    );
    let o = bot_template_proactive(BotTemplate::OpsNight).unwrap();
    assert_eq!((o.heartbeat_minutes, o.quiet_hours.enabled), (15, false));
    assert_eq!(o.sources, [BotProactiveSource::FondationThreads]);
    assert!(bot_template_proactive(BotTemplate::Empty).is_none());
    let call = bot_template_settings_call("bot_a".into(), BotTemplate::OpsNight).unwrap();
    assert_eq!(
        (call.path.as_str(), &body(&call)["heartbeatMinutes"]),
        ("/api/bots/bot_a/proactive", &json!(15))
    );
    assert!(bot_template_settings_call("bot_a".into(), BotTemplate::AppOperator).is_none());
}

#[test]
fn the_pill_and_the_tiles() {
    let c = LocalClock {
        now_ms: 1_765_890_000_000,
        ..clock(0, 0)
    };
    let mut p = BotCheckState {
        enabled: true,
        heartbeat_minutes: 30,
        quiet_now: false,
        next_check_at: Some(1_765_890_720_000),
    };
    assert_eq!(
        bot_proactive_pill(p.clone(), c),
        "Proactive · next check in 12 min"
    );
    p.next_check_at = Some(1_765_889_000_000);
    assert_eq!(bot_proactive_pill(p.clone(), c), "Proactive · checking now");
    p.quiet_now = true;
    p.next_check_at = Some(c.now_ms + 3 * 3_600_000);
    assert_eq!(bot_proactive_pill(p, c), "Proactive · quiet until 16:00");
    assert_eq!(
        [1, 6].map(bot_quiet_checks_text),
        ["1 quiet check", "6 quiet checks"]
    );
    let follow = |id: &str, due: Option<i64>| {
        bot_loop(json!({ "id": id, "title": "x", "dueAt": due }).to_string()).unwrap()
    };
    let tomorrow = Some(c.now_ms + 86_400_000);
    assert_eq!(bot_follow_ups_text(vec![], c), "None");
    let loops = vec![
        follow("a", tomorrow),
        follow("b", tomorrow),
        follow("c", None),
    ];
    assert_eq!(bot_follow_ups_text(loops, c), "2 tomorrow");
    assert_eq!(bot_follow_ups_text(vec![follow("c", None)], c), "1 later");
}

#[test]
fn local_data_says_what_is_missing() {
    let read = |s: &str| bot_local_data(s.into()).unwrap();
    let s = read(
        r#"{"mail":"full_disk_access","calendar":"not_determined","reminders":"ok","helper":"ok"}"#,
    );
    assert!(!s.all_granted && s.can_ask && s.needs_system_settings);
    let labels: Vec<_> = s.lines.iter().map(|l| l.label.as_str()).collect();
    assert_eq!(labels, ["Mail", "Calendars", "Reminders"]);
    assert!(s.lines[0].detail.contains("Full Disk Access") && s.lines[2].ok);
    assert_eq!(s.lines[1].detail, "Not allowed yet");
    let away = read(r#"{"helper":"unavailable"}"#);
    assert!(away.lines.len() == 1 && !away.lines[0].ok);
    let all = read(r#"{"mail":"ok","calendar":"ok","reminders":"ok","helper":"ok"}"#);
    assert!(all.all_granted && !all.can_ask && !all.needs_system_settings);
}

// ---- Cards of the overview ----

#[test]
fn the_card_of_a_bot_says_its_day() {
    let c = clock(15, 0);
    let mut f = hours(&[9]);
    f.done[0].title = "Shipped".into();
    f.upcoming.evening_briefing_at = Some(at(18, 0));
    let day = bot_day(input(Some(f), BotStatus::Idle), c);
    let events = day.events.clone();
    let channels = vec![BotChannelKind::App, BotChannelKind::Telegram];
    let t = bot_card_texts(
        "Ops".into(),
        BotStatusWord::Sleeping,
        day,
        channels,
        None,
        c,
    );
    assert_eq!(t.status, "Live");
    assert!(t.last_activity.starts_with("Shipped, "));
    assert_eq!(t.next_run.as_deref(), Some("Evening briefing, at 18:00"));
    assert!(t.spoken.starts_with("Ops, Live, 1 done today. Listens on "));
    let of = |id: &str| BotEvents {
        bot_id: id.into(),
        bot_name: id.into(),
        avatar: String::new(),
        events: events.clone(),
    };
    let rows = bot_recent_activity(vec![of("a"), of("b")], c);
    let ids: Vec<_> = rows.iter().map(|r| r.id.as_str()).collect();
    assert_eq!(ids, ["a:done:0", "b:done:0"]);
}

#[test]
fn the_tiles_of_the_day() {
    let symbol = |kind: &str, title: &str| bot_done_tile(done("1", kind, 1, title)).symbol;
    assert_eq!(symbol("briefing", "Evening briefing"), "moon.stars.fill");
    assert_eq!(symbol("briefing", "Morning briefing"), "sun.horizon.fill");
    assert_eq!(
        (symbol("proactive", ""), symbol("turn", "")),
        ("sparkle".into(), "checkmark.bubble.fill".into())
    );
    let feed = bot_today_feed(FEED.into()).unwrap();
    let colors: Vec<_> = feed
        .needs_you
        .into_iter()
        .map(|n| bot_needs_you_tile(n).color)
        .collect();
    assert_eq!(colors, [None, Some(0xDB2777), Some(0x3B82F6)]);
}

/// A figure, not a check: `cargo test --release -p fondation-client-core --lib day_speed --
/// --ignored --nocapture`.
#[test]
#[ignore]
fn day_speed() {
    let times: Vec<i64> = (0..5_000).map(|i| i % 24).collect();
    let input = input(Some(hours(&times)), BotStatus::Working);
    let inputs = vec![input; 50];
    let start = std::time::Instant::now();
    for i in inputs {
        assert_eq!(bot_day(i, clock(23, 0)).done_count, 5_000);
    }
    println!("bot_day, 5000 things done: {:?}", start.elapsed() / 50);
    let node = json!({ "type": "stack", "children": [{ "type": "text", "text": "x" }, { "type": "gauge", "value": 1 }] });
    let page = json!({ "type": "list", "items": vec![node; 2_000] }).to_string();
    let start = std::time::Instant::now();
    crate::logic::extensions::ui_node(page);
    println!("ui_node, 6000 nodes: {:?}", start.elapsed());
}
