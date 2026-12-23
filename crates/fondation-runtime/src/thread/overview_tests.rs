use super::*;
use fondation_orchestrator::DELEGATE_ORIGIN;
use fondation_protocol::{Project, TurnItem};
use serde_json::{Value, json};

const SECRET: &str = "sk-do-not-show";

fn item(id: &str, thread: &str, run: &str, at: i64, kind: Value) -> TurnItem {
    serde_json::from_value(json!({
        "id": id, "thread_id": thread, "run_id": run, "ordinal": 5,
        "created_at_ms": at, "updated_at_ms": at, "kind": kind,
    }))
    .unwrap()
}

/// A thread of project `p1`, changed last at `at`.
fn add(state: &mut OrchestratorState, id: &str, run_state: Value, at: i64) {
    let t: ThreadSummary = serde_json::from_value(json!({
        "id": id, "project_id": "p1", "parent_thread_id": null, "link_origin": null,
        "title": format!("Chat {id}"), "branch": null, "worktree_path": format!("/work/{SECRET}"),
        "provider_instance_id": "replay", "model_id": "m1",
        "provider_session_id": SECRET, "runtime_mode": "auto", "interaction_mode": "default",
        "run_state": run_state, "settled_at_ms": null, "snoozed_until_ms": null,
        "last_seq": 1, "pending_approvals": 0, "diff_added": 0, "diff_removed": 0,
        "updated_at_ms": at,
    }))
    .unwrap();
    state.threads.insert(id.into(), t);
}

/// `id` waits since `since` on a request of kind `pending` (`approval`, `user_input`, ...).
fn add_waiting(state: &mut OrchestratorState, id: &str, pending: &str, since: i64) {
    let run = format!("run_{id}");
    add(
        state,
        id,
        json!({ "kind": "awaiting_input", "run_id": run, "request_id": format!("req_{id}"),
                "started_at_ms": 5, "queued_steers": [] }),
        since,
    );
    let t = state.threads.get_mut(id).unwrap();
    t.pending_request_kind = Some(pending.into());
    t.pending_approvals = 1;
    let kind = json!({ "type": "approval_request", "request_id": format!("req_{id}"),
        "title": SECRET, "command": SECRET, "decision": null });
    let i = item(&format!("itm_{id}"), id, &run, since, kind);
    state.open_requests.insert(i.id.clone(), i);
}

fn running(id: &str, started: i64) -> Value {
    json!({ "kind": "running", "run_id": format!("run_{id}"), "started_at_ms": started,
            "pending_steers": [] })
}

fn failed(id: &str) -> Value {
    json!({ "kind": "failed", "run_id": format!("run_{id}"), "code": "provider_exited",
            "message": SECRET, "pre_turn_checkpoint_id": null })
}

fn state() -> OrchestratorState {
    let mut s = OrchestratorState::default();
    let p: Project = serde_json::from_value(json!({
        "id": "p1", "name": "Website", "monogram": "WE", "root_path": format!("/home/{SECRET}"),
        "default_branch": null, "default_runtime_mode": "auto",
        "default_provider_instance_id": "replay", "default_model_id": null, "updated_at_ms": 1,
    }))
    .unwrap();
    s.projects.insert(p.id.clone(), p);
    s
}

fn ids(o: &Overview) -> Vec<&str> {
    o.threads.iter().map(|t| t.thread_id.as_str()).collect()
}

fn one(s: &OrchestratorState, id: &str) -> ThreadOverview {
    let o = build(s, MAX_LIMIT);
    o.threads.into_iter().find(|t| t.thread_id == id).unwrap()
}

#[test]
fn chats_that_need_the_user_come_first() {
    let mut s = state();
    add(&mut s, "idle", json!({ "kind": "idle" }), 900);
    add(&mut s, "run_old", running("run_old", 10), 100);
    add(&mut s, "run_new", running("run_new", 10), 200);
    add(
        &mut s,
        "paused",
        json!({ "kind": "paused_usage_limit", "run_id": "r", "reset_at_ms": 9, "auto_resume": true,
                "snoozed": false, "delivered_steers": [] }),
        300,
    );
    add(&mut s, "failed", failed("failed"), 50);
    add_waiting(&mut s, "ask_new", "user_input", 80);
    add_waiting(&mut s, "ask_old", "approval", 40);
    let o = build(&s, MAX_LIMIT);
    assert_eq!(
        ids(&o),
        [
            "ask_old", "ask_new", "failed", "paused", "run_new", "run_old", "idle"
        ]
    );
    assert_eq!(
        o.counts,
        OverviewCounts {
            total: 7,
            needs_attention: 4,
            waiting: 2,
            working: 2
        }
    );
    let flags: Vec<bool> = o.threads.iter().map(|t| t.needs_attention).collect();
    assert_eq!(flags, [true, true, true, true, false, false, false]);

    // The limit cuts the list from its end; the counts still cover every thread.
    let cut = build(&s, 2);
    assert_eq!(ids(&cut), ["ask_old", "ask_new"]);
    assert_eq!(cut.counts, o.counts);
    assert_eq!(build(&s, 0).threads.len(), 1, "at least one");
}

#[test]
fn settled_and_archived_threads_are_left_out() {
    let mut s = state();
    for id in ["live", "settled", "archived"] {
        add(&mut s, id, json!({ "kind": "idle" }), 1);
    }
    s.threads.get_mut("settled").unwrap().settled_at_ms = Some(1);
    s.threads.get_mut("archived").unwrap().archived_at_ms = Some(1);
    let o = build(&s, MAX_LIMIT);
    assert_eq!(ids(&o), ["live"]);
    assert_eq!(o.counts.total, 1);
    assert!(
        build(&OrchestratorState::default(), 10).threads.is_empty(),
        "no thread at all"
    );
}

#[test]
fn an_entry_says_what_the_thread_waits_for_and_since_when() {
    let mut s = state();
    add_waiting(&mut s, "q", "user_input", 40);
    add_waiting(&mut s, "a", "approval", 41);
    add_waiting(&mut s, "k", "secret", 42);
    // A card left open by an older run does not age the wait.
    let old = item(
        "itm_old",
        "q",
        "run_before",
        1,
        json!({ "type": "approval_request", "request_id": "old", "title": "x", "command": null,
                "decision": null }),
    );
    s.open_requests.insert(old.id.clone(), old);

    let q = one(&s, "q");
    assert_eq!(q.waiting_for, WaitingFor::Question);
    assert_eq!(q.waiting_since_ms, Some(40));
    assert_eq!(q.started_at_ms, Some(5));
    assert_eq!(q.attention, Some(Attention::Request));
    assert_eq!(q.project_name.as_deref(), Some("Website"));
    assert_eq!(one(&s, "a").waiting_for, WaitingFor::Approval);
    let k = one(&s, "k");
    assert_eq!(k.waiting_for, WaitingFor::Approval);
    assert_eq!(k.pending_request_kind.as_deref(), Some("secret"));

    // The last request kind of a thread that waits no more is not shown.
    s.threads.get_mut("a").unwrap().run_state =
        serde_json::from_value(json!({ "kind": "completed", "run_id": "run_a", "duration_ms": 7 }))
            .unwrap();
    let a = one(&s, "a");
    assert_eq!(a.status, subagent_status::COMPLETED);
    assert_eq!(a.waiting_for, WaitingFor::None);
    assert_eq!(a.pending_request_kind, None);
    assert_eq!(a.waiting_since_ms, None);
    assert_eq!(a.duration_ms, Some(7));
    assert!(!a.needs_attention);
}

#[test]
fn a_sub_agent_takes_its_times_and_holds_from_its_card() {
    let mut s = state();
    add(&mut s, "par", json!({ "kind": "idle" }), 1);
    add(&mut s, "kid", json!({ "kind": "idle" }), 1);
    let kid = s.threads.get_mut("kid").unwrap();
    kid.parent_thread_id = Some("par".into());
    kid.link_origin = Some(DELEGATE_ORIGIN.into());
    let card = |status: &str, ended: Option<i64>| {
        item(
            "itm_card",
            "par",
            "r",
            1,
            json!({ "type": "subagent", "subagent_id": "kid", "role": "Agent",
                    "child_thread_id": "kid", "status": status,
                    "started_at_ms": 20, "ended_at_ms": ended }),
        )
    };
    let mut at = |status: &str, ended: Option<i64>, run_state: Value| {
        s.subagent_cards.insert("kid".into(), card(status, ended));
        s.threads.get_mut("kid").unwrap().run_state = serde_json::from_value(run_state).unwrap();
        one(&s, "kid")
    };
    let held = at("waiting_to_start", None, json!({ "kind": "idle" }));
    assert_eq!(held.status, subagent_status::WAITING_TO_START);
    assert_eq!(held.started_at_ms, None);
    assert_eq!(held.parent_thread_id.as_deref(), Some("par"));
    let slot = at("waiting_for_slot", None, running("kid", 21));
    assert_eq!(slot.status, subagent_status::WAITING_FOR_SLOT);
    assert_eq!(slot.started_at_ms, Some(21));
    let done = at(
        "completed",
        Some(33),
        json!({ "kind": "completed", "run_id": "run_kid", "duration_ms": 12 }),
    );
    assert_eq!((done.started_at_ms, done.ended_at_ms), (Some(20), Some(33)));
}

#[test]
fn the_status_line_is_the_phase_or_the_failure_code() {
    let mut s = state();
    let starting = json!({ "kind": "starting", "run_id": "r", "phase": "launching",
        "turn_started": false, "cancel_requested": false, "started_at_ms": 3 });
    add(&mut s, "start", starting, 1);
    add(&mut s, "fail", failed("fail"), 1);
    add(&mut s, "run", running("run", 3), 1);
    assert_eq!(one(&s, "start").status_line.as_deref(), Some("launching"));
    let f = one(&s, "fail");
    assert_eq!(f.status_line.as_deref(), Some("provider_exited"));
    assert_eq!(f.attention, Some(Attention::Failed));
    assert_eq!(one(&s, "run").status_line, None);

    let long = RunState::Failed {
        run_id: "r".into(),
        code: "é".repeat(500),
        message: String::new(),
        pre_turn_checkpoint_id: None,
    };
    let line = status_line(&long).unwrap();
    assert_eq!(line.chars().count(), STATUS_LINE_MAX_CHARS);
}

#[test]
fn no_content_path_or_session_id_is_in_the_answer() {
    let mut s = state();
    add_waiting(&mut s, "ask", "approval", 10);
    add(&mut s, "fail", failed("fail"), 1);
    let text = serde_json::to_string(&build(&s, MAX_LIMIT)).unwrap();
    assert!(text.contains("Chat ask"));
    assert!(!text.contains(SECRET), "{text}");
}
