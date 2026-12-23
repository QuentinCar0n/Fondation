use super::super::minimap::{collapsed, entry, first_line, sample};
use super::*;

// TimelineMinimapPreviewTests

#[test]
fn collapsed_joins_lines_and_strips_markdown() {
    let text = "## fix the privacy policy\n\n  and **then**   ship `it`\n";
    assert_eq!(
        collapsed(text, 240),
        "fix the privacy policy and then ship it"
    );
    assert_eq!(first_line("\n  # Hello `you`\nmore"), "Hello you");
    assert_eq!(first_line(&"x".repeat(200)).len(), 120);
}

#[test]
fn collapsed_respects_limit() {
    assert_eq!(collapsed(&"word ".repeat(200), 20).len(), 20);
    assert_eq!(collapsed("", 20), "");
}

#[test]
fn accessibility_text_names_the_kind() {
    let say =
        |kind, preview: &str| entry("a".into(), kind, preview.into(), None).accessibility_label;
    assert_eq!(
        say(MinimapKind::User, "fix the privacy policy"),
        "Your message: fix the privacy policy"
    );
    assert_eq!(say(MinimapKind::Assistant, "Done."), "Reply: Done.");
    assert_eq!(say(MinimapKind::Attention, "x"), "Needs your attention: x");
    assert_eq!(say(MinimapKind::Error, "x"), "Error: x");
    assert_eq!(say(MinimapKind::Work, ""), "Untitled");
}

#[test]
fn a_sample_keeps_the_messages_of_the_user() {
    use MinimapKind::{Assistant as A, User as U};
    assert_eq!(sample(&[A, U, A], 3), [0, 1, 2]);
    assert_eq!(sample(&[A, U, A, A, U, A], 4), [0, 1, 3, 4]);
    assert_eq!(sample(&[U; 6], 3), [0, 2, 4]);
    assert_eq!(sample(&[A; 6], 3), [0, 2, 4]);
}

fn ticks(kinds: &[MinimapKind]) -> Vec<MinimapEntry> {
    let tick = |(i, k): (usize, &MinimapKind)| entry(format!("e{i}"), *k, "x".into(), None);
    kinds.iter().enumerate().map(tick).collect()
}

#[test]
fn the_band_covers_the_rows_on_screen() {
    use MinimapKind::{Assistant as A, User as U};
    let kinds = [U, A, A, U, A, A];
    let layout = |visible: &[&str], h| minimap_layout(ticks(&kinds), strings(visible), h);
    let all = layout(&["e1", "e2"], None);
    assert_eq!((all.pitch, all.shown.len()), (7.0, 6));
    assert_eq!(
        all.band,
        Some(MinimapBand {
            top: 7.0,
            height: 14.0
        })
    );
    assert_eq!(all.visible, Some(MinimapRange { first: 1, last: 2 }));
    assert_eq!(layout(&[], None).band, None);
    // Room for 2 ticks of 3 points: the two messages. The rows on screen have no tick.
    let small = layout(&["e1", "e2"], Some(58.0));
    assert_eq!((small.pitch, small.shown.clone()), (3.0, vec![0, 3]));
    assert_eq!(
        small.band,
        Some(MinimapBand {
            top: 1.5,
            height: 3.0
        })
    );
}

#[test]
fn chevrons_go_from_message_to_message() {
    use MinimapKind::{Assistant as A, User as U};
    let step = |forward, visible, current| {
        minimap_step(ticks(&[U, A, U, A, U]), forward, visible, current)
    };
    let on_screen = Some(MinimapRange { first: 2, last: 3 });
    assert_eq!(
        (step(false, on_screen, None), step(true, on_screen, None)),
        (Some(0), Some(4))
    );
    assert_eq!(
        (step(false, None, Some(4)), step(true, None, Some(4))),
        (Some(2), None)
    );
    assert_eq!(
        (step(false, None, None), step(true, None, None)),
        (Some(4), Some(0))
    );
    assert_eq!(minimap_index(15.0, 7.0, 3), Some(2));
    assert_eq!(
        (minimap_index(-4.0, 7.0, 3), minimap_index(90.0, 7.0, 3)),
        (Some(0), Some(2))
    );
    assert_eq!(minimap_index(1.0, 7.0, 0), None);
}

#[test]
fn only_the_reader_moving_up_lets_go() {
    let g = |offset, height| ScrollGeometry {
        offset,
        height,
        container: 500.0,
    };
    let next = |following, old, new, user| {
        let f = timeline_follow(following, old, new, user);
        (f.follow, f.repin)
    };
    let end = g(500.0, 1000.0);
    assert_eq!(
        next(true, end, g(500.0, 1100.0), false),
        (true, true),
        "growth below"
    );
    assert_eq!(next(true, end, end, true), (true, false));
    assert_eq!(
        next(true, end, g(300.0, 1000.0), true),
        (false, false),
        "the reader went up"
    );
    assert_eq!(
        next(true, end, g(300.0, 1000.0), false),
        (true, true),
        "the view moved by itself"
    );
    assert_eq!(
        next(true, end, g(300.0, 800.0), true),
        (true, false),
        "the content shrank"
    );
    assert_eq!(
        next(true, end, g(450.0, 1000.0), true),
        (true, false),
        "within 60 points"
    );
    assert_eq!(
        next(false, g(0.0, 1000.0), g(100.0, 1000.0), true),
        (false, false)
    );
    assert_eq!(
        next(false, g(0.0, 1000.0), g(450.0, 1000.0), true),
        (true, false)
    );
}

// ThreadScrollPositionTests

const BASE: &str = "http://127.0.0.1:7433";

fn saved(row: &str, item: &str, ordinal: u64) -> ThreadScrollPosition {
    ThreadScrollPosition {
        thread_id: "t1".into(),
        base_url: BASE.into(),
        row_id: row.into(),
        item_id: Some(item.into()),
        ordinal: Some(ordinal),
        offset: 40.0,
        at_end: false,
        saved_at_ms: 1,
    }
}

#[test]
fn restore_triggers() {
    use ScrollRestoreTrigger as T;
    let trigger =
        |unclean, end: Option<i64>| scroll_restore_trigger(unclean, end, 10_000_000, 600_000);
    assert_eq!(trigger(true, None), Some(T::Crash));
    assert_eq!(trigger(false, Some(9_880_000)), Some(T::Evicted));
    assert_eq!(trigger(false, None), None);
    assert_eq!(trigger(false, Some(6_400_000)), None);
    assert_eq!(
        trigger(false, Some(10_060_000)),
        None,
        "the clock went back"
    );
}

fn restore_page(
    has_earlier: bool,
    from_cache: bool,
    waited_ms: i64,
    earlier_loads: u32,
) -> ScrollRestorePage {
    let row = |id: &str, items: &[&str]| ScrollRow {
        id: id.into(),
        item_ids: strings(items),
    };
    ScrollRestorePage {
        rows: vec![
            row("i3", &["i3"]),
            row("work_r1_i4", &["i4", "i5"]),
            row("i6", &["i6"]),
        ],
        first_ordinal: Some(30),
        has_earlier,
        from_cache,
        waited_ms,
        earlier_loads,
    }
}

#[test]
fn restore_plans() {
    use ScrollRestorePlan as P;
    let row = |id: &str| P::Row {
        id: id.into(),
        offset: 40.0,
    };
    let old = || saved("old", "old", 10);
    let plan = scroll_restore_plan;
    assert_eq!(
        plan(saved("i6", "i6", 50), restore_page(true, true, 0, 0)),
        row("i6")
    );
    assert_eq!(
        plan(
            saved("work_r1_i5", "i5", 50),
            restore_page(false, false, 0, 0)
        ),
        row("work_r1_i4")
    );
    let end = ThreadScrollPosition {
        at_end: true,
        ..saved("i6", "i6", 50)
    };
    assert_eq!(plan(end, restore_page(false, false, 0, 0)), P::Bottom);
    assert_eq!(plan(old(), restore_page(true, true, 1_000, 0)), P::Wait);
    assert_eq!(
        plan(old(), restore_page(true, true, 5_000, 0)),
        P::LoadEarlier
    );
    assert_eq!(plan(old(), restore_page(true, false, 0, 0)), P::LoadEarlier);
    assert_eq!(plan(old(), restore_page(true, false, 0, 5)), P::Bottom);
    assert_eq!(plan(old(), restore_page(false, false, 0, 0)), P::Bottom);
    assert_eq!(
        plan(saved("gone", "gone", 40), restore_page(true, false, 0, 0)),
        P::Bottom
    );
}

fn at(offset: f64) -> ThreadScrollPosition {
    ThreadScrollPosition {
        offset,
        ..saved("r5", "i5", 50)
    }
}

fn offset(s: &ThreadScrollPositions, base: &str) -> Option<f64> {
    s.position("t1".into(), base.into()).map(|p| p.offset)
}

#[test]
fn notes_are_written_on_flush_and_survive_a_new_instance() {
    let s = ThreadScrollPositions::new(None);
    for o in [10.0, 20.0, 30.0] {
        assert!(s.note(at(o), 0));
    }
    assert_eq!(offset(&s, BASE), Some(30.0));
    let json = s.flush().unwrap();
    assert!(json.contains("\"baseURL\"") && json.contains("\"savedAtMs\""));
    let again = ThreadScrollPositions::new(Some(json));
    assert_eq!(
        (offset(&again, BASE), offset(&again, "http://other:1")),
        (Some(30.0), None)
    );
    assert_eq!(
        offset(&ThreadScrollPositions::new(Some("junk".into())), BASE),
        None
    );
    assert!(again.forget("t1".into(), BASE.into()).is_some());
    assert!(again.forget("t1".into(), BASE.into()).is_none());
}

#[test]
fn same_place_does_not_write_again() {
    let s = ThreadScrollPositions::new(None);
    s.note(at(10.0), 0);
    assert!(s.flush().is_some());
    assert!(!s.note(at(10.4), 0));
    assert_eq!(s.flush(), None);
}

#[test]
fn oldest_threads_are_dropped_past_the_cap() {
    let s = ThreadScrollPositions::with_capacity(None, 3);
    for i in 0..5 {
        s.note(
            ThreadScrollPosition {
                thread_id: format!("t{i}"),
                saved_at_ms: i,
                ..at(1.0)
            },
            0,
        );
    }
    let again = ThreadScrollPositions::new(s.flush());
    let kept: Vec<bool> = (0..5)
        .map(|i| again.position(format!("t{i}"), BASE.into()).is_some())
        .collect();
    assert_eq!(kept, [false, false, true, true, true]);
}

#[test]
fn armed_thread_keeps_its_saved_position_until_restored() {
    let s = ThreadScrollPositions::new(None);
    s.note(at(40.0), 0);
    s.flush();
    s.arm("t1".into(), 0);
    s.note(
        ThreadScrollPosition {
            row_id: "r9".into(),
            at_end: true,
            ..at(0.0)
        },
        0,
    );
    let target = |t: &str| s.restore_target(t.into(), BASE.into(), 0).map(|p| p.row_id);
    assert_eq!((target("t1").as_deref(), target("t2")), (Some("r5"), None));
    s.finish_restore("t1".into());
    assert_eq!(target("t1"), None);
    s.note(
        ThreadScrollPosition {
            row_id: "r6".into(),
            ..at(5.0)
        },
        0,
    );
    assert_eq!(s.position("t1".into(), BASE.into()).unwrap().row_id, "r6");
}

#[test]
fn arming_expires() {
    let s = ThreadScrollPositions::new(None);
    s.arm("t1".into(), 0);
    assert!(s.armed("t1", 30_000));
    assert!(!s.armed("t1", 30_001));
}

#[test]
fn position_at_the_end_restores_nothing_and_disarms() {
    let s = ThreadScrollPositions::new(None);
    s.note(
        ThreadScrollPosition {
            at_end: true,
            ..at(0.0)
        },
        0,
    );
    s.arm("t1".into(), 0);
    assert_eq!(s.restore_target("t1".into(), BASE.into(), 0), None);
    assert!(!s.armed("t1", 0));
}

// ThreadScrollMemoryTests

#[test]
fn a_computer_keeps_the_newest_fifty_threads() {
    let s = ThreadScrollPositions::for_desktop(None);
    for i in 0..55 {
        let p = ThreadScrollPosition {
            thread_id: format!("t{i}"),
            saved_at_ms: i,
            ..at(1.0)
        };
        s.note(p, 0);
    }
    let again = ThreadScrollPositions::for_desktop(s.flush());
    let kept = |i: i64| again.position(format!("t{i}"), BASE.into()).is_some();
    assert!(!kept(4) && kept(5) && kept(54));
    // A clean quit arms nothing; a thread never scrolled has nothing to restore.
    let target = |t: &str| again.restore_target(t.into(), BASE.into(), 0);
    assert_eq!(target("t9"), None);
    again.arm("never".into(), 0);
    assert_eq!(target("never"), None);
    again.arm("t9".into(), 0);
    assert!(target("t9").is_some());
}
