//! What a turn receives when there is a lot to choose from (#15).

use crate::*;

fn vector(tilt: f32) -> Vec<f32> {
    let mut v = vec![0.0; EMBEDDING_DIMS];
    v[0] = (1.0 - tilt * tilt).sqrt();
    v[1] = tilt;
    v
}

#[test]
fn the_nearest_memories_are_those_of_the_scope() {
    let s = MemoryStore::open_in_memory().unwrap();
    for p in 0..10 {
        for n in 0..20 {
            let text = format!("Project {p} runs test {n}.");
            let m = NewMemory::new(format!("project:p{p}"), Kind::Semantic, text);
            let id = s.add(m, 1).unwrap().memory.id;
            s.set_embedding(&id, &vector(0.001 * n as f32)).unwrap();
        }
    }
    let m = NewMemory::new("project:mine", Kind::Semantic, "Here it is make check.");
    let mine = s.add(m, 1).unwrap().memory.id;
    s.set_embedding(&mine, &vector(0.1)).unwrap();
    let near = s
        .nearest_in(&vector(0.0), 12, &["project:mine".into()])
        .unwrap();
    assert_eq!(near.len(), 1);
    assert_eq!(near[0].0, mine);
}

#[test]
fn pinned_memories_leave_room_for_the_answer() {
    let s = MemoryStore::open_in_memory().unwrap();
    let line = |n: usize| format!("Rule {n}: {}", "keep this in mind at all times ".repeat(3));
    let pinned: Vec<Memory> = (0..40)
        .map(|n| {
            let m = NewMemory::new("user", Kind::Semantic, line(n)).pinned(true);
            s.add(m, 1).unwrap().memory
        })
        .collect();
    let m = NewMemory::new("user", Kind::Semantic, "The staging port is 4100.");
    let hit = recall::RecallHit {
        memory: s.add(m, 1).unwrap().memory,
        score: 1.0,
        matched: "keyword",
    };
    let (block, ids) = inject::block(&pinned, &[hit], 1500).unwrap();
    assert!(block.contains("4100"), "{block}");
    assert!(ids.len() > 10, "most of the budget stays for the pins");
    assert!(text::estimate_tokens(&block) <= 1500);
}
