//! Corrections, independent look-alikes and the nightly pass (#15).

use crate::maintain::{DECAY_MS, Upkeep};
use crate::recall::{RecallQuery, recall, scopes_for};
use crate::text::{share_most_words, subject_key};
use crate::*;

const P: &str = "project:p1";

fn store() -> MemoryStore {
    MemoryStore::open_in_memory().unwrap()
}

fn agent(text: &str, subject: &str) -> NewMemory {
    NewMemory::new(P, Kind::Procedural, text)
        .subject(subject)
        .source("thr_a")
        .confidence(0.7)
}

fn live(s: &MemoryStore) -> Vec<String> {
    let mut v: Vec<String> = s
        .list(&ListFilter {
            status: Some(Status::Active),
            ..Default::default()
        })
        .unwrap()
        .into_iter()
        .map(|m| m.text)
        .collect();
    v.sort();
    v
}

/// A unit vector, `tilt` away from the first axis.
fn vector(tilt: f32) -> Vec<f32> {
    let mut v = vec![0.0; EMBEDDING_DIMS];
    v[0] = (1.0 - tilt * tilt).sqrt();
    v[1] = tilt;
    v
}

#[test]
fn one_subject_said_in_other_words_is_one_subject() {
    assert_eq!(subject_key("Test command"), subject_key("tests command"));
    assert_eq!(
        subject_key("command for the tests"),
        subject_key("test command")
    );
    assert_ne!(subject_key("staging port"), subject_key("production port"));
    assert_ne!(
        subject_key("test command"),
        subject_key("unit test command")
    );
    let s = store();
    s.add(agent("Run the tests with A.", "test command"), 1)
        .unwrap();
    let b = s
        .add(agent("Run the tests with B.", "Command for tests"), 2)
        .unwrap();
    assert!(b.superseded.is_some());
    assert_eq!(live(&s), ["Run the tests with B."]);
    assert_eq!(s.history(&b.memory.id).unwrap().len(), 2);
}

#[test]
fn a_named_replacement_closes_the_old_one_whatever_its_subject_or_scope() {
    let s = store();
    let a = s.add(agent("Run the tests with A.", ""), 1).unwrap().memory;
    let b = s
        .add(
            agent("Run the tests with B.", "test command").replaces(&a.id),
            2,
        )
        .unwrap();
    assert_eq!(b.superseded.as_deref(), Some(a.id.as_str()));
    assert_eq!(b.memory.replaces.as_deref(), Some(a.id.as_str()));
    // From the project to every project: the project's one goes too.
    let mut c = agent("Run the tests with C.", "how tests run").replaces(&b.memory.id);
    c.scope = "user".into();
    let c = s.add(c, 3).unwrap();
    assert_eq!(live(&s), ["Run the tests with C."]);
    assert_eq!(s.history(&c.memory.id).unwrap().len(), 3);
    assert!(matches!(
        s.add(agent("D.", "d").replaces("mem_nope"), 4),
        Err(MemoryError::NotFound)
    ));
}

#[test]
fn a_correction_already_known_still_replaces_the_old_one() {
    // B was proposed by the extraction and waits; an agent then says it for good.
    let s = store();
    let a = s
        .add(agent("Run the tests with A.", "test command"), 1)
        .unwrap()
        .memory;
    let p = s
        .add(
            agent("Run the tests with B.", "test command").status(Status::Pending),
            2,
        )
        .unwrap()
        .memory;
    assert_eq!(live(&s), ["Run the tests with A."]);
    let b = s
        .add(agent("Run the tests with B", "test command"), 3)
        .unwrap();
    assert!(b.duplicate);
    assert_eq!(b.memory.id, p.id);
    assert_eq!(b.memory.status, Status::Active);
    assert_eq!(b.superseded.as_deref(), Some(a.id.as_str()));
    assert_eq!(live(&s), ["Run the tests with B."]);
    // Kept both by mistake, then settled by naming the wrong one.
    let s = store();
    let a = s
        .add(agent("Run the tests with A.", "x"), 1)
        .unwrap()
        .memory;
    s.add(agent("Run the tests with B.", "y"), 2).unwrap();
    s.add(agent("Run the tests with B.", "y").replaces(&a.id), 3)
        .unwrap();
    assert_eq!(live(&s), ["Run the tests with B."]);
}

#[test]
fn similar_but_independent_facts_both_stay() {
    let s = store();
    let one = s
        .add(agent("Staging listens on port 5432.", "staging port"), 1)
        .unwrap();
    let two = s
        .add(
            agent("Production listens on port 5433.", "production port"),
            2,
        )
        .unwrap();
    s.set_embedding(&one.memory.id, &vector(0.0)).unwrap();
    s.set_embedding(&two.memory.id, &vector(0.01)).unwrap();
    assert!(two.superseded.is_none() && !two.duplicate);
    assert_eq!(s.maintain(3).unwrap(), Upkeep::default());
    assert_eq!(live(&s).len(), 2);
}

#[test]
fn a_memory_of_the_user_is_only_closed_by_the_user() {
    let s = store();
    let u = s
        .add(
            NewMemory::new(P, Kind::Procedural, "Run the tests with A."),
            1,
        )
        .unwrap()
        .memory;
    let b = s
        .add(
            agent("Run the tests with B.", "test command").replaces(&u.id),
            2,
        )
        .unwrap();
    assert_eq!(b.memory.status, Status::Pending);
    assert!(b.superseded.is_none());
    // Saying it again, with or without the id, does not force it.
    for m in [
        agent("Run the tests with B.", "test command"),
        agent("Run the tests with B.", "test command").replaces(&u.id),
    ] {
        let again = s.add(m, 3).unwrap();
        assert!(again.duplicate);
        assert_eq!(again.memory.status, Status::Pending);
    }
    assert_eq!(live(&s), ["Run the tests with A."]);
    // The old one has no subject: the approval still closes it.
    let ok = s.approve(&b.memory.id, 4).unwrap();
    assert_eq!(ok.superseded.as_deref(), Some(u.id.as_str()));
    assert_eq!(live(&s), ["Run the tests with B."]);
}

#[test]
fn what_the_user_declined_or_repeats_stays_theirs() {
    let s = store();
    let p = s.add(agent("Uses tabs.", "indent"), 1).unwrap().memory;
    s.reject(&p.id, 2).unwrap();
    let again = s.add(agent("Uses tabs.", "indent"), 3).unwrap();
    assert!(again.duplicate);
    assert_eq!(again.memory.status, Status::Rejected);
    let mine = s
        .add(NewMemory::new(P, Kind::Semantic, "Uses tabs."), 4)
        .unwrap()
        .memory;
    assert_eq!(mine.status, Status::Active);
    assert!(mine.written_by_user());
    let other = s.add(agent("Uses spaces.", "indent"), 5).unwrap().memory;
    assert_eq!(other.status, Status::Pending);
}

#[test]
fn a_hint_never_depends_on_a_model() {
    assert!(share_most_words("Run tests with A", "Run the tests with B"));
    assert!(share_most_words(
        "The API listens on port 8080.",
        "The API listens on port 9090."
    ));
    assert!(!share_most_words("Prefers dark mode.", "Run tests with B"));
}

#[test]
fn the_nightly_pass_merges_duplicates_of_one_subject() {
    let s = store();
    let old = s
        .add(
            agent("Replies must be short.", "reply length")
                .status(Status::Pending)
                .pinned(true),
            1,
        )
        .unwrap()
        .memory;
    let far = s
        .add(
            agent("Replies hold a summary.", "reply length").status(Status::Pending),
            2,
        )
        .unwrap()
        .memory;
    let new = s
        .add(
            agent("Keep replies short.", "reply length").status(Status::Pending),
            3,
        )
        .unwrap()
        .memory;
    s.set_embedding(&old.id, &vector(0.1)).unwrap();
    s.set_embedding(&new.id, &vector(0.0)).unwrap();
    s.set_embedding(&far.id, &vector(0.9)).unwrap();
    let r = s.maintain(10).unwrap();
    assert_eq!((r.merged, r.hidden), (1, 0));
    let closed = s.get(&old.id).unwrap();
    assert_eq!(closed.superseded_by.as_deref(), Some(new.id.as_str()));
    assert!(s.get(&far.id).unwrap().is_live());
    assert!(s.get(&new.id).unwrap().pinned, "a pin survives the merge");
    assert_eq!(s.maintain(11).unwrap(), Upkeep::default());
}

#[test]
fn the_nightly_pass_hides_unused_episodic_memories() {
    let s = store();
    let mut ids = Vec::new();
    for (text, kind) in [
        ("Released version one.", Kind::Episodic),
        ("Released version two.", Kind::Episodic),
        ("Released version three.", Kind::Episodic),
        ("Releases go out on Monday.", Kind::Semantic),
    ] {
        let mut m = agent(text, "");
        m.kind = kind;
        ids.push(s.add(m, 1).unwrap().memory.id);
    }
    let mut mine = agent("Released version zero.", "").source("user");
    mine.kind = Kind::Episodic;
    s.add(mine, 1).unwrap();
    s.touch_used(&ids[1..2], DECAY_MS).unwrap();
    s.update(
        &ids[2],
        &MemoryPatch {
            pinned: Some(true),
            ..Default::default()
        },
        2,
    )
    .unwrap();
    assert_eq!(s.maintain(DECAY_MS).unwrap().hidden, 0, "not yet 90 days");
    let now = DECAY_MS + 10;
    assert_eq!(s.maintain(now).unwrap().hidden, 1);
    assert_eq!(live(&s).len(), 4);
    let q = RecallQuery {
        text: "released version one".into(),
        scopes: scopes_for(Some("p1"), None, "t"),
        limit: 10,
    };
    let hits = recall(&s, None, &q).unwrap();
    assert!(hits.iter().all(|h| h.memory.id != ids[0]), "{hits:?}");
    let hidden = s.get(&ids[0]).unwrap();
    assert!(hidden.is_live(), "hidden, not closed");
    assert_eq!(hidden.hidden_at, Some(now));
    // In the history, and back when it is said again.
    let all = s
        .list(&ListFilter {
            include_history: true,
            ..Default::default()
        })
        .unwrap();
    assert_eq!(all.len(), 5);
    s.add(agent("Released version one.", ""), now + 1).unwrap();
    assert_eq!(s.get(&ids[0]).unwrap().hidden_at, None);
}

#[test]
fn a_store_of_the_first_version_opens_and_keeps_its_memories() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("memory.sqlite");
    let id = {
        let s = MemoryStore::open(&path).unwrap();
        let id = s
            .add(agent("Run the tests with A.", "t"), 1)
            .unwrap()
            .memory
            .id;
        s.conn
            .lock()
            .execute_batch(
                "ALTER TABLE memories DROP COLUMN replaces; \
                 ALTER TABLE memories DROP COLUMN hidden_at; PRAGMA user_version = 1;",
            )
            .unwrap();
        id
    };
    let s = MemoryStore::open(&path).unwrap();
    assert_eq!(s.get(&id).unwrap().replaces, None);
    let b = s
        .add(agent("Run the tests with B.", "other").replaces(&id), 2)
        .unwrap();
    assert_eq!(b.superseded, Some(id));
    drop(s);
    assert!(MemoryStore::open(&path).is_ok());
}

/// Real model, when its files are on disk (`FONDATION_E5_DIR`): why closeness never decides.
#[test]
fn the_model_cannot_tell_a_correction_from_an_independent_fact() {
    let Some(dir) = std::env::var_os("FONDATION_E5_DIR") else {
        return;
    };
    let e = embed::Embedder::new(std::path::Path::new(&dir));
    let near = |a: &str, b: &str| {
        let v = e.passages(&[a, b]).unwrap();
        embed::cosine(&v[0], &v[1])
    };
    let correction = near("Run the tests with A.", "Run the tests with B.");
    let independent = near(
        "Staging listens on port 5432.",
        "Production listens on port 5433.",
    );
    eprintln!("correction {correction}, independent {independent}");
    assert!(correction > maintain::DUPLICATE_SIMILARITY);
    assert!(independent > maintain::DUPLICATE_SIMILARITY);
}
