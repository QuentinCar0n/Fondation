//! How long a chat waits for its memories (#15 asks for less than 100 ms), on a store of the size
//! of a few years: 5 000 memories in eight projects and for the person. Not part of the usual run:
//!
//! `FONDATION_E5_DIR=<dir holding multilingual-e5-small> cargo test --release -p fondation-remote
//! --lib measure_tests -- --ignored --nocapture`

use std::time::{Duration, Instant};

use fondation_memory::embed::EmbedPhase;
use fondation_memory::{Kind, NewMemory, Scope};

use super::correction_tests::with_real_model;
use super::inject_tests::{runtime, thread};
use super::{inject, shared};

const PROJECTS: usize = 8;
const PARTS: [&str; 25] = [
    "checkout page",
    "login form",
    "search index",
    "payment webhook",
    "mobile widget",
    "export job",
    "image resizer",
    "mail template",
    "admin table",
    "nightly backup",
    "sync engine",
    "crash reporter",
    "push service",
    "settings screen",
    "invoice generator",
    "map view",
    "audio player",
    "chat timeline",
    "feature flag",
    "release script",
    "design token",
    "database migration",
    "onboarding flow",
    "rate limiter",
    "video encoder",
];
const TOPICS: [&str; 25] = [
    "retry policy",
    "owner",
    "log format",
    "deploy day",
    "test command",
    "time zone",
    "port",
    "cache duration",
    "error message",
    "naming rule",
    "color",
    "file limit",
    "review step",
    "default language",
    "staging address",
    "rollback plan",
    "alert threshold",
    "keyboard shortcut",
    "date format",
    "folder",
    "library",
    "queue size",
    "font",
    "privacy rule",
    "build flag",
];
const WHY: [&str; 5] = [
    "It was agreed after the outage of the spring, when nobody knew where to look.",
    "The team chose it because the older way broke on slow connections.",
    "",
    "Do not change it without asking, two other services read the same value.",
    "Voir aussi la page de documentation, qui explique le choix et les cas limites.",
];

fn memory(n: usize) -> String {
    let (part, topic) = (PARTS[n % 25], TOPICS[n / 25 % 25]);
    let value = n * 7919 % 9973;
    let why = WHY[n % WHY.len()];
    match n % 3 {
        0 => format!("The {topic} of the {part} is number {value}. {why}"),
        1 => format!("For the {part}, use {value} as the {topic}. {why}"),
        _ => format!("Pour {part}, le choix de {topic} est {value}. {why}"),
    }
}

fn scope(n: usize) -> String {
    match n / 625 {
        p if p < PROJECTS - 1 => Scope::Project(format!("prj_{p}")).key(),
        // The last ones are shared between a smaller project and the person.
        p if n.is_multiple_of(2) => Scope::Project(format!("prj_{p}")).key(),
        _ => Scope::User.key(),
    }
}

fn question(n: usize) -> String {
    let (part, topic) = (PARTS[n % 25], TOPICS[n / 25 % 25]);
    match n % 3 {
        0 => format!("What is the {topic} of the {part}?"),
        1 => format!(
            "Can you look at the {part}? I changed the {topic} yesterday and since then two tests \
             fail on my machine but not on the server. Tell me what it should be and fix it."
        ),
        _ => format!("Rappelle-moi {topic} pour {part}, puis corrige le fichier si besoin."),
    }
}

fn say(name: &str, mut took: Vec<Duration>) {
    took.sort();
    let ms = |q: usize| took[(took.len() - 1) * q / 100].as_secs_f64() * 1000.0;
    println!(
        "{name}: median {:.1} ms, 95th percentile {:.1} ms, longest {:.1} ms",
        ms(50),
        ms(95),
        ms(100)
    );
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "a measure, with the real model"]
async fn how_long_a_turn_waits_for_its_memories() {
    let dir = tempfile::tempdir().unwrap();
    assert!(with_real_model(dir.path()), "FONDATION_E5_DIR is not set");
    let rt = runtime(dir.path());
    for p in 0..PROJECTS {
        thread(&rt, dir.path(), &format!("prj_{p}"), &format!("thr_{p}"));
    }
    let c = shared(&rt).unwrap();
    let written = Instant::now();
    for n in 0..PROJECTS * 625 {
        let m = NewMemory::new(scope(n), Kind::Semantic, memory(n)).pinned(n % 1000 == 1);
        c.store.add(m, n as i64 + 1).unwrap();
    }
    println!("written in {:.1} s", written.elapsed().as_secs_f64());
    let embedded = Instant::now();
    c.spawn_backfill();
    while !c.store.unembedded(1).unwrap().is_empty() || c.embedder.phase() != EmbedPhase::Ready {
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    println!("embedded in {:.1} s", embedded.elapsed().as_secs_f64());

    let (mut words, mut query, mut index, mut both, mut turn) =
        (vec![], vec![], vec![], vec![], vec![]);
    let mut found = 0;
    let asked = 400;
    for i in 0..asked {
        let n = i * 37 % 4375;
        let (tid, text) = (format!("thr_{}", n / 625), question(n));
        let (_, scopes) = inject::turn_scopes(&rt, &tid);
        let t = Instant::now();
        c.store.keyword(&text, &scopes, 36).unwrap();
        words.push(t.elapsed());
        let t = Instant::now();
        let v = c.embedder.query(&text).unwrap();
        query.push(t.elapsed());
        let t = Instant::now();
        c.store.nearest_in(&v, 36, &scopes).unwrap();
        index.push(t.elapsed());
        let t = Instant::now();
        let hits = c.recall(&text, scopes, 12);
        both.push(t.elapsed());
        let wanted = memory(n);
        found += usize::from(hits.iter().any(|h| h.memory.text == wanted.trim()));
        let t = Instant::now();
        assert!(inject::for_turn(&rt, &tid, &text, true).is_some());
        turn.push(t.elapsed());
    }
    let active = c.store.counts().unwrap().0;
    println!("{active} memories, {asked} questions, answer found for {found}");
    say("search by words", words);
    say("vector of the question", query);
    say("search by meaning", index);
    say("recall, both together", both);
    say("whole wait of a turn", turn);
}
