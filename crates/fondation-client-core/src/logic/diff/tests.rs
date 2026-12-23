//! No Swift test pins the diff panel: these cases are written from `SurfaceViews.swift`.

use super::*;

fn file(path: &str, status: &str) -> DiffFileSummary {
    DiffFileSummary {
        path: path.into(),
        status: status.into(),
        added: 2,
        removed: 1,
    }
}

fn state(scope: &str) -> DiffPanelState {
    DiffPanelState {
        scope: scope.into(),
        base: "auto".into(),
        ..Default::default()
    }
}

fn strings(v: &[&str]) -> Vec<String> {
    v.iter().map(|s| s.to_string()).collect()
}

#[test]
fn test_files_by_folder_and_name() {
    for path in [
        "a/Tests/x.swift",
        "FondationKitTests/a.swift",
        "src/__mocks__/a.ts",
        "e2e/a.ts",
        "a/fixtures/x.json",
        "a/b.test.ts",
        "a/b.spec.js",
        "x_test.go",
        "x_test.rs",
        "x_test.py",
        "test_x.py",
        "FooTests.swift",
        "FooTest.swift",
    ] {
        assert!(is_test_file(path), "{path}");
    }
    for path in [
        "src/latest/a.rs",
        "contest.swift.txt",
        "tests",
        "src/testing/a.rs",
    ] {
        assert!(!is_test_file(path), "{path}");
    }
}

#[test]
fn scope_and_base_titles() {
    let title = |scope: &str, base: &str, label: Option<&str>| {
        let s = DiffPanelState {
            base: base.into(),
            base_label: label.map(Into::into),
            ..state(scope)
        };
        let p = diff_panel(vec![], s);
        (p.scope_title, p.base_title, p.target_applies)
    };
    assert_eq!(
        title("turn", "auto", None),
        ("Latest turn".into(), "Automatic".into(), false)
    );
    assert_eq!(title("changes", "auto", Some("main")).1, "main (auto)");
    assert_eq!(title("uncommitted", "auto", Some("main")).1, "main");
    assert_eq!(title("commits", "dev", Some("")).1, "dev");
    assert_eq!(title("other", "auto", None).0, "Changes");
    assert_eq!(diff_scopes().len(), 4);
}

#[test]
fn long_titles_are_clipped() {
    assert_eq!(diff_clip_title("abcde".into(), 5), "abcde");
    assert_eq!(diff_clip_title("abcdef".into(), 5), "abcd…");
}

#[test]
fn totals_count_the_visible_files() {
    let files = vec![
        file("src/a.rs", "added"),
        file("tests/b.rs", "M"),
        file("tests/c.rs", "D"),
    ];
    let s = DiffPanelState {
        hide_tests: true,
        expanded: strings(&["src/a.rs"]),
        viewed: strings(&["src/a.rs"]),
        ..state("changes")
    };
    let p = diff_panel(files.clone(), s.clone());
    assert_eq!((p.added, p.removed, p.hidden_tests), (2, 1, 2));
    assert_eq!(
        p.hidden_tests_title.as_deref(),
        Some("Show 2 hidden test files")
    );
    assert!(p.all_expanded && !p.all_viewed);
    assert_eq!(p.files[0].row_id, "diff-file:src/a.rs");
    assert!(p.placeholder.is_none());
    let all = diff_panel(
        files[..2].to_vec(),
        DiffPanelState {
            hide_tests: false,
            ..s.clone()
        },
    );
    assert_eq!(
        (all.added, all.hidden_tests, all.all_expanded),
        (4, 0, false)
    );
    // Only hidden files: the button to show them, no "No changes".
    let one = diff_panel(files[1..2].to_vec(), s);
    assert_eq!(
        one.hidden_tests_title.as_deref(),
        Some("Show 1 hidden test file")
    );
    assert!(one.placeholder.is_none() && !one.all_expanded);
}

#[test]
fn placeholder_texts() {
    let text = |s: DiffPanelState| diff_panel(vec![], s).placeholder_text.unwrap();
    let loading = |scope| DiffPanelState {
        loading: true,
        load_failed: true,
        ..state(scope)
    };
    assert_eq!(text(loading("turn")), "Loading checkpoint diff...");
    assert_eq!(text(loading("commits")), "Loading commits...");
    assert_eq!(text(loading("changes")), "Loading diff…");
    assert_eq!(
        text(DiffPanelState {
            load_failed: true,
            ..state("turn")
        }),
        "Could not load the diff."
    );
    assert_eq!(
        text(DiffPanelState {
            has_checkpoint: Some(false),
            ..state("turn")
        }),
        "No completed turns yet."
    );
    assert_eq!(text(state("turn")), "No changes in the latest turn");
    assert_eq!(
        text(DiffPanelState {
            has_checkpoint: Some(false),
            ..state("changes")
        }),
        "No changes"
    );
}

#[test]
fn tree_hides_what_is_under_a_collapsed_folder() {
    let files = vec![
        file("b.rs", "M"),
        file("a/x/2.rs", "R"),
        file("a/1.rs", "?"),
        file("a/x/1.rs", "D"),
    ];
    let ids = |collapsed: &[&str]| {
        let s = DiffPanelState {
            collapsed_dirs: strings(collapsed),
            ..state("changes")
        };
        let p = diff_panel(files.clone(), s);
        let rows: Vec<String> = p
            .tree
            .iter()
            .map(|r| format!("{}{}", r.depth, r.id))
            .collect();
        (rows, p.any_dir_open)
    };
    assert_eq!(
        ids(&[]),
        (
            strings(&[
                "0d:a",
                "1f:a/1.rs",
                "1d:a/x",
                "2f:a/x/1.rs",
                "2f:a/x/2.rs",
                "0f:b.rs"
            ]),
            true
        )
    );
    assert_eq!(
        ids(&["a/x"]),
        (strings(&["0d:a", "1f:a/1.rs", "1d:a/x", "0f:b.rs"]), true)
    );
    assert_eq!(ids(&["a"]).0, strings(&["0d:a", "0f:b.rs"]));
    assert!(!ids(&["a", "a/x"]).1);
    assert_eq!(
        diff_panel(files, state("changes")).dirs,
        strings(&["a", "a/x"])
    );
}

#[test]
fn status_symbols() {
    for (status, symbol) in [
        ("added", "plus.square"),
        ("untracked", "plus.square"),
        ("A", "plus.square"),
        ("?", "plus.square"),
        ("deleted", "minus.square"),
        ("D", "minus.square"),
        ("renamed", "arrow.right.square"),
        ("R", "arrow.right.square"),
        ("modified", "circle.square"),
    ] {
        assert_eq!(files::status_icon(status).symbol, symbol);
    }
}

const JSON: &str = r#"[{"path":"a.rs","status":"modified","added":2,"removed":2,"hunks":[{"header":"@@ -1,4 +1,4 @@","lines":[
 {"kind":"context","old_line":1,"new_line":1,"content":"one"},
 {"kind":"del","old_line":2,"new_line":null,"content":"two"},
 {"kind":"del","old_line":3,"new_line":null,"content":"three"},
 {"kind":"add","old_line":null,"new_line":2,"content":"deux"},
 {"kind":"del","old_line":4,"new_line":null,"content":""},
 {"kind":"add","old_line":null,"new_line":3,"content":"quatre"}]}]}]"#;

#[test]
fn split_rows_pair_deleted_and_added_lines() {
    let doc = DiffDocument::parse(JSON.into()).unwrap();
    assert_eq!(doc.files()[0].path, "a.rs");
    let hunks = doc.rows("a.rs".into(), true);
    let text = |c: &Option<DiffCell>| c.as_ref().map(|c| c.text.clone());
    let rows: Vec<_> = hunks[0]
        .rows
        .iter()
        .map(|r| (text(&r.left), text(&r.right)))
        .collect();
    let s = |v: &str| Some(v.to_string());
    assert_eq!(
        rows,
        [
            (s("one"), s("one")),
            (s("two"), s("deux")),
            (s("three"), None),
            (s(""), s("quatre")),
        ]
    );
    assert_eq!(hunks[0].rows[1].right.as_ref().unwrap().key, "a.rs#0#1#R");
    let stacked = doc.rows("a.rs".into(), false);
    assert_eq!(stacked[0].rows.len(), 6);
    assert_eq!(stacked[0].rows[4].left.as_ref().unwrap().key, "a.rs#0#4");
    assert!(doc.rows("none".into(), false).is_empty());
    assert!(DiffDocument::parse("{}".into()).is_err());
}

#[test]
fn line_comment_quotes_the_line() {
    let cell = |kind, old, new, text: &str| DiffCell {
        kind,
        old_line: old,
        new_line: new,
        text: text.into(),
        key: "k".into(),
    };
    let block = |c, t: &str| diff_line_comment("a.rs".into(), c, t.into()).map(|c| c.block);
    let added = cell(DiffLineType::Added, None, Some(7), "let x;");
    assert_eq!(
        block(added.clone(), " why? \n").unwrap(),
        "Comment on `a.rs:7`:\n```\nlet x;\n```\nwhy?"
    );
    let deleted = cell(DiffLineType::Deleted, Some(3), None, "");
    assert_eq!(
        block(deleted, "x").unwrap(),
        "Comment on `a.rs:3` (deleted):\nx"
    );
    let nowhere = cell(DiffLineType::Context, None, None, "");
    assert_eq!(block(nowhere, "x").unwrap(), "Comment on `a.rs`:\nx");
    assert_eq!(block(added, " \n"), None);
}

#[test]
fn file_comment_is_a_message() {
    assert_eq!(
        diff_file_comment("a".into(), " ok ".into()).unwrap(),
        "Review on `a`:  ok "
    );
    assert_eq!(diff_file_comment("a".into(), "  ".into()), None);
}

#[test]
fn marks_and_expansion() {
    let paths = strings(&["a", "b", "c"]);
    let viewed = strings(&["b"]);
    assert_eq!(
        diff_files_to_mark(paths.clone(), viewed.clone(), true),
        ["a", "c"]
    );
    assert_eq!(
        diff_files_to_mark(paths.clone(), viewed.clone(), false),
        ["b"]
    );
    assert_eq!(
        diff_expanded_after_load(viewed.clone(), paths.clone(), true),
        ["b", "a", "c"]
    );
    assert_eq!(diff_expanded_after_load(viewed, paths, false), ["b"]);
}

#[test]
fn query_of_the_panel() {
    let q = |base_ref: Option<&str>| {
        let items = diff_query("turn".into(), "auto".into(), true, base_ref.map(Into::into));
        items
            .iter()
            .map(|i| format!("{}={}", i.name, i.value))
            .collect::<Vec<_>>()
            .join("&")
    };
    assert_eq!(q(None), "scope=turn&base=auto&ignore_ws=true");
    assert_eq!(q(Some("main")), "base=main");
}
