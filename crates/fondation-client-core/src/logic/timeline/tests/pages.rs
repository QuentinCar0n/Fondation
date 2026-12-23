use super::super::page::Window;
use super::*;

/// A page of plain replies with these ordinals, updated at `at`.
fn page(ordinals: &[u64], at: i64, has_earlier: bool) -> Page {
    let one = |o: &u64| {
        item_value(
            &format!("i{o}"),
            "r",
            *o,
            at,
            json!({ "type": "reasoning" }),
        )
    };
    let items: Vec<Value> = ordinals.iter().map(one).collect();
    let json = json!({ "thread": thread_value(json!({ "kind": "idle" })), "items": items,
        "has_earlier": has_earlier, "total_items": 100 });
    Page::read(&json.to_string()).unwrap()
}

fn held(w: &Window) -> Vec<(u64, i64)> {
    w.items
        .iter()
        .map(|i| (i.ordinal, i.updated_at_ms))
        .collect()
}

fn window(ordinals: &[u64], at: i64) -> Window {
    let mut w = Window::default();
    w.refresh(page(ordinals, at, ordinals[0] > 1), true);
    w
}

#[test]
fn a_page_skips_the_items_it_cannot_read() {
    let good = item_value("a", "r", 1, 0, json!({ "type": "reasoning" }));
    let bad = json!({ "id": "b", "kind": { "type": "reasoning" } });
    let wrong = item_value("c", "r", 3, 0, json!({ "type": "reasoning", "text": 5 }));
    let later = item_value("d", "r", 4, 0, json!({ "type": "of_tomorrow", "x": [1] }));
    let json = page_json(json!({ "kind": "idle" }), &[good, bad, wrong, later]);
    let p = Page::read(&json).unwrap();
    assert_eq!((p.items.len(), p.skipped), (2, 2));
}

#[test]
fn a_refresh_keeps_what_the_stream_updated_and_older_windows() {
    let mut w = window(&[1, 2, 10, 11, 12], 5);
    w.upsert(read(&item_value(
        "i12",
        "r",
        12,
        9,
        json!({ "type": "reasoning" }),
    )));
    w.upsert(read(&item_value(
        "i13",
        "r",
        13,
        9,
        json!({ "type": "reasoning" }),
    )));
    w.refresh(page(&[10, 11, 12], 7, true), false);
    assert_eq!(
        held(&w),
        [(1, 5), (2, 5), (10, 7), (11, 7), (12, 9), (13, 9)]
    );
    assert_eq!((w.has_earlier, w.gap_before_ordinal), (false, None));
    // The offline copy has nothing newer, but its older items stay.
    let mut w = window(&[8, 9, 10], 50);
    w.refresh(page(&[9, 10], 7, true), true);
    assert_eq!(held(&w), [(8, 50), (9, 7), (10, 7)]);
    assert_eq!((w.has_earlier, w.gap_before_ordinal), (true, Some(8)));
}

#[test]
fn an_earlier_window_never_duplicates() {
    let mut w = window(&[10, 11], 5);
    w.merge_earlier(page(&[8, 9, 10], 1, true));
    w.merge_earlier(page(&[8, 9, 10], 1, true));
    assert_eq!(held(&w), [(8, 1), (9, 1), (10, 5), (11, 5)]);
    assert!(w.has_earlier);
    w.merge_earlier(page(&[1, 2], 1, false));
    assert!(!w.has_earlier);
}

#[test]
fn a_far_window_wins_and_leaves_a_gap() {
    let mut w = window(&[50, 51], 5);
    w.merge_window(page(&[10, 11, 50], 9, true));
    assert_eq!(held(&w), [(10, 9), (11, 9), (50, 9), (51, 5)]);
    assert_eq!((w.has_earlier, w.gap_before_ordinal), (true, Some(10)));
}

#[test]
fn the_stream_replaces_inserts_and_refuses() {
    let mut w = window(&[1, 2, 4], 5);
    let at = |id: &str, o, at| read(&item_value(id, "r", o, at, json!({ "type": "reasoning" })));
    assert!(!w.upsert(at("i2", 2, 4)), "older than what is here");
    assert!(w.upsert(at("i2", 2, 6)));
    assert!(w.upsert(at("i3", 3, 6)));
    assert!(w.upsert(at("i0", 0, 6)));
    assert_eq!(held(&w), [(0, 6), (1, 5), (2, 6), (3, 6), (4, 5)]);
    w.truncate(3, 2);
    assert_eq!((held(&w).len(), w.total_items), (3, 98));
}

#[test]
fn load_requests() {
    let request = |load| {
        let r = timeline_load_request("t1".into(), load);
        assert_eq!(r.path, "/api/threads/t1");
        (r.before_ordinal, r.limit)
    };
    assert_eq!(request(TimelineLoad::Recent), (None, None));
    assert_eq!(
        request(TimelineLoad::Earlier { before: 40 }),
        (Some(40), Some(80))
    );
    assert_eq!(
        request(TimelineLoad::Around { ordinal: 40 }),
        (Some(51), Some(20))
    );
    assert_eq!(
        request(TimelineLoad::Skipped {
            after: 10,
            before: 41
        }),
        (Some(41), Some(30))
    );
    assert_eq!(
        request(TimelineLoad::Skipped {
            after: 10,
            before: 900
        }),
        (Some(900), Some(200))
    );
    let l = timeline_limits();
    assert_eq!(
        (
            l.earlier_page,
            l.preload_page,
            l.cached_items,
            l.threads_page
        ),
        (80, 60, 120, 500)
    );
}

#[test]
fn edit_from_here() {
    let r = edit_from_here_request("t1".into(), 7, true);
    assert_eq!(r.path, "/api/threads/t1/edit-from-here");
    assert_eq!(
        serde_json::from_str::<Value>(&r.body_json).unwrap(),
        json!({ "ordinal": 7, "revert_files": true })
    );
    let result = |status, body: &str| edit_from_here_result(status, body.into());
    let done = result(200, r#"{"truncated":true,"removed_items":3}"#).unwrap();
    assert!(done.truncated && !done.reverted && done.removed_items == 3);
    assert_eq!((result(409, "{}"), result(422, "{}")), (None, None));
}
