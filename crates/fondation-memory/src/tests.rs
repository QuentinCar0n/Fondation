use crate::recall::{RecallQuery, recall, scopes_for};
use crate::*;

fn store() -> MemoryStore {
    MemoryStore::open_in_memory().unwrap()
}

fn agent(scope: &str, text: &str, subject: &str) -> NewMemory {
    NewMemory::new(scope, Kind::Procedural, text)
        .subject(subject)
        .source("thr_a")
        .confidence(0.7)
}

fn q(text: &str, scopes: Vec<String>) -> RecallQuery {
    RecallQuery {
        text: text.into(),
        scopes,
        limit: 10,
    }
}

#[test]
fn cross_provider_correction_returns_only_the_newest() {
    let s = store();
    let a = s
        .add(
            agent(
                "project:p1",
                "Run the tests with make test-a.",
                "Test command",
            ),
            1,
        )
        .unwrap();
    let b = s
        .add(
            agent(
                "project:p1",
                "Run the tests with cargo nextest (B).",
                "test command",
            ),
            2,
        )
        .unwrap();
    assert_eq!(b.superseded.as_deref(), Some(a.memory.id.as_str()));
    let old = s.get(&a.memory.id).unwrap();
    assert_eq!(old.valid_to, Some(2));
    assert_eq!(old.superseded_by.as_deref(), Some(b.memory.id.as_str()));
    let hits = recall(
        &s,
        None,
        &q(
            "which command runs the tests",
            scopes_for(Some("p1"), None, "t9"),
        ),
    )
    .unwrap();
    let ids: Vec<_> = hits.iter().map(|h| h.memory.id.clone()).collect();
    assert_eq!(ids, vec![b.memory.id.clone()]);
    let hist = s.history(&b.memory.id).unwrap();
    assert_eq!(hist.len(), 2);
}

#[test]
fn agent_write_over_a_user_memory_waits_in_pending() {
    let s = store();
    let u = s
        .add(
            NewMemory::new("user", Kind::Semantic, "Reply in French.").subject("reply language"),
            1,
        )
        .unwrap();
    assert_eq!(u.memory.confidence, 1.0);
    let a = s
        .add(agent("user", "Reply in English.", "Reply language"), 2)
        .unwrap();
    assert_eq!(a.memory.status, Status::Pending);
    assert!(a.superseded.is_none());
    assert!(s.get(&u.memory.id).unwrap().is_live());
    // Approved by the user: now it supersedes.
    let ok = s.approve(&a.memory.id, 3).unwrap();
    assert_eq!(ok.superseded.as_deref(), Some(u.memory.id.as_str()));
    assert!(!s.get(&u.memory.id).unwrap().is_live());
}

#[test]
fn same_text_is_a_duplicate_and_user_confirms_pending() {
    let s = store();
    let p = s
        .add(
            agent("user", "Prefers dark mode.", "").status(Status::Pending),
            1,
        )
        .unwrap();
    // Proposed again: still waiting. (An agent told to remember it: see correction_tests.)
    let again = s
        .add(
            agent("user", "prefers  dark mode", "").status(Status::Pending),
            2,
        )
        .unwrap();
    assert!(again.duplicate);
    assert_eq!(again.memory.id, p.memory.id);
    assert_eq!(again.memory.status, Status::Pending);
    let by_user = s
        .add(
            NewMemory::new("user", Kind::Semantic, "Prefers dark mode."),
            3,
        )
        .unwrap();
    assert!(by_user.duplicate);
    assert_eq!(by_user.memory.status, Status::Active);
}

#[test]
fn import_key_is_idempotent() {
    let s = store();
    let mut m =
        NewMemory::new("user", Kind::Semantic, "Lives in Palo Alto.").source("import:claude");
    m.import_key = Some("k1".into());
    let a = s.add(m.clone(), 1).unwrap();
    let mut m2 = m.clone();
    m2.text = "edited elsewhere".into();
    let b = s.add(m2, 2).unwrap();
    assert!(b.duplicate);
    assert_eq!(a.memory.id, b.memory.id);
}

#[test]
fn pending_and_rejected_never_reach_recall() {
    let s = store();
    let p = s
        .add(
            agent("user", "The deploy script is deploy.sh.", "deploy").status(Status::Pending),
            1,
        )
        .unwrap();
    let scopes = scopes_for(None, None, "t1");
    assert!(
        recall(&s, None, &q("deploy script", scopes.clone()))
            .unwrap()
            .is_empty()
    );
    s.reject(&p.memory.id, 2).unwrap();
    assert!(
        recall(&s, None, &q("deploy script", scopes.clone()))
            .unwrap()
            .is_empty()
    );
    s.approve(&p.memory.id, 3).unwrap();
    assert_eq!(
        recall(&s, None, &q("deploy script", scopes)).unwrap().len(),
        1
    );
}

#[test]
fn scopes_are_isolated() {
    let s = store();
    s.add(
        agent("project:p1", "Project one uses pnpm.", "package manager"),
        1,
    )
    .unwrap();
    s.add(
        agent("project:p2", "Project two uses yarn.", "package manager"),
        1,
    )
    .unwrap();
    s.add(
        agent("thread:t1", "In this thread we rename pnpm scripts.", ""),
        1,
    )
    .unwrap();
    s.add(agent("agent:bot1", "Bot one posts pnpm reports.", ""), 1)
        .unwrap();
    s.add(agent("user", "The user likes pnpm and yarn.", ""), 1)
        .unwrap();
    let texts = |scopes: Vec<String>| -> Vec<String> {
        let mut v: Vec<String> = recall(&s, None, &q("pnpm yarn", scopes))
            .unwrap()
            .into_iter()
            .map(|h| h.memory.scope)
            .collect();
        v.sort();
        v
    };
    assert_eq!(
        texts(scopes_for(Some("p1"), None, "t2")),
        vec!["project:p1", "user"]
    );
    assert_eq!(
        texts(scopes_for(Some("p2"), None, "t1")),
        vec!["project:p2", "thread:t1", "user"]
    );
    assert_eq!(
        texts(scopes_for(None, Some("bot1"), "t3")),
        vec!["agent:bot1", "user"]
    );
}

#[test]
fn hard_delete_removes_fts_and_vector() {
    let s = store();
    let m = s
        .add(agent("user", "Favourite editor is Zed.", ""), 1)
        .unwrap()
        .memory;
    let mut v = vec![0.0f32; EMBEDDING_DIMS];
    v[3] = 1.0;
    s.set_embedding(&m.id, &v).unwrap();
    assert_eq!(s.nearest(&v, 5).unwrap().len(), 1);
    assert_eq!(s.keyword("editor", &["user".into()], 5).unwrap().len(), 1);
    s.delete(&m.id).unwrap();
    assert!(s.nearest(&v, 5).unwrap().is_empty());
    assert!(s.keyword("editor", &["user".into()], 5).unwrap().is_empty());
    assert!(matches!(s.get(&m.id), Err(MemoryError::NotFound)));
}

#[test]
fn edit_makes_it_the_users_and_reindexes() {
    let s = store();
    let m = s.add(agent("user", "Uses vim.", ""), 1).unwrap().memory;
    let mut v = vec![0.0f32; EMBEDDING_DIMS];
    v[0] = 1.0;
    s.set_embedding(&m.id, &v).unwrap();
    let e = s
        .update(
            &m.id,
            &MemoryPatch {
                text: Some("Uses helix.".into()),
                ..Default::default()
            },
            2,
        )
        .unwrap();
    assert_eq!(e.source, "user");
    assert_eq!(e.confidence, 1.0);
    assert!(s.nearest(&v, 5).unwrap().is_empty());
    assert_eq!(s.unembedded(10).unwrap().len(), 1);
    assert_eq!(s.keyword("helix", &["user".into()], 5).unwrap().len(), 1);
    assert!(s.keyword("vim", &["user".into()], 5).unwrap().is_empty());
}

#[test]
fn forget_keeps_history() {
    let s = store();
    let m = s
        .add(agent("user", "Office is on floor 3.", "office"), 1)
        .unwrap()
        .memory;
    s.forget(&m.id, 2).unwrap();
    assert!(s.list(&ListFilter::default()).unwrap().is_empty());
    let all = s
        .list(&ListFilter {
            include_history: true,
            ..Default::default()
        })
        .unwrap();
    assert_eq!(all.len(), 1);
}

#[test]
fn vector_hits_are_fused_with_keywords() {
    let s = store();
    let a = s
        .add(agent("user", "Alpha fact about rust.", ""), 1)
        .unwrap()
        .memory;
    let b = s.add(agent("user", "Beta fact.", ""), 1).unwrap().memory;
    let mut va = vec![0.0f32; EMBEDDING_DIMS];
    va[0] = 1.0;
    let mut vb = vec![0.0f32; EMBEDDING_DIMS];
    vb[1] = 1.0;
    s.set_embedding(&a.id, &va).unwrap();
    s.set_embedding(&b.id, &vb).unwrap();
    let near = s.nearest(&vb, 2).unwrap();
    assert_eq!(near[0].0, b.id);
    assert!(near[0].1 < 0.01);
}

#[test]
fn injection_respects_the_budget_and_puts_pinned_first() {
    let s = store();
    let pin = s
        .add(
            NewMemory::new("user", Kind::Semantic, "Name is Quentin.").pinned(true),
            1,
        )
        .unwrap()
        .memory;
    for i in 0..60 {
        s.add(
            agent(
                "user",
                &format!("Fact number {i} about the build system and caching."),
                "",
            ),
            2,
        )
        .unwrap();
    }
    let hits = recall(
        &s,
        None,
        &RecallQuery {
            text: "build system caching".into(),
            scopes: vec!["user".into()],
            limit: 50,
        },
    )
    .unwrap();
    let pinned = s.pinned(&["user".into()]).unwrap();
    let (text, ids) = inject::block(&pinned, &hits, 200).unwrap();
    assert_eq!(ids[0], pin.id);
    assert!(text::estimate_tokens(&text) <= 200);
    assert!(ids.len() < 20);
    assert!(text.starts_with("<fondation-memory>"));
    assert!(inject::block(&[], &[], 1500).is_none());
}

#[test]
fn guards_refuse_secrets_and_health() {
    assert!(guard::refusal("", "token: ghp_abcdefghijklmnopqrstuvwxyz123456").is_some());
    assert!(guard::refusal("", "The API key = sk-abcdefghijklmnopqrstu").is_some());
    assert!(guard::refusal("", "Sa fréquence cardiaque au repos est 52.").is_some());
    assert!(guard::refusal("", "Takes medication every morning.").is_some());
    assert!(guard::refusal("", "Prefers tabs over spaces.").is_none());
    assert!(guard::refusal("", "Les règles du projet sont dans CONTRIBUTING.md.").is_none());
    assert!(guard::refusal("", "Set font weight to 600 for titles.").is_none());
}

#[test]
fn restore_inserts_unknown_ids_only() {
    let s = store();
    let m = s.add(agent("user", "Coffee black.", ""), 1).unwrap().memory;
    let all = s.export_all().unwrap();
    let t = store();
    assert_eq!(t.restore(&all).unwrap(), 1);
    assert_eq!(t.restore(&all).unwrap(), 0);
    assert_eq!(t.get(&m.id).unwrap().text, "Coffee black.");
    assert_eq!(t.keyword("coffee", &["user".into()], 5).unwrap().len(), 1);
}

#[test]
fn subjects_and_queries_normalize() {
    assert_eq!(
        text::normalize_subject("  Test   Command! "),
        "test command"
    );
    assert_eq!(
        text::fts_query("how do I run the tests?").as_deref(),
        Some("\"run\" OR \"tests\"")
    );
    assert!(text::fts_query("a b ?").is_none());
    assert!(Scope::parse("project:").is_none());
    assert_eq!(Scope::parse("agent:x").unwrap().key(), "agent:x");
}

#[test]
fn delete_scope_forgets_a_project() {
    let s = store();
    s.add(agent("project:p1", "One.", ""), 1).unwrap();
    s.add(agent("project:p1", "Two.", ""), 1).unwrap();
    s.add(agent("project:p2", "Three.", ""), 1).unwrap();
    assert_eq!(s.delete_scope("project:p1").unwrap(), 2);
    assert_eq!(s.list(&ListFilter::default()).unwrap().len(), 1);
}

/// Real model, when its files are on disk: `FONDATION_E5_DIR=<dir holding multilingual-e5-small>`.
#[test]
fn real_model_recalls_across_languages() {
    let Some(dir) = std::env::var_os("FONDATION_E5_DIR") else {
        return;
    };
    let e = embed::Embedder::new(std::path::Path::new(&dir));
    assert!(e.available(), "model files missing in {dir:?}");
    let s = store();
    let tests = s
        .add(
            agent(
                "project:p",
                "Lancer les tests avec cargo nextest run.",
                "test command",
            ),
            1,
        )
        .unwrap()
        .memory;
    let color = s
        .add(agent("user", "Favourite colour is green.", ""), 1)
        .unwrap()
        .memory;
    for m in [&tests, &color] {
        let v = e.passages(&[m.text.as_str()]).unwrap().pop().unwrap();
        s.set_embedding(&m.id, &v).unwrap();
    }
    let started = std::time::Instant::now();
    let hits = recall(
        &s,
        Some(&e),
        &q(
            "how do I run the test suite?",
            scopes_for(Some("p"), None, "t"),
        ),
    )
    .unwrap();
    assert_eq!(hits[0].memory.id, tests.id, "{hits:?}");
    assert!(hits.iter().all(|h| h.memory.id != color.id), "{hits:?}");
    eprintln!("recall with a loaded model: {:?}", started.elapsed());
}
