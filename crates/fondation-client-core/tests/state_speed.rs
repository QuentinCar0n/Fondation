//! Time of the calls the apps make on each streamed delta or each shell, on large inputs. Run
//! with `cargo test --release -p fondation-client-core --test state_speed -- --ignored --nocapture`.

use std::time::{Duration, Instant};

use fondation_client_core::logic::ordering::{ThreadSortKey, order_active_threads};
use fondation_client_core::logic::settings::tool_calls::{ToolCallItem, visible_tool_calls};
use fondation_client_core::logic::text::highlight::highlight_source;
use fondation_client_core::logic::threads::screen_reader::{SpokenItem, thread_announcements};

const FRAME: Duration = Duration::from_millis(16);

/// The median of 20 runs, the inputs made outside the clock.
fn time<I, O>(name: &str, make: impl Fn() -> I, run: impl Fn(I) -> O) -> Duration {
    let mut all: Vec<Duration> = (0..20)
        .map(|_| {
            let input = make();
            let start = Instant::now();
            std::hint::black_box(run(input));
            start.elapsed()
        })
        .collect();
    all.sort();
    println!("{name}: median {:?}, worst {:?}", all[10], all[19]);
    all[10]
}

#[test]
#[ignore = "a measure, meaningful in release only"]
fn large_inputs_stay_under_one_frame() {
    let n = 5000usize;
    let id = |i: usize| format!("item_{i:08}");
    let calls: Vec<ToolCallItem> = (0..n)
        .map(|i| ToolCallItem {
            id: id(i),
            run_id: format!("run_{}", i / 50),
            kind: ["command_execution", "agent_message", "file_change"][i % 3].into(),
            status: Some("completed".into()),
            exit_code: Some(0),
            is_mcp_card: false,
        })
        .collect();
    let spoken: Vec<SpokenItem> = (0..n)
        .map(|i| SpokenItem {
            id: id(i),
            kind: "command_execution".into(),
            streaming: false,
            detail: Some("cargo test --workspace".into()),
        })
        .collect();
    let threads: Vec<ThreadSortKey> = (0..n)
        .map(|i| ThreadSortKey {
            id: id(i),
            updated_at_ms: (i as i64 * 7919) % 100_003,
            project_id: "p1".into(),
            pin_order: None,
            active_order: None,
        })
        .collect();
    let line = "    let value = compute(\"text\", 42) + other.field; // a comment\n";
    let source = line.repeat(200 * 1024 / line.len());

    let calls = time(
        "visible_tool_calls, 5000 items",
        || calls.clone(),
        |c| visible_tool_calls(c, None, Some("run_99".into())),
    );
    let said = time(
        "thread_announcements, 5000 items",
        || (spoken[..n - 1].to_vec(), spoken.clone()),
        |(old, new)| thread_announcements(None, None, old, new, Some("everything".into())),
    );
    let sorted = time(
        "order_active_threads, 5000 threads",
        || threads.clone(),
        order_active_threads,
    );
    time(
        "highlight_source, 200 KB (a file opened, not a stream)",
        || source.clone(),
        |s| highlight_source("a.rs".into(), s),
    );
    for t in [calls, said, sorted] {
        assert!(t < FRAME / 2, "{t:?}");
    }
}
