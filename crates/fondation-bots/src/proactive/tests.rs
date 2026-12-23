use super::files::{LogKind, LogOutcome, read_log};
use super::loops::{LoopAction, LoopError, LoopStatus};
use super::suggestions::SuggestionStatus;
use super::*;
use crate::BotTables;
use crate::inbox::{InboxState, NewInboxEntry};
use crate::model::BotStatus;
use crate::test_support::{TestRuntime, runtime, test_bot};
use axum::body::Body;
use axum::http::{Request, StatusCode, header};
use serde_json::json;
use tower::ServiceExt;

const BOT: &str = "bot_a";
const THREAD: &str = "thread_a";

fn t(h: u32, m: u32) -> NaiveTime {
    NaiveTime::from_hms_opt(h, m, 0).unwrap()
}

fn q(start: &str, end: &str) -> QuietHours {
    QuietHours {
        enabled: true,
        start: start.into(),
        end: end.into(),
    }
}

fn rig() -> (tempfile::TempDir, TestRuntime) {
    let dir = tempfile::tempdir().unwrap();
    let t = runtime(dir.path());
    t.rt.store.create_bot(&test_bot(BOT, THREAD)).unwrap();
    (dir, t)
}

fn bot(t: &TestRuntime) -> Bot {
    t.rt.store.get_bot(BOT).unwrap().unwrap()
}

/// Proactive on, quiet hours off (the tests must not depend on the time of day).
fn enable(t: &TestRuntime, minutes: u32) -> ProactiveSettings {
    let s = ProactiveSettings {
        enabled: true,
        heartbeat_minutes: minutes,
        quiet_hours: QuietHours {
            enabled: false,
            ..QuietHours::default()
        },
        sources: vec![ProactiveSource::FondationThreads],
        instructions: "Ping me about invoices.".into(),
        ..ProactiveSettings::default()
    };
    save_settings(&t.rt.store, BOT, &s, 1).unwrap();
    s
}

fn now(t: &TestRuntime) -> i64 {
    t.rt.supervisor.now_ms()
}

/// Last heartbeat long ago: one is due.
fn overdue(t: &TestRuntime) {
    save_state(
        &t.rt.store,
        BOT,
        &ProactiveState {
            last_heartbeat_at: Some(now(t) - 3_600_000),
            ..ProactiveState::default()
        },
        1,
    );
}

async fn send(t: &TestRuntime, req: Request<Body>) -> (StatusCode, HeaderBag, Vec<u8>) {
    let resp = crate::api::bots_router_with(t.rt.clone(), false)
        .oneshot(req)
        .await
        .unwrap();
    let status = resp.status();
    let headers = resp.headers().clone();
    let body = axum::body::to_bytes(resp.into_body(), usize::MAX)
        .await
        .unwrap()
        .to_vec();
    (status, headers, body)
}

type HeaderBag = axum::http::HeaderMap;

fn json_body(b: &[u8]) -> Value {
    serde_json::from_slice(b).unwrap()
}

// ── Quiet hours and time ─────────────────────────────────────────────────────

#[test]
fn quiet_hours_cross_midnight() {
    let night = q("22:00", "08:00");
    assert!(in_quiet_hours(&night, t(22, 0)));
    assert!(in_quiet_hours(&night, t(3, 15)));
    assert!(in_quiet_hours(&night, t(7, 59)));
    assert!(!in_quiet_hours(&night, t(8, 0)));
    assert!(!in_quiet_hours(&night, t(14, 30)));
    assert!(!in_quiet_hours(&night, t(21, 59)));
}

#[test]
fn quiet_hours_same_day_range_disabled_and_empty() {
    let lunch = q("12:00", "13:30");
    assert!(in_quiet_hours(&lunch, t(12, 0)));
    assert!(in_quiet_hours(&lunch, t(13, 29)));
    assert!(!in_quiet_hours(&lunch, t(13, 30)));
    assert!(!in_quiet_hours(&lunch, t(11, 59)));
    let mut off = q("00:00", "23:59");
    off.enabled = false;
    assert!(!in_quiet_hours(&off, t(10, 0)));
    assert!(!in_quiet_hours(&q("09:00", "09:00"), t(9, 0)));
    assert!(!in_quiet_hours(&q("nope", "08:00"), t(3, 0)));
}

#[test]
fn after_quiet_hours_moves_to_the_end() {
    let night = q("22:00", "08:00");
    let d = NaiveDate::from_ymd_opt(2026, 12, 16).unwrap();
    assert_eq!(
        after_quiet_hours(&night, d.and_time(t(23, 0))),
        (d + chrono::Duration::days(1)).and_time(t(8, 0))
    );
    assert_eq!(
        after_quiet_hours(&night, d.and_time(t(6, 0))),
        d.and_time(t(8, 0))
    );
    assert_eq!(
        after_quiet_hours(&night, d.and_time(t(14, 0))),
        d.and_time(t(14, 0))
    );
}

#[test]
fn parse_hhmm_accepts_only_clock_times() {
    assert_eq!(parse_hhmm("08:00"), Some(t(8, 0)));
    assert_eq!(parse_hhmm("7:05"), Some(t(7, 5)));
    for bad in ["", "8", "24:00", "08:60", "08:0", "aa:bb"] {
        assert_eq!(parse_hhmm(bad), None, "{bad}");
    }
}

// ── NOTHING ──────────────────────────────────────────────────────────────────

#[test]
fn nothing_replies_are_recognised() {
    for quiet in [
        "NOTHING",
        " NOTHING\n",
        "**NOTHING**",
        "`NOTHING`.",
        "Nothing.",
        "",
    ] {
        assert!(is_nothing(quiet), "{quiet:?}");
    }
    for loud in [
        "NOTHING urgent, but your build failed",
        "Marc replied: Thursday works.",
        "nothing to report except the invoice",
    ] {
        assert!(!is_nothing(loud), "{loud:?}");
    }
}

// ── Settings ─────────────────────────────────────────────────────────────────

#[test]
fn settings_defaults_match_the_spec() {
    let s: ProactiveSettings = serde_json::from_str("{}").unwrap();
    assert!(!s.enabled);
    assert_eq!(s.heartbeat_minutes, 30);
    assert_eq!(s.quiet_hours, q("22:00", "08:00"));
    assert!(s.sources.is_empty());
    assert_eq!(s.delivery, Delivery::App);
    assert_eq!(s.briefings.morning.time, "08:00");
    assert_eq!(s.briefings.evening.time, "18:00");
    assert!(!s.briefings.morning.enabled && !s.briefings.evening.enabled);
}

#[test]
fn validate_refuses_out_of_bounds() {
    let mut s = ProactiveSettings {
        heartbeat_minutes: 4,
        ..ProactiveSettings::default()
    };
    assert!(s.validate().is_err());
    s.heartbeat_minutes = 1441;
    assert!(s.validate().is_err());
    s.heartbeat_minutes = 5;
    s.quiet_hours.start = "25:00".into();
    assert!(s.validate().is_err());
    s.quiet_hours.start = "22:00".into();
    s.instructions = "x".repeat(MAX_INSTRUCTIONS_CHARS + 1);
    assert!(s.validate().is_err());
    s.instructions.clear();
    s.sources = vec![
        ProactiveSource::Web,
        ProactiveSource::Web,
        ProactiveSource::Channels,
    ];
    s.validate().unwrap();
    assert_eq!(s.sources, [ProactiveSource::Web, ProactiveSource::Channels]);
}

#[tokio::test]
async fn settings_round_trip_through_the_routes() {
    let (_d, t) = rig();
    let (st, _, b) = send(
        &t,
        Request::get(format!("/api/bots/{BOT}/proactive"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(json_body(&b)["enabled"], false);
    let body = json!({
        "enabled": true,
        "heartbeatMinutes": 15,
        "quietHours": {"enabled": true, "start": "23:00", "end": "07:00"},
        "sources": ["mail_calendar", "channels", "fondation_threads", "web"],
        "instructions": "Family first.",
        "delivery": "telegram",
        "briefings": {"morning": {"enabled": true, "time": "07:30"}, "evening": {"enabled": false, "time": "18:00"}}
    });
    let (st, _, b) = send(
        &t,
        Request::put(format!("/api/bots/{BOT}/proactive"))
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(body.to_string()))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "{}", String::from_utf8_lossy(&b));
    assert_eq!(json_body(&b), body);
    let (_, _, b) = send(
        &t,
        Request::get(format!("/api/bots/{BOT}/proactive"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(json_body(&b), body);
    // Turning it on started the heartbeat count.
    assert!(state(&t.rt.store, BOT).last_heartbeat_at.is_some());

    let (st, _, b) = send(
        &t,
        Request::put(format!("/api/bots/{BOT}/proactive"))
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(r#"{"enabled":true,"heartbeatMinutes":2}"#))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::BAD_REQUEST);
    assert_eq!(json_body(&b)["code"], "bad_request");
    let (st, _, _) = send(
        &t,
        Request::get("/api/bots/bot_zz/proactive")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::NOT_FOUND);
}

#[test]
fn templates_turn_proactive_on_for_assistant_and_ops() {
    let a = template_settings(BotTemplate::Assistant).unwrap();
    assert!(a.enabled && a.briefings.morning.enabled && !a.briefings.evening.enabled);
    // No Mail and no calendar on Windows.
    let want: &[ProactiveSource] = if cfg!(windows) {
        &[ProactiveSource::Channels]
    } else {
        &[ProactiveSource::MailCalendar, ProactiveSource::Channels]
    };
    assert_eq!(a.sources, want);
    assert_eq!(a.heartbeat_minutes, 30);
    let o = template_settings(BotTemplate::OpsNight).unwrap();
    assert!(o.enabled);
    assert_eq!(o.heartbeat_minutes, 15);
    assert_eq!(o.sources, [ProactiveSource::FondationThreads]);
    assert!(!o.quiet_hours.enabled);
    assert!(a.quiet_hours.enabled);
    assert!(template_settings(BotTemplate::AppOperator).is_none());
    assert!(template_settings(BotTemplate::Empty).is_none());
}

// ── Heartbeat ────────────────────────────────────────────────────────────────

#[test]
fn heartbeat_is_written_when_due_and_not_before() {
    let (_d, t) = rig();
    enable(&t, 30);
    // First tick after turning on only starts the count.
    assert!(tick_bot(&t.rt, &bot(&t), now(&t)).is_empty());
    assert!(tick_bot(&t.rt, &bot(&t), now(&t)).is_empty());
    overdue(&t);
    let ids = tick_bot(&t.rt, &bot(&t), now(&t));
    assert_eq!(ids.len(), 1);
    let e = t.rt.store.get_inbox(&ids[0]).unwrap().unwrap();
    assert_eq!(e.source, InboxSource::Heartbeat);
    assert_eq!(e.coalesce_key.as_deref(), Some(HEARTBEAT_KEY));
    assert!(e.body.contains("exactly NOTHING"));
    assert!(e.body.contains("Ping me about invoices."));
    assert!(e.body.contains("Fondation threads"));
    // The count restarted: nothing more on the next tick.
    assert!(tick_bot(&t.rt, &bot(&t), now(&t)).is_empty());
}

#[test]
fn heartbeat_lists_due_loops() {
    let (_d, t) = rig();
    enable(&t, 30);
    overdue(&t);
    loops::add(
        &t.rt.paths,
        BOT,
        "Call the landlord",
        Some(now(&t) - 1000),
        None,
        now(&t),
    )
    .unwrap();
    let ids = tick_bot(&t.rt, &bot(&t), now(&t));
    let e = t.rt.store.get_inbox(&ids[0]).unwrap().unwrap();
    assert!(e.body.contains("Call the landlord"), "{}", e.body);
}

#[test]
fn heartbeat_skipped_when_off_or_in_quiet_hours() {
    let (_d, t) = rig();
    overdue(&t);
    let s = settings(&t.rt.store, BOT);
    assert_eq!(
        heartbeat_gate(&t.rt, &bot(&t), &s, &state(&t.rt.store, BOT), now(&t)),
        Err(Skip::Disabled)
    );
    let mut s = enable(&t, 30);
    // A quiet range around the current local time.
    let n = local(now(&t));
    let fmt = |d: NaiveDateTime| d.format("%H:%M").to_string();
    s.quiet_hours = q(
        &fmt(n - chrono::Duration::hours(1)),
        &fmt(n + chrono::Duration::hours(1)),
    );
    assert_eq!(
        heartbeat_gate(&t.rt, &bot(&t), &s, &state(&t.rt.store, BOT), now(&t)),
        Err(Skip::QuietHours)
    );
}

#[test]
fn heartbeat_skipped_while_paused_or_blocked() {
    let (_d, t) = rig();
    let s = enable(&t, 30);
    overdue(&t);
    let st = state(&t.rt.store, BOT);
    for status in [BotStatus::Paused, BotStatus::Blocked, BotStatus::Stopped] {
        t.rt.store.set_status(BOT, status, None, 2).unwrap();
        assert_eq!(
            heartbeat_gate(&t.rt, &bot(&t), &s, &st, now(&t)),
            Err(Skip::Unavailable),
            "{status:?}"
        );
        assert!(tick_bot(&t.rt, &bot(&t), now(&t)).is_empty());
    }
    t.rt.store
        .set_status(BOT, BotStatus::Idle, None, 3)
        .unwrap();
    assert_eq!(heartbeat_gate(&t.rt, &bot(&t), &s, &st, now(&t)), Ok(()));
}

#[tokio::test]
async fn heartbeat_skipped_under_the_global_stop() {
    let (_d, t) = rig();
    let s = enable(&t, 30);
    overdue(&t);
    t.rt.supervisor.stop_all().await.unwrap();
    assert_eq!(
        heartbeat_gate(&t.rt, &bot(&t), &s, &state(&t.rt.store, BOT), now(&t)),
        Err(Skip::Stopped)
    );
    assert!(tick_bot(&t.rt, &bot(&t), now(&t)).is_empty());
}

#[tokio::test]
async fn heartbeat_skipped_while_a_turn_runs_or_work_waits() {
    let (_d, t) = rig();
    let s = enable(&t, 30);
    overdue(&t);
    let st = state(&t.rt.store, BOT);
    t.rt.store
        .push_inbox(
            NewInboxEntry {
                bot_id: BOT.into(),
                source: InboxSource::App,
                source_ref: None,
                coalesce_key: None,
                body: "real work".into(),
                origin: InboxOrigin::Local,
            },
            1,
        )
        .unwrap();
    assert_eq!(
        heartbeat_gate(&t.rt, &bot(&t), &s, &st, now(&t)),
        Err(Skip::Busy)
    );
    let e = t.rt.store.next_pending(BOT).unwrap().unwrap();
    t.rt.store.mark_running(&e.id, 2).unwrap();
    t.rt.store.finish_inbox(&e.id, InboxState::Done, 3).unwrap();
    assert_eq!(heartbeat_gate(&t.rt, &bot(&t), &s, &st, now(&t)), Ok(()));
    let turn =
        t.rt.supervisor
            .open_bench_turn(&bot(&t), std::time::Duration::from_secs(30))
            .unwrap();
    assert_eq!(
        heartbeat_gate(&t.rt, &bot(&t), &s, &st, now(&t)),
        Err(Skip::Busy)
    );
    assert!(tick_bot(&t.rt, &bot(&t), now(&t)).is_empty());
    turn.cancel.cancel();
}

#[test]
fn briefing_fires_once_inside_its_window() {
    let (_d, t) = rig();
    let mut s = enable(&t, 30);
    let n = local(now(&t));
    // A morning slot one minute ago (skip the run near midnight where that wraps).
    if n.time() < NaiveTime::from_hms_opt(0, 2, 0).unwrap() {
        return;
    }
    s.briefings.morning = BriefingSlot {
        enabled: true,
        time: (n - chrono::Duration::minutes(1))
            .format("%H:%M")
            .to_string(),
    };
    save_settings(&t.rt.store, BOT, &s, 1).unwrap();
    save_state(
        &t.rt.store,
        BOT,
        &ProactiveState {
            last_heartbeat_at: Some(now(&t)),
            ..ProactiveState::default()
        },
        1,
    );
    let ids = tick_bot(&t.rt, &bot(&t), now(&t));
    assert_eq!(ids.len(), 1);
    let e = t.rt.store.get_inbox(&ids[0]).unwrap().unwrap();
    assert_eq!(e.source, InboxSource::Briefing);
    assert_eq!(e.source_ref.as_deref(), Some("morning"));
    assert!(tick_bot(&t.rt, &bot(&t), now(&t)).is_empty());
}

// ── Turn end ─────────────────────────────────────────────────────────────────

fn finished(t: &TestRuntime, source: InboxSource, slot: Option<&str>) -> InboxEntry {
    let out =
        t.rt.store
            .push_inbox(
                NewInboxEntry {
                    bot_id: BOT.into(),
                    source,
                    source_ref: slot.map(str::to_string),
                    coalesce_key: None,
                    body: "check".into(),
                    origin: InboxOrigin::Local,
                },
                now(t),
            )
            .unwrap();
    let mut e = out.entry().clone();
    e.state = InboxState::Done;
    e.finished_at = Some(now(t));
    e
}

fn the_hook(t: &TestRuntime) -> Arc<ProactiveHook> {
    hook(
        t.rt.store.clone(),
        t.rt.paths.clone(),
        t.rt.channels.clone(),
    )
}

#[tokio::test]
async fn nothing_reply_is_journaled_quiet_and_never_sent() {
    let (_d, t) = rig();
    let h = the_hook(&t);
    let e = finished(&t, InboxSource::Heartbeat, None);
    let log = h
        .finish(
            &bot(&t),
            &e,
            &TurnOutcome::Done {
                report: "NOTHING".into(),
            },
        )
        .await;
    assert_eq!(log.outcome, LogOutcome::Quiet);
    assert_eq!(log.text, None);
    assert_eq!(t.rt.channels.replies_in_flight(), 0);
    let all = read_log(&t.rt.paths, BOT);
    assert_eq!(all.len(), 1);
    assert_eq!(all[0].kind, LogKind::Heartbeat);
    let feed = today::feed(&t.rt, &bot(&t), now(&t));
    assert_eq!(feed.quiet_checks.count, 1);
    assert!(
        feed.done
            .iter()
            .all(|d| d.kind != today::DoneKind::Proactive)
    );
}

#[tokio::test]
async fn other_reply_becomes_a_proactive_message() {
    let (_d, t) = rig();
    let h = the_hook(&t);
    let e = finished(&t, InboxSource::Heartbeat, None);
    let log = h
        .finish(
            &bot(&t),
            &e,
            &TurnOutcome::Done {
                report: "The iOS build finished: 2 flaky tests, nothing blocking.".into(),
            },
        )
        .await;
    assert_eq!(log.outcome, LogOutcome::Message);
    // No channel configured: the app only.
    assert_eq!(log.delivered_via, Delivery::App);
    let b = finished(&t, InboxSource::Briefing, Some("morning"));
    h.finish(
        &bot(&t),
        &b,
        &TurnOutcome::Done {
            report: "3 meetings today.".into(),
        },
    )
    .await;
    let f = h
        .finish(
            &bot(&t),
            &finished(&t, InboxSource::Heartbeat, None),
            &TurnOutcome::Interrupted,
        )
        .await;
    assert_eq!(f.outcome, LogOutcome::Failed);
    let feed = today::feed(&t.rt, &bot(&t), now(&t));
    let kinds: Vec<_> = feed.done.iter().map(|d| d.kind).collect();
    assert!(kinds.contains(&today::DoneKind::Proactive), "{kinds:?}");
    assert!(kinds.contains(&today::DoneKind::Briefing), "{kinds:?}");
    let briefing = feed
        .done
        .iter()
        .find(|d| d.kind == today::DoneKind::Briefing)
        .unwrap();
    assert_eq!(briefing.title, "Morning briefing");
    assert_eq!(feed.quiet_checks.count, 0);
}

#[test]
fn delivery_falls_back_to_the_app_without_a_channel() {
    let (_d, t) = rig();
    for d in [Delivery::App, Delivery::Imessage, Delivery::Telegram] {
        assert_eq!(delivery_target(&t.rt.channels, BOT, d), None);
    }
}

// ── Loops ────────────────────────────────────────────────────────────────────

#[test]
fn loop_lifecycle() {
    let (_d, t) = rig();
    let p = &t.rt.paths;
    let n = now(&t);
    let a = loops::add(p, BOT, "Follow up with the landlord", Some(n - 1), None, n).unwrap();
    let b = loops::add(p, BOT, "Renew passport", None, Some("mail".into()), n).unwrap();
    assert!(loops::add(p, BOT, "  ", None, None, n).is_err());
    assert_eq!(
        loops::due(p, BOT, n)
            .iter()
            .map(|l| &l.id)
            .collect::<Vec<_>>(),
        [&a.id]
    );

    let s = loops::act(p, BOT, &a.id, LoopAction::Snooze(n + 60_000), n)
        .unwrap()
        .unwrap();
    assert_eq!(s.status, LoopStatus::Snoozed);
    assert!(loops::due(p, BOT, n).is_empty());
    // The snooze ends: open again, and due.
    let later = n + 120_000;
    assert_eq!(loops::list(p, BOT, later)[0].status, LoopStatus::Open);
    assert_eq!(loops::due(p, BOT, later).len(), 1);
    assert_eq!(
        loops::act(p, BOT, &a.id, LoopAction::Snooze(n - 5), n),
        Err(LoopError::Invalid("snooze must end in the future".into()))
    );

    let d = loops::act(p, BOT, &a.id, LoopAction::Done, later)
        .unwrap()
        .unwrap();
    assert_eq!(d.status, LoopStatus::Done);
    assert_eq!(d.done_at, Some(later));
    let r = loops::act(p, BOT, &a.id, LoopAction::Reopen, later)
        .unwrap()
        .unwrap();
    assert_eq!(r.status, LoopStatus::Open);
    assert_eq!(
        loops::act(p, BOT, &b.id, LoopAction::Delete, later),
        Ok(None)
    );
    assert_eq!(
        loops::act(p, BOT, &b.id, LoopAction::Done, later),
        Err(LoopError::NotFound)
    );
    assert_eq!(loops::list(p, BOT, later).len(), 1);
    // Done loops are forgotten after 30 days.
    loops::act(p, BOT, &a.id, LoopAction::Done, later).unwrap();
    loops::add(p, BOT, "x", None, None, later + loops::DONE_KEEP_MS + 1).unwrap();
    assert_eq!(
        loops::list(p, BOT, later + loops::DONE_KEEP_MS + 1).len(),
        1
    );
}

#[test]
fn loop_times_parse() {
    assert_eq!(loops::parse_time(&json!(42)), Some(42));
    assert_eq!(
        loops::parse_time(&json!("2026-12-16T10:00:00Z")),
        Some(
            chrono::DateTime::parse_from_rfc3339("2026-12-16T10:00:00Z")
                .unwrap()
                .timestamp_millis()
        )
    );
    let local_t = NaiveDate::from_ymd_opt(2026, 12, 16)
        .unwrap()
        .and_time(t(14, 30));
    assert_eq!(
        loops::parse_time(&json!("2026-12-16 14:30")),
        Some(local_ms(local_t))
    );
    assert_eq!(
        loops::parse_time(&json!("2026-12-16T14:30")),
        Some(local_ms(local_t))
    );
    assert!(loops::parse_time(&json!("next week")).is_none());
    assert!(loops::default_snooze(0) > 0);
}

#[tokio::test]
async fn loop_routes_act_on_loops() {
    let (_d, t) = rig();
    let (st, _, b) = send(
        &t,
        Request::post(format!("/api/bots/{BOT}/loops"))
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(r#"{"title":"Pay the invoice"}"#))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CREATED);
    let id = json_body(&b)["id"].as_str().unwrap().to_string();
    let (st, _, b) = send(
        &t,
        Request::post(format!("/api/bots/{BOT}/loops/{id}/snooze"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(json_body(&b)["status"], "snoozed");
    let (st, _, b) = send(
        &t,
        Request::post(format!("/api/bots/{BOT}/loops/{id}/done"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert_eq!(json_body(&b)["status"], "done");
    let (st, _, _) = send(
        &t,
        Request::post(format!("/api/bots/{BOT}/loops/{id}/explode"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::NOT_FOUND);
    let (st, _, b) = send(
        &t,
        Request::post(format!("/api/bots/{BOT}/loops/loop_nope/done"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::NOT_FOUND);
    assert_eq!(json_body(&b)["code"], "not_found");
    let (st, _, _) = send(
        &t,
        Request::post(format!("/api/bots/{BOT}/loops/{id}/delete"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::NO_CONTENT);
    let (_, _, b) = send(
        &t,
        Request::get(format!("/api/bots/{BOT}/loops"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(json_body(&b)["loops"], json!([]));
}

// ── Memory suggestions and USER.md ───────────────────────────────────────────

#[tokio::test]
async fn memory_accept_writes_memory_md_with_if_match() {
    let (_d, t) = rig();
    t.rt.paths.ensure(BOT).unwrap();
    std::fs::write(t.rt.paths.memory(BOT), "# Memory\nlikes tea").unwrap();
    let s1 = suggestions::suggest(
        &t.rt.paths,
        BOT,
        "Prefers meetings after 10:00",
        "declined 3 invites",
        1,
    )
    .unwrap();
    let s2 = suggestions::suggest(&t.rt.paths, BOT, "Lives in Paris", "", 1).unwrap();
    // Same text again: the same suggestion.
    let again =
        suggestions::suggest(&t.rt.paths, BOT, "prefers  meetings after 10:00", "", 2).unwrap();
    assert_eq!(again.id, s1.id);

    let stale = crate::api::memory_etag(b"something else");
    let (st, _, b) = send(
        &t,
        Request::post(format!(
            "/api/bots/{BOT}/memory/suggestions/{}/accept",
            s1.id
        ))
        .header(header::IF_MATCH, stale)
        .body(Body::empty())
        .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CONFLICT);
    assert_eq!(json_body(&b)["code"], "conflict");
    assert_eq!(
        std::fs::read_to_string(t.rt.paths.memory(BOT)).unwrap(),
        "# Memory\nlikes tea"
    );

    let good = crate::api::memory_etag(b"# Memory\nlikes tea");
    let (st, h, b) = send(
        &t,
        Request::post(format!(
            "/api/bots/{BOT}/memory/suggestions/{}/accept",
            s1.id
        ))
        .header(header::IF_MATCH, good)
        .body(Body::empty())
        .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK, "{}", String::from_utf8_lossy(&b));
    let written = std::fs::read_to_string(t.rt.paths.memory(BOT)).unwrap();
    assert_eq!(
        written,
        "# Memory\nlikes tea\n- Prefers meetings after 10:00\n"
    );
    let etag = crate::api::memory_etag(written.as_bytes());
    assert_eq!(h.get(header::ETAG).unwrap().to_str().unwrap(), etag);
    assert_eq!(json_body(&b)["etag"], etag);
    assert_eq!(
        suggestions::get(&t.rt.paths, BOT, &s1.id).unwrap().status,
        SuggestionStatus::Accepted
    );
    // Answered already: 409.
    let (st, _, _) = send(
        &t,
        Request::post(format!(
            "/api/bots/{BOT}/memory/suggestions/{}/accept",
            s1.id
        ))
        .body(Body::empty())
        .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CONFLICT);

    let (st, _, _) = send(
        &t,
        Request::post(format!(
            "/api/bots/{BOT}/memory/suggestions/{}/dismiss",
            s2.id
        ))
        .body(Body::empty())
        .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::NO_CONTENT);
    assert!(suggestions::pending(&t.rt.paths, BOT).is_empty());
    let (st, _, _) = send(
        &t,
        Request::post(format!(
            "/api/bots/{BOT}/memory/suggestions/sug_nope/dismiss"
        ))
        .body(Body::empty())
        .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn user_md_round_trips_with_etag_and_reaches_turn_notes() {
    let (_d, t) = rig();
    let (st, h, b) = send(
        &t,
        Request::get(format!("/api/bots/{BOT}/memory/user"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    assert!(b.is_empty());
    let etag = h.get(header::ETAG).unwrap().to_str().unwrap().to_string();
    let (st, _, _) = send(
        &t,
        Request::put(format!("/api/bots/{BOT}/memory/user"))
            .header(header::IF_MATCH, etag.clone())
            .body(Body::from("Alex drinks tea."))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::NO_CONTENT);
    let (st, _, _) = send(
        &t,
        Request::put(format!("/api/bots/{BOT}/memory/user"))
            .header(header::IF_MATCH, etag)
            .body(Body::from("stale"))
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::CONFLICT);
    let note = user_note(&t.rt.paths, BOT);
    assert!(note.contains("USER.md"));
    assert!(note.ends_with("Alex drinks tea."));
}

// ── MCP tools ────────────────────────────────────────────────────────────────

fn rpc_call(name: &str, args: Value) -> Value {
    json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":name,"arguments":args}})
}

fn text_of(v: &Value) -> String {
    v["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or_default()
        .to_string()
}

#[tokio::test]
async fn mcp_tools_manage_loops_and_suggestions() {
    let (_d, t) = rig();
    let list = crate::computer::mcp::rpc(
        &t.rt,
        THREAD,
        json!({"jsonrpc":"2.0","id":1,"method":"tools/list"}),
    )
    .await
    .unwrap();
    let names: Vec<&str> = list["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap())
        .collect();
    for n in tools::TOOL_NAMES {
        assert!(names.contains(&n), "{n}");
    }
    let out = crate::computer::mcp::rpc(
        &t.rt,
        THREAD,
        rpc_call(
            "loop_add",
            json!({"title": "Reply to Marc", "due": "2026-12-17 09:00"}),
        ),
    )
    .await
    .unwrap();
    assert_eq!(out["result"]["isError"], false, "{out}");
    let added: Value = serde_json::from_str(&text_of(&out)).unwrap();
    let id = added["id"].as_str().unwrap().to_string();
    let out = crate::computer::mcp::rpc(&t.rt, THREAD, rpc_call("loop_list", json!({})))
        .await
        .unwrap();
    assert!(text_of(&out).contains("Reply to Marc"));
    let out = crate::computer::mcp::rpc(
        &t.rt,
        THREAD,
        rpc_call("loop_snooze", json!({"id": id, "minutes": 30})),
    )
    .await
    .unwrap();
    assert!(text_of(&out).contains("snoozed"));
    let out = crate::computer::mcp::rpc(&t.rt, THREAD, rpc_call("loop_done", json!({"id": id})))
        .await
        .unwrap();
    assert!(text_of(&out).contains("\"done\""));
    let out = crate::computer::mcp::rpc(
        &t.rt,
        THREAD,
        rpc_call("loop_done", json!({"id": "loop_x"})),
    )
    .await
    .unwrap();
    assert_eq!(out["result"]["isError"], true);
    let out = crate::computer::mcp::rpc(
        &t.rt,
        THREAD,
        rpc_call(
            "memory_suggest",
            json!({"text": "Hates calls before 9", "reason": "said so"}),
        ),
    )
    .await
    .unwrap();
    assert_eq!(out["result"]["isError"], false, "{out}");
    assert_eq!(suggestions::pending(&t.rt.paths, BOT).len(), 1);
    // No active turn is needed, and nothing reached the helper.
    assert_eq!(t.helper.call_count(), 0);
}

// ── Today feed ───────────────────────────────────────────────────────────────

#[tokio::test]
async fn today_feed_groups_needs_done_and_upcoming() {
    let (_d, t) = rig();
    enable(&t, 30);
    tick_bot(&t.rt, &bot(&t), now(&t));
    let n = now(&t);
    loops::add(&t.rt.paths, BOT, "Due today", Some(n - 1000), None, n).unwrap();
    loops::add(&t.rt.paths, BOT, "Someday", None, None, n).unwrap();
    suggestions::suggest(&t.rt.paths, BOT, "Fact", "why", n).unwrap();
    let _pending = t.rt.approvals.register(BOT, THREAD, "botreq_1");
    t.rt.approvals
        .describe("botreq_1", "click on this Mac", "Mail", n);

    let (st, _, b) = send(
        &t,
        Request::get(format!("/api/bots/{BOT}/today"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(st, StatusCode::OK);
    let v = json_body(&b);
    let kinds: Vec<&str> = v["needsYou"]
        .as_array()
        .unwrap()
        .iter()
        .map(|x| x["kind"].as_str().unwrap())
        .collect();
    assert_eq!(kinds, ["approval", "memory", "loop"]);
    assert_eq!(v["needsYou"][0]["requestId"], "botreq_1");
    assert_eq!(v["needsYou"][0]["threadId"], THREAD);
    assert_eq!(v["proactive"]["enabled"], true);
    assert!(v["upcoming"]["nextCheckAt"].as_i64().unwrap() >= n);
    assert_eq!(v["upcoming"]["loops"][0]["title"], "Someday");
    assert!(v["upcoming"]["quietHours"].is_null());
    assert_eq!(v["quietChecks"]["count"], 0);
}

/// The feed counts the turns of each of the seven days before today, oldest first: a turn
/// from yesterday lands last, one from three days ago fourth, today's turns and older ones
/// stay out.
#[tokio::test]
async fn today_feed_history_counts_the_last_seven_days() {
    let (_d, t) = rig();
    let n = now(&t);
    let today = super::start_of_local_day(n);
    let yesterday = super::start_of_local_day(today - 1);
    let three_ago = super::start_of_local_day(super::start_of_local_day(yesterday - 1) - 1);
    let rows = [
        ("h1", yesterday + 3_600_000),
        ("h2", yesterday + 7_200_000),
        ("h3", three_ago + 60_000),
        ("h4", today + 60_000),
        ("h5", three_ago - 30 * 86_400_000),
    ];
    t.rt.store
        .fondation()
        .with_bot_tables(|tx| {
            for (id, at) in rows {
                tx.execute(
                    "INSERT INTO bot_inbox(id, bot_id, source, body, state, created_at, finished_at) \
                     VALUES(?1, ?2, 'app', 'x', 'done', ?3, ?3)",
                    rusqlite::params![id, BOT, at],
                )?;
            }
            Ok(())
        })
        .unwrap();
    let feed = today::feed(&t.rt, &bot(&t), n);
    assert_eq!(feed.history, vec![0, 0, 0, 0, 1, 0, 2]);
}
