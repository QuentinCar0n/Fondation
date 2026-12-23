//! Figures, not a check: `cargo test --release -p fondation-client-core --lib speed -- --ignored
//! --nocapture`.

use std::time::{Duration, Instant};

use super::*;

fn thread_of(n: u64) -> Vec<Value> {
    let kind = |o: u64| match o % 10 {
        1 => {
            json!({ "type": "user_message", "text": format!("Message {o} with a few words in it") })
        }
        0 => json!({ "type": "assistant_message", "text": "A reply of some length. ".repeat(20) }),
        2 => json!({ "type": "reasoning", "text": "Let me look at this." }),
        3 => json!({ "type": "todo_list", "items": [{ "title": "Step", "status": "completed" }] }),
        4 | 5 => {
            json!({ "type": "file_change", "path": format!("src/file{o}.rs"), "added": 3, "removed": 1 })
        }
        _ => {
            json!({ "type": "command_execution", "command": format!("cargo test {o}"), "exit_code": 0, "duration_ms": 1200 })
        }
    };
    let one = |o: u64| {
        item_value(
            &format!("item_{o:032}"),
            &format!("run_{:032}", (o - 1) / 10),
            o,
            o as i64 * 1000,
            kind(o),
        )
    };
    (1..=n).map(one).collect()
}

fn measure(name: &str, times: u32, mut f: impl FnMut(u32)) {
    let (mut total, mut worst) = (Duration::ZERO, Duration::ZERO);
    for i in 0..times {
        let start = Instant::now();
        f(i);
        let took = start.elapsed();
        total += took;
        worst = worst.max(took);
    }
    println!(
        "5000 items, {name}: mean {:?} worst {worst:?}",
        total / times
    );
}

#[test]
#[ignore = "figures for the report"]
fn speed_of_5000_items() {
    let items = thread_of(5_000);
    let run = json!({ "kind": "running", "run_id": "live" });
    let page = page_json(run, &items);
    let options = TimelineOptions::default;
    let model = TimelineModel::new(options(), Arc::new(TimelineFolds::new()));
    measure("load of the page", 1, |_| {
        model
            .load(page.clone(), TimelineLoad::Recent, false)
            .unwrap();
    });
    measure("first update, all rows", 1, |_| {
        std::hint::black_box(model.update());
    });
    let reply = json!({ "type": "assistant_message", "text": "", "streaming": true });
    model
        .upsert(item_value("live", "live", 5_001, 1, reply).to_string())
        .unwrap();
    model.update();
    let chunk = "some more words of the reply ";
    measure("chunk of a streaming reply", 500, |i| {
        let offset = u64::from(i) * chunk.len() as u64;
        assert!(model.append_text("live".into(), offset, chunk.into(), 1));
        std::hint::black_box(model.update());
    });
    measure("new item of the stream", 200, |i| {
        let kind = json!({ "type": "command_execution", "command": "ls" });
        let v = item_value(&format!("new{i}"), "live", 5_002 + u64::from(i), 1, kind);
        model.upsert(v.to_string()).unwrap();
        std::hint::black_box(model.update());
    });
    measure("every row again (a setting changed)", 20, |i| {
        let skills = strings(&[["a", "b"][i as usize % 2]]);
        model.set_options(TimelineOptions {
            skills,
            ..options()
        });
        std::hint::black_box(model.update());
    });
    measure("minimap", 20, |_| {
        std::hint::black_box(model.minimap());
    });
}
