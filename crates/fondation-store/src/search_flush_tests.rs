//! The search flush thread commits a pending write with no query to force it.

use fondation_protocol::{TurnItem, TurnItemKind};

use crate::FondationStore;

#[test]
fn pending_search_write_is_flushed_without_a_query() {
    let dir = tempfile::tempdir().unwrap();
    let store = FondationStore::open(dir.path()).unwrap();
    let item = |n: u64, text: &str| TurnItem {
        id: format!("i{n}"),
        thread_id: "t1".into(),
        run_id: "r1".into(),
        ordinal: n,
        created_at_ms: 1,
        updated_at_ms: 1,
        kind: TurnItemKind::AssistantMessage {
            text: text.into(),
            streaming: false,
        },
    };
    {
        let mut se = store.search.lock();
        se.last_commit = std::time::Instant::now();
        se.index_item("T", &item(1, "pending words")).unwrap();
        assert!(
            se.dirty,
            "a write inside the interval waits for the flush thread"
        );
    }
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    while store.search.lock().dirty {
        assert!(
            std::time::Instant::now() < deadline,
            "the flush thread never committed"
        );
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
}
