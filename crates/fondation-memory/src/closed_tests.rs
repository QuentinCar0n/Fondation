//! Memories that were replaced or marked no longer true, and their way back (#15).

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use crate::*;

const P: &str = "project:p1";

fn store() -> MemoryStore {
    MemoryStore::open_in_memory().unwrap()
}

fn says(s: &MemoryStore, text: &str, subject: &str, now: i64) -> Memory {
    let m = NewMemory::new(P, Kind::Procedural, text).subject(subject);
    s.add(m, now).unwrap().memory
}

fn texts(s: &MemoryStore, closed: bool) -> Vec<String> {
    let f = ListFilter {
        status: Some(Status::Active),
        closed,
        ..Default::default()
    };
    s.list(&f).unwrap().into_iter().map(|m| m.text).collect()
}

#[test]
fn a_replaced_memory_comes_back_in_the_place_of_its_successor() {
    let s = store();
    let a = says(&s, "Run tests with A.", "test command", 1);
    says(&s, "Run tests with B.", "test command", 2);
    let c = says(&s, "Run tests with C.", "test command", 3);
    assert_eq!(texts(&s, false), ["Run tests with C."]);
    assert_eq!(texts(&s, true), ["Run tests with B.", "Run tests with A."]);
    let old = s.get(&a.id).unwrap();
    assert_eq!(s.successor(&old).unwrap().unwrap().id, c.id, "the live one");
    let back = s.approve(&a.id, 4).unwrap();
    assert!(back.memory.is_live());
    assert_eq!(texts(&s, false), ["Run tests with A."]);
    assert_eq!(texts(&s, true), ["Run tests with C.", "Run tests with B."]);
}

#[test]
fn a_memory_replaced_by_name_comes_back_too() {
    let s = store();
    let a = says(&s, "Lives in Lyon.", "", 1);
    let named = NewMemory::new(P, Kind::Semantic, "Lives in Nantes.").replaces(&a.id);
    let b = s.add(named, 2).unwrap().memory;
    s.approve(&a.id, 3).unwrap();
    assert_eq!(texts(&s, false), ["Lives in Lyon."], "not both");
    assert_eq!(s.get(&b.id).unwrap().superseded_by, Some(a.id));
}

#[test]
fn a_memory_no_longer_true_comes_back_alone() {
    let s = store();
    let a = says(&s, "The API is frozen.", "api", 1);
    s.forget(&a.id, 2).unwrap();
    assert_eq!(texts(&s, true), ["The API is frozen."]);
    assert_eq!(s.successor(&s.get(&a.id).unwrap()).unwrap(), None);
    s.approve(&a.id, 3).unwrap();
    assert_eq!(texts(&s, false), ["The API is frozen."]);
}

#[test]
fn a_line_that_left_its_file_and_came_back_by_hand_stays() {
    let s = store();
    let mut m = NewMemory::new(P, Kind::Procedural, "Use tabs.").subject("indent");
    m.source = "import:claude-md".into();
    m.import_key = Some("key_tabs".into());
    m.import_path = Some("/p/CLAUDE.md".into());
    let a = s.add(m, 1).unwrap().memory;
    says(&s, "Use spaces.", "indent", 2);
    s.approve(&a.id, 3).unwrap();
    let gone = s.import_gone("/p/CLAUDE.md", &[]).unwrap();
    assert!(gone.is_empty(), "the file no longer decides: {gone:?}");
}

#[test]
fn every_change_is_told_and_a_use_is_not() {
    let s = store();
    let told = Arc::new(AtomicUsize::new(0));
    let t = Arc::clone(&told);
    s.on_change(move || {
        t.fetch_add(1, Ordering::SeqCst);
    });
    let new = |what: &str| assert_eq!(told.swap(0, Ordering::SeqCst), 1, "{what}");
    let a = says(&s, "Run tests with A.", "", 1);
    new("add");
    s.hold(&a.id, 2).unwrap();
    new("hold");
    s.approve(&a.id, 3).unwrap();
    new("approve");
    let pin = MemoryPatch {
        pinned: Some(true),
        ..Default::default()
    };
    s.update(&a.id, &pin, 4).unwrap();
    new("update");
    s.reject(&a.id, 5).unwrap();
    new("reject");
    s.forget(&a.id, 6).unwrap();
    new("forget");
    s.close_import(&a.id, 7).unwrap();
    new("close_import");
    s.delete(&a.id).unwrap();
    new("delete");
    s.restore(&[says(&store(), "Run tests with B.", "", 1)])
        .unwrap();
    new("restore");
    s.delete_scope(P).unwrap();
    new("delete_scope");
    let b = says(&s, "Run tests with C.", "", 8);
    new("add");
    s.touch_used(&[b.id], 9).unwrap();
    s.maintain(10).unwrap();
    assert_eq!(told.load(Ordering::SeqCst), 0);
}
