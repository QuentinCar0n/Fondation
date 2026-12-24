//! Figures, not a check: `cargo test --release -p fondation-client-core --lib speed -- --ignored
//! --nocapture`.

use std::time::{Duration, Instant};

use super::*;

const REPLY: &str = include_str!("../../../../../../scripts/perf/stream_reply.md");

/// Streams `text` in chunks of 48 bytes; mean and worst update over its last tenth.
fn stream(text: &str) -> (Duration, Duration) {
    let stream = MarkdownStream::new(MarkdownOptions::default());
    let from = text.floor_char_boundary(text.len() * 9 / 10);
    stream.append(text[..from].to_string());
    let (mut total, mut worst, mut n) = (Duration::ZERO, Duration::ZERO, 0);
    let mut at = from;
    while at < text.len() {
        let end = text.ceil_char_boundary((at + 48).min(text.len()));
        let delta = text[at..end].to_string();
        let start = Instant::now();
        std::hint::black_box(stream.append(delta));
        let took = start.elapsed();
        total += took;
        worst = worst.max(took);
        n += 1;
        at = end;
    }
    (total / n, worst)
}

#[test]
#[ignore = "figures for the report"]
fn speed_of_200_kb() {
    let size = 200_000;
    let reply = REPLY.repeat(size / REPLY.len() + 1);
    let paragraph = "some **bold** words and `code` in one line ".repeat(size / 43);
    let code = format!(
        "```rust\n{}",
        "    let x = compute(1, 2);\n".repeat(size / 27)
    );
    let table = format!(
        "| a | b |\n|---|---|\n{}",
        "| cell `x` | 12 ms |\n".repeat(size / 21)
    );
    let list = "- item with **bold** and a [link](src/a.rs)\n".repeat(size / 44);
    for (name, text) in [
        ("reply", &reply),
        ("one paragraph", &paragraph),
        ("one code block", &code),
        ("one table", &table),
        ("one list", &list),
    ] {
        let start = Instant::now();
        let blocks = markdown_document(text.clone(), MarkdownOptions::default())
            .blocks
            .len();
        let full = start.elapsed();
        let (mean, worst) = stream(text);
        println!(
            "{name}: {} bytes, {blocks} blocks, whole {full:?}, update mean {mean:?} worst {worst:?}",
            text.len()
        );
    }
}

/// Thousands of marks that never close, in one paragraph: each end is looked for once.
#[test]
fn marks_that_never_close_are_read_once() {
    let start = std::time::Instant::now();
    let comments = "<!-- a ".repeat(40_000);
    assert_eq!(crate::logic::markdown::inline::parse(&comments).len(), 1);
    let formulas = "\\( a ".repeat(40_000);
    let read = crate::logic::markdown::math::inline_markdown(&formulas);
    assert_eq!(read.len(), formulas.len());
    assert!(start.elapsed().as_secs() < 20, "{:?}", start.elapsed());
    let one = crate::logic::markdown::math::inline_markdown("\\(a\\) and \\(b");
    assert!(one.contains("*a*") && one.ends_with("\\(b"), "{one}");
}
