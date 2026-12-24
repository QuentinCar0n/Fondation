//! Memories that wait for the person's approval (#15, owner decision 2).

use crate::*;

const P: &str = "project:p1";

fn proposal(text: &str, subject: &str) -> NewMemory {
    NewMemory::new(P, Kind::Procedural, text)
        .subject(subject)
        .source("thr_a")
        .status(Status::Pending)
}

fn mine(text: &str, subject: &str) -> NewMemory {
    NewMemory::new(P, Kind::Procedural, text).subject(subject)
}

#[test]
fn a_proposal_shows_what_its_approval_closes_even_a_newer_memory() {
    let s = MemoryStore::open_in_memory().unwrap();
    let a = s.add(mine("Run tests with A.", "test command"), 1).unwrap();
    let b = s
        .add(proposal("Run tests with B.", "test command"), 2)
        .unwrap();
    assert_eq!(b.memory.replaces, Some(a.memory.id));
    // The person says C in between: this is what the approval of B would close now.
    let c = s.add(mine("Run tests with C.", "test command"), 3).unwrap();
    let closes = s.closed_by(&b.memory.id).unwrap();
    assert_eq!(closes.len(), 1);
    assert_eq!(closes[0].id, c.memory.id);
    let done = s.approve(&b.memory.id, 4).unwrap();
    assert_eq!(done.superseded, Some(c.memory.id));
}

#[test]
fn a_waiting_memory_learns_later_what_it_corrects() {
    let s = MemoryStore::open_in_memory().unwrap();
    // The person's memory has no subject: nothing links the two yet.
    let a = s.add(mine("Run tests with A.", ""), 1).unwrap().memory;
    let b = s
        .add(proposal("Run tests with B.", "test command"), 2)
        .unwrap()
        .memory;
    assert_eq!(b.replaces, None);
    let again = s
        .add(
            proposal("Run tests with B.", "test command").replaces(&a.id),
            3,
        )
        .unwrap();
    assert!(again.duplicate);
    assert_eq!(again.memory.id, b.id);
    assert_eq!(again.memory.replaces, Some(a.id.clone()));
    assert_eq!(s.counts().unwrap(), (1, 1));
    s.approve(&b.id, 4).unwrap();
    assert!(!s.get(&a.id).unwrap().is_live());
}

#[test]
fn a_correction_is_proposed_even_when_its_text_is_already_active() {
    let s = MemoryStore::open_in_memory().unwrap();
    let a = s.add(mine("Run tests with A.", ""), 1).unwrap().memory;
    s.add(mine("Run tests with B.", "test command"), 2).unwrap();
    let p = s
        .add(
            proposal("Run tests with B.", "test command").replaces(&a.id),
            3,
        )
        .unwrap()
        .memory;
    assert_eq!(p.status, Status::Pending);
    s.approve(&p.id, 4).unwrap();
    assert_eq!(s.counts().unwrap(), (1, 0), "one B, no A");
}

#[test]
fn a_held_memory_waits_for_the_person() {
    let s = MemoryStore::open_in_memory().unwrap();
    let m = s
        .add(
            proposal("Run tests with B.", "test command").status(Status::Active),
            1,
        )
        .unwrap()
        .memory;
    assert_eq!(s.hold(&m.id, 2).unwrap().status, Status::Pending);
    assert_eq!(s.counts().unwrap(), (0, 1));
}
