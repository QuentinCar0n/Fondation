//! The cases of `AutomationsTests` and `ScheduleDestinationTests`, then cases of the store.

use serde_json::{Value, json};

use super::format::moved;
use super::*;
use crate::logic::clock::{LocalClock, utc};
use crate::logic::plan::CallPlan;
use crate::request::RequestMethod::{self, *};

const DETAIL: &str = r##"{"automation":{"active_run_id":null,"created_at":1797469200000,"enabled":true,"glyph":"🌙","id":"aut_01","last_run":{"automation_id":"aut_01","digest_seen":false,"ended_at":1797469260000,"id":"arun_01","manual":true,"spent_usd":0.3,"started_at":1797469200000,"status":"done","stop_reason":"queue_empty"},"name":"Nightly issue fixer","needs_review":1,"next_run_at":1797472800000,"queued":1,"running":false,"scope":{"kind":"projects","project_ids":["beta"]},"settings":{"budget_usd":4.0,"draft_pr":true,"issue_timeout_minutes":90,"label":"fondation:auto","max_tries":2,"model":null,"provider":null},"template":"nightly_issue_fixer","tint":["#1e3a8a","#7c3aed"],"trigger":{"endTime":"06:00","timeOfDay":"02:00","weekdays":[0,1,2,3,4,5,6]},"unseen_digest":{"automation_id":"aut_01","automation_name":"Nightly issue fixer","blocked":0,"failed":0,"fixed":1,"run_id":"arun_01","skipped":0,"spent_usd":0.3,"stop_reason":"queue_empty"},"updated_at":1797469200000,"window_open":false},
 "last_run":null,"last_run_items":[],
 "projects":[{"id":"alpha","name":"alpha","repo":"owner/alpha"},{"id":"beta","name":"beta","repo":null}],
 "queue":[{"added_at":1797469200000,"attempts":0,"automation_id":"aut_01","number":4,"position":1,"project_id":"beta","project_name":"beta","state":"queued","title":"Issue 4 in beta","url":"https://github.com/owner/beta/issues/4"}],
 "review":[{"id":"aitem_1","run_id":"arun_01","automation_id":"aut_01","project_id":"beta","project_name":"beta","number":212,"title":"Usage ring shows 0%","url":"u","status":"fixed","tries":1,"started_at":1,"ended_at":2,"duration_ms":1080000,"cost_usd":1.25,"cost_source":"provider","branch":"auto/212-usage-ring","pr_url":"https://github.com/owner/beta/pull/231","report_path":"/x/beta-212.pdf","thread_id":"thr_1","summary":{"status":"fixed","cause":"c","changes":[],"tests":{"command":"swift test","passed":312,"failed":0,"total":312,"notes":""},"risk":"low","risk_notes":"","flow":[],"blocked_reason":"","preview_url":"","pr_title":"t","extra_field":1},"log":"Try 1 of 2.\n","reviewed":false}],
 "stats":{"avg_minutes":18.0,"cost_last_night":0.3,"fixed_this_week":1,"success_rate":0.75},
 "stopped":false}"##;

fn detail_value() -> Value {
    serde_json::from_str(DETAIL).unwrap()
}

/// A book with the automation, its detail and `queue` issues.
fn book(queue: i64) -> std::sync::Arc<AutomationBook> {
    let mut d = detail_value();
    let first = d["queue"][0].clone();
    let rows = (1..=queue).map(|n| {
        let mut q = first.clone();
        q["number"] = json!(n);
        q
    });
    d["queue"] = rows.collect();
    let b = AutomationBook::new();
    let list = json!({ "automations": [d["automation"]] });
    assert!(b.read_all(0, 200, list.to_string()));
    assert!(b.read_detail(0, "aut_01".into(), 200, d.to_string()));
    b
}

fn queue(b: &AutomationBook) -> Vec<String> {
    let d = b.detail("aut_01".into()).unwrap();
    d.queue.into_iter().map(|q| q.key).collect()
}

fn line(p: &CallPlan) -> (RequestMethod, &str) {
    (p.method, p.path.as_str())
}

fn body(p: &CallPlan) -> Value {
    serde_json::from_str(p.body.as_deref().unwrap_or("null")).unwrap()
}

#[test]
fn a_detail_is_read_with_its_texts() {
    let d = AutomationDetail::read(DETAIL).unwrap();
    let a = &d.automation;
    let beta = AutomationScope::Projects {
        project_ids: vec!["beta".into()],
    };
    assert_eq!((&a.scope, a.scope_line.as_str()), (&beta, "1 project"));
    assert_eq!(
        (a.trigger.time_of_day.as_str(), a.settings.budget_usd),
        ("02:00", 4.0)
    );
    let digest = a.unseen_digest.as_ref().unwrap();
    assert_eq!(digest.title, "Nightly issue fixer: night finished");
    assert_eq!(digest.body, "1 fixed · 0 failed · 0 blocked · $0.30");
    assert_eq!(a.last_run.as_ref().unwrap().stop_label, "Queue empty");
    assert_eq!((d.queue[0].key.as_str(), d.projects.len()), ("beta:4", 2));
    let item = &d.review[0];
    assert!(item.outcome == AutomationItemStatus::Fixed && item.has_pdf && item.has_report);
    assert_eq!(item.review_line, "Fixed · tests 312/312 · 1 try · $1.25");
    assert_eq!(d.stats.success_rate, Some(0.75));
}

#[test]
fn a_review_line_says_why_it_stopped() {
    let review = |change: Value| {
        let mut item = detail_value()["review"][0].clone();
        item.as_object_mut()
            .unwrap()
            .extend(change.as_object().unwrap().clone());
        let items = json!({ "items": [item] });
        automation_run_items(items.to_string())
            .remove(0)
            .review_line
    };
    assert_eq!(
        review(json!({ "summary": null, "tries": 2 })),
        "Fixed · 2 tries · $1.25"
    );
    assert_eq!(
        review(json!({ "status": "blocked" })),
        "Blocked · needs you"
    );
    let why = json!({ "status": "blocked", "summary": { "blocked_reason": "needs a token" } });
    assert_eq!(review(why), "Blocked · needs a token");
    let failed = json!({ "status": "failed", "tries": 2, "log": "Try 1\nBuild failed\n\n" });
    assert_eq!(review(failed), "Gave up after 2 tries · Build failed");
    let silent = json!({ "status": "failed", "log": "" });
    assert_eq!(review(silent), "Gave up after 1 try · gave up");
    assert_eq!(review(json!({ "status": "skipped" })), "Skipped");
    assert!(automation_run_items("x".into()).is_empty());
}

#[test]
fn why_a_night_stopped() {
    let label = |reason: Value, status: &str| {
        let mut d = detail_value();
        d["last_run"] = d["automation"]["last_run"].clone();
        d["last_run"]["stop_reason"] = reason;
        d["last_run"]["status"] = json!(status);
        AutomationDetail::read(&d.to_string())
            .unwrap()
            .last_run
            .unwrap()
            .stop_label
    };
    assert_eq!(
        label(json!("interrupted"), "done"),
        "Interrupted by a restart"
    );
    assert_eq!(label(json!("disk_nearly_full"), "done"), "Disk Nearly Full");
    assert_eq!(label(json!(null), "running"), "Running");
    assert_eq!(label(json!(null), "done"), "\u{2014}");
}

#[test]
fn a_scope_is_lenient() {
    let read = |v: Value| serde_json::from_value::<AutomationScope>(v).unwrap();
    let none = AutomationScope::Projects {
        project_ids: vec![],
    };
    assert_eq!(read(json!({})), AutomationScope::All);
    assert_eq!(read(json!({ "kind": "later" })), AutomationScope::All);
    assert_eq!(read(json!({ "kind": "projects" })), none);
    assert_eq!(
        none.json(),
        json!({ "kind": "projects", "project_ids": [] })
    );
}

#[test]
fn the_pill_of_the_night() {
    let base = AutomationDetail::read(DETAIL).unwrap().automation;
    // 15:00 in Paris; the next window opens at 01:00.
    let clock = LocalClock {
        utc_offset_min: 60,
        hour24: false,
        ..utc(2026, 12, 16, 14, 0)
    };
    let night = utc(2026, 12, 17, 0, 0).now_ms;
    let pill = |f: fn(&mut Automation), next: Option<i64>| {
        let mut a = Automation {
            queued: 3,
            next_run_at: next,
            ..base.clone()
        };
        f(&mut a);
        automation_night_pill(a, clock)
    };
    assert_eq!(pill(|_| (), Some(night)), "Tonight 01:00 · 3 queued");
    assert_eq!(
        pill(|_| (), Some(night + 2 * 86_400_000)),
        "Sat 01:00 · 3 queued"
    );
    assert_eq!(
        pill(|a| a.window_open = true, Some(night)),
        "Window open · 3 queued"
    );
    assert_eq!(pill(|a| a.running = true, None), "Running now · 3 queued");
    assert_eq!(pill(|a| a.enabled = false, Some(night)), "Off · 3 queued");
    assert_eq!(pill(|_| (), None), "3 queued");
}

#[test]
fn rows_move_as_they_are_dropped() {
    let keys = ["a", "b", "c", "d"].map(String::from);
    let order = |from: &[u32], to| moved(&keys, from, to).concat();
    assert_eq!(order(&[3], 0), "dabc");
    assert_eq!(order(&[0], 4), "bcda");
    assert_eq!(order(&[0, 1], 3), "cabd");
    assert_eq!(order(&[1], 99), "acdb");
}

#[test]
fn numbers() {
    assert_eq!(automation_cost_text(Some(3.4)), "$3.40");
    assert_eq!(automation_percent_text(Some(0.754)), "75%");
    let minutes = |m| automation_minutes_text(Some(m));
    assert_eq!(
        [0.4, 22.4, 125.0].map(minutes),
        ["<1 min", "22 min", "2 h 05"]
    );
    assert_eq!(automation_minutes_text(None), "\u{2014}");
    assert_eq!(automation_duration_text(Some(1_080_000)), "18 min");
}

#[test]
fn errors_carry_the_text_of_the_machine() {
    let text = |status, body: &str| automation_error_text(status, body.into());
    let night = "A night is already running for this automation.";
    assert_eq!(text(409, night).as_deref(), Some(night));
    assert_eq!(text(0, "").as_deref(), Some("The daemon is not reachable."));
    assert_eq!(text(500, " \n").as_deref(), Some("Request failed (500)."));
    assert_eq!(text(204, ""), None);
}

#[test]
fn the_book_follows_one_machine() {
    let b = book(1);
    let v = b.view();
    assert!(v.available && !v.stopped && v.needs_review == 1);
    // A failure keeps what is on screen; a 404 on the list means no automations there.
    assert!(!b.read_all(0, 500, String::new()));
    assert!(!b.read_detail(0, "aut_01".into(), 500, String::new()));
    assert!(b.detail("aut_01".into()).is_some());
    assert!(!b.read_all(0, 404, String::new()));
    assert!(!b.view().available && b.view().automations.is_empty());
    b.read_detail(0, "aut_01".into(), 404, String::new());
    assert!(b.detail("aut_01".into()).is_none());
    b.reset();
    assert!(
        !b.read_all(0, 200, r#"{"automations":[]}"#.into()),
        "the machine that was left"
    );
    assert!(b.read_all(b.epoch(), 200, r#"{"automations":[]}"#.into()));
}

#[test]
fn runs_and_reports() {
    let b = book(1);
    let d = detail_value();
    let row =
        json!({ "run": d["automation"]["last_run"], "digest": d["automation"]["unseen_digest"] });
    assert!(b.read_runs(
        0,
        "aut_01".into(),
        200,
        json!({ "runs": [row] }).to_string()
    ));
    assert_eq!(b.runs("aut_01".into())[0].run.stop_label, "Queue empty");
    let mut plain = d["review"][0].clone();
    plain["report_path"] = json!(null);
    let items = json!([d["review"][0], plain]);
    assert!(b.read_reports(0, "aut_01".into(), 200, items.to_string()));
    let reports = b.reports("aut_01".into());
    assert_eq!(reports.len(), 1);
    let r = automation_report("aut_01".into(), reports[0].clone());
    assert_eq!(r.path, "/api/automations/aut_01/items/aitem_1/report.pdf");
    assert_eq!(r.file_name, "fix-report-beta-212.pdf");
}

#[test]
fn the_queue_changes_on_screen_first() {
    let b = book(3);
    let id = || "aut_01".to_string();
    let p = b.reorder(id(), vec![2], 0).unwrap();
    assert_eq!(queue(&b), ["beta:3", "beta:1", "beta:2"]);
    assert_eq!(line(&p), (Post, "/api/automations/aut_01/queue/reorder"));
    assert_eq!(body(&p), json!({ "order": ["beta:3", "beta:1", "beta:2"] }));
    let p = b.move_to_front(id(), "beta:2".into()).unwrap();
    assert_eq!(body(&p), json!({ "order": ["beta:2", "beta:3", "beta:1"] }));
    let p = b.remove_from_queue(id(), "beta:3".into());
    assert!(
        p.path.starts_with("/api/automations/aut_01/queue/beta") && p.path.ends_with("3/remove")
    );
    assert_eq!(queue(&b), ["beta:2", "beta:1"]);
    b.dismiss_review(id(), "aitem_1".into());
    assert!(b.detail(id()).unwrap().review.is_empty());
    assert!(b.reorder("other".into(), vec![0], 1).is_none());
}

#[test]
fn an_automation_is_added_and_removed_at_once() {
    let b = book(0);
    let mut new = detail_value()["automation"].clone();
    new["id"] = json!("aut_02");
    assert_eq!(
        b.created(0, 200, new.to_string()).unwrap().scope_line,
        "1 project"
    );
    assert!(b.created(0, 409, "no".into()).is_none());
    assert_eq!(b.view().automations.len(), 2);
    assert_eq!(
        b.removed(0, "aut_02".into(), 409, "no".into()).as_deref(),
        Some("no")
    );
    assert_eq!(b.removed(0, "aut_02".into(), 404, String::new()), None);
    assert_eq!(b.view().automations.len(), 1);
}

#[test]
fn a_change_sends_only_what_it_holds() {
    let update = |change| {
        automation_plan(AutomationCall::Update {
            id: "a".into(),
            change,
        })
    };
    let on = AutomationChange {
        enabled: Some(true),
        ..Default::default()
    };
    let p = update(on);
    assert_eq!(
        (line(&p), body(&p)),
        ((Patch, "/api/automations/a"), json!({ "enabled": true }))
    );
    let all = AutomationChange {
        name: Some("N".into()),
        enabled: None,
        scope: Some(AutomationScope::Projects {
            project_ids: vec!["b".into(), "a".into()],
        }),
        time_of_day: Some("01:30".into()),
        end_time: Some("05:00".into()),
        weekdays: Some(vec![6, 0]),
        label: Some("auto".into()),
        budget_usd: Some(5.5),
        max_tries: Some(1),
        draft_pr: Some(false),
        provider: Some(String::new()),
    };
    assert_eq!(
        body(&update(all)),
        json!({ "name": "N", "scope": { "kind": "projects", "project_ids": ["a", "b"] },
            "trigger": { "timeOfDay": "01:30", "endTime": "05:00", "weekdays": [0, 6] },
            "settings": { "label": "auto", "budget_usd": 5.5, "max_tries": 1, "draft_pr": false, "provider": null } })
    );
    let change = AutomationChange {
        name: Some(String::new()),
        ..Default::default()
    };
    let p = automation_plan(AutomationCall::Create {
        template: "blank".into(),
        change,
    });
    assert_eq!(line(&p), (Post, "/api/automations"));
    assert_eq!(
        body(&p),
        json!({ "template": "blank", "scope": { "kind": "all" } })
    );
    let run = |limit| {
        body(&automation_plan(AutomationCall::RunNow {
            id: "a".into(),
            limit,
        }))
    };
    assert_eq!(run(None), json!({ "ignore_window": true }));
    assert_eq!(run(Some(1)), json!({ "ignore_window": true, "limit": 1 }));
    let seen = AutomationCall::MarkSeen {
        id: "a".into(),
        run_id: "r".into(),
    };
    let p = automation_plan(seen);
    assert_eq!(
        (line(&p), p.timeout_ms),
        ((Post, "/api/automations/a/runs/r/seen"), 20_000)
    );
}

#[test]
fn a_scheduled_task_may_go_to_a_bot() {
    let to = |s: &str| schedule_bot(s.into());
    assert_eq!(
        to(r#"{"destination":{"kind":"bot","botId":"bot_1"}}"#).as_deref(),
        Some("bot_1")
    );
    assert_eq!(
        to(r#"{"destination":{"kind":"thread","botId":"bot_1"}}"#),
        None
    );
    assert_eq!((to("{}"), to("")), (None, None));
    let set = schedule_options_with_bot(r#"{"model":"m"}"#.into(), Some("bot_2".into()));
    let want = json!({ "model": "m", "destination": { "kind": "bot", "botId": "bot_2" } });
    assert_eq!(serde_json::from_str::<Value>(&set).unwrap(), want);
    assert_eq!(schedule_options_with_bot(set, None), r#"{"model":"m"}"#);
}

#[test]
fn the_page_names_projects_and_nights() {
    let b = book(1);
    let mut d = b.detail("aut_01".into()).unwrap();
    assert_eq!(automation_projects_text(d.clone()), "beta");
    d.projects.push(AutomationProject {
        id: "gamma".into(),
        name: "gamma".into(),
        repo: None,
    });
    let text = |ids: &[&str]| {
        let mut d = d.clone();
        d.automation.scope = AutomationScope::Projects {
            project_ids: ids.iter().map(|i| i.to_string()).collect(),
        };
        automation_projects_text(d)
    };
    assert_eq!(text(&["alpha", "beta", "gamma"]), "alpha +2");
    assert_eq!(text(&["alpha", "beta"]), "alpha, beta");
    assert_eq!(text(&["gone"]), "1 project");
    let mut run = d.automation.last_run.unwrap();
    run.started_at = utc(2026, 12, 24, 1, 5).now_ms;
    let clock = LocalClock {
        hour24: false,
        ..utc(2026, 12, 24, 9, 0)
    };
    assert_eq!(
        automation_night_text(run, clock),
        "Thu 24 Dec · 01:05 · Run now"
    );
}

#[test]
fn a_night_is_announced_once() {
    let state = crate::logic::state::DeviceState::in_memory();
    let list = book(1).view().automations;
    let first = automation_digests_to_announce(&state, list.clone()).unwrap();
    assert_eq!(first[0].title, "Nightly issue fixer: night finished");
    let again = automation_digests_to_announce(&state, list).unwrap();
    assert!(again.is_empty());
    assert!(automation_usual_templates()[0].available);
}
