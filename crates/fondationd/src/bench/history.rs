//! Long histories (`--history-threads N --history-items M`, audit PERF1 and PERF2): N threads of
//! M items each (messages, with a plan every few hundred items), then what clients do on such a
//! database: rebuild the state after a restart, read the cached state on every dispatch, open a
//! thread, and read pages and the shell while a long write holds the writer.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use fondation_orchestrator::Decision;
use fondation_protocol::{
    DomainEvent, InteractionMode, OrchestrationCommand, RuntimeMode, TurnItem, TurnItemKind,
};
use fondation_remote::FondationRuntime;

use super::{Measure, dispatch, ms};

/// Items written per transaction while seeding.
const SEED_BATCH: usize = 500;
/// One plan (kept in the orchestrator state) every this many items.
const PLAN_EVERY: usize = 250;

pub(super) fn run(rt: &Arc<FondationRuntime>, threads: usize, items: usize) -> Vec<Measure> {
    let seed0 = Instant::now();
    for t in 0..threads {
        let tid = format!("h_{t}");
        create_thread(rt, &tid);
        for (b, chunk) in history(rt, &tid, items).chunks(SEED_BATCH).enumerate() {
            commit(rt, &format!("hs_{t}_{b}"), &tid, chunk.to_vec());
        }
    }
    println!(
        "  History seeded            : {threads} threads x {items} items in {:.0} ms",
        ms(seed0.elapsed())
    );

    // Full rebuild from SQLite, as after a restart: best of 3.
    let state_load_ms = (0..3)
        .map(|_| {
            let t = Instant::now();
            rt.store.rebuild_orchestrator_state().expect("state load");
            ms(t.elapsed())
        })
        .fold(f64::INFINITY, f64::min);

    // The cached state, as every dispatch and most handlers read it.
    const STATE_READS: u32 = 1_000;
    rt.store.load_orchestrator_state().expect("state");
    let t = Instant::now();
    for _ in 0..STATE_READS {
        std::hint::black_box(rt.store.load_orchestrator_state().expect("state"));
    }
    let state_read_ns = t.elapsed().as_secs_f64() * 1e9 / f64::from(STATE_READS);

    // Opening a thread: its newest 80 items.
    const PAGES: usize = 100;
    let t = Instant::now();
    for k in 0..PAGES {
        let tid = format!("h_{}", k % threads.max(1));
        rt.store.get_thread_page(&tid, None, 80).expect("page");
    }
    let page_ms = ms(t.elapsed()) / PAGES as f64;

    let read_in_write_ms = reads_during_write(rt, items);

    vec![
        Measure {
            key: "history_state_load_ms",
            value: state_load_ms,
            unit: "ms",
        },
        Measure {
            key: "history_state_read_ns",
            value: state_read_ns,
            unit: "ns",
        },
        Measure {
            key: "history_page_ms",
            value: page_ms,
            unit: "ms",
        },
        Measure {
            key: "history_read_in_write_ms",
            value: read_in_write_ms,
            unit: "ms",
        },
    ]
}

/// Worst latency of a page read plus a shell read issued while one transaction writes a whole
/// thread history of `items` items (a fork or a long turn landing at once).
fn reads_during_write(rt: &Arc<FondationRuntime>, items: usize) -> f64 {
    let tid = "h_write".to_string();
    create_thread(rt, &tid);
    let events = history(rt, &tid, items);
    let done = Arc::new(AtomicBool::new(false));
    let writer = {
        let rt = Arc::clone(rt);
        let done = Arc::clone(&done);
        std::thread::spawn(move || {
            let t = Instant::now();
            commit(&rt, "h_write_all", &tid, events);
            done.store(true, Ordering::SeqCst);
            ms(t.elapsed())
        })
    };
    let (mut worst, mut reads) = (0.0_f64, 0);
    while !done.load(Ordering::SeqCst) {
        let t = Instant::now();
        rt.store.get_thread_page("h_0", None, 80).expect("page");
        rt.store.get_shell_snapshot(rt.descriptor()).expect("shell");
        worst = worst.max(ms(t.elapsed()));
        reads += 1;
    }
    let write_ms = writer.join().expect("writer");
    println!(
        "  Long write                : {items} items in {write_ms:.0} ms, {reads} reads meanwhile"
    );
    worst
}

fn create_thread(rt: &Arc<FondationRuntime>, tid: &str) {
    dispatch(
        rt,
        &format!("hct_{tid}"),
        OrchestrationCommand::CreateThread {
            thread_id: tid.to_string(),
            project_id: "p_bench".into(),
            title: format!("Long history {tid}"),
            provider_instance_id: "replay".into(),
            model_id: Some("replay-v1".into()),
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    );
}

/// `items` items after the thread's last one: alternating user and agent messages, a plan every
/// [`PLAN_EVERY`] items.
fn history(rt: &Arc<FondationRuntime>, tid: &str, items: usize) -> Vec<DomainEvent> {
    let first = rt
        .store
        .load_orchestrator_state()
        .expect("state")
        .next_ordinal
        .get(tid)
        .copied()
        .unwrap_or(1);
    (0..items)
        .map(|k| {
            let kind = if k % PLAN_EVERY == PLAN_EVERY - 1 {
                TurnItemKind::ProposedPlan {
                    title: format!("Plan {k}"),
                    markdown: "1. Read the failing test.\n2. Fix the parser.\n3. Run the suite.\n"
                        .repeat(6),
                    approved: Some(true),
                }
            } else if k % 2 == 0 {
                TurnItemKind::UserMessage {
                    text: format!("Message {k}: please look at the parser and the failing test"),
                    attachments: vec![],
                    is_steer: false,
                    sender: None,
                }
            } else {
                TurnItemKind::AssistantMessage {
                    text: format!("Reply {k}: the parser drops the last token; fixed and tested."),
                    streaming: false,
                }
            };
            let ordinal = first + k as u64;
            DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{tid}_{k}"),
                thread_id: tid.to_string(),
                run_id: format!("run_{tid}_{}", k / 40),
                ordinal,
                created_at_ms: ordinal as i64,
                updated_at_ms: ordinal as i64,
                kind,
            })
        })
        .collect()
}

fn commit(rt: &FondationRuntime, key: &str, tid: &str, events: Vec<DomainEvent>) {
    let d = Decision {
        events,
        effects: vec![],
        affected_thread_id: Some(tid.to_string()),
    };
    rt.store.commit_decision(key, &d, 1).expect("seed commit");
}
