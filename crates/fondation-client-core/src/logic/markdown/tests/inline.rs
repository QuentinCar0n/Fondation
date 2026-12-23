use super::super::inline::{Run, parse as runs};
use super::super::links::*;
use super::super::selection::markdown_selection;
use super::*;

/// The runs written back in a small notation: `b`, `i`, `s`, `c` for the styles.
fn show(s: &str) -> String {
    let one = |r: Run| {
        let st = &r.style;
        let mut marks = String::new();
        for (on, m) in [
            (st.bold, 'b'),
            (st.italic, 'i'),
            (st.strike, 's'),
            (st.code, 'c'),
        ] {
            if on {
                marks.push(m);
            }
        }
        if let Some(l) = &st.link {
            marks.push_str(&format!("@{l}"));
        }
        if let Some(l) = &st.image {
            marks.push_str(&format!("!{l}"));
        }
        if marks.is_empty() {
            r.text
        } else {
            format!("<{marks}:{}>", r.text)
        }
    };
    runs(s).into_iter().map(one).collect()
}

#[test]
fn emphasis_as_common_mark() {
    for (md, out) in [
        ("**bold** *it* ~~no~~ `x`", "<b:bold> <i:it> <s:no> <c:x>"),
        ("***both***", "<bi:both>"),
        ("**a *b* c**", "<b:a ><bi:b><b: c>"),
        ("*a **b***", "<i:a ><bi:b>"),
        ("a * b * c", "a * b * c"),
        ("snake_case_name and _it_", "snake_case_name and <i:it>"),
        ("foo*bar*", "foo<i:bar>"),
        ("**a*", "*<i:a>"),
        ("*a**", "<i:a>*"),
        ("**not closed", "**not closed"),
        ("*foo**bar*", "<i:foo**bar>"),
        ("*foo**bar**baz*", "<i:foo><bi:bar><i:baz>"),
        ("~one~ ~~~three~~~", "<s:one> ~~~three~~~"),
        ("~a~~", "~a~~"),
        ("\"*a*\"", "\"<i:a>\""),
        ("**«a»**b", "**«a»**b"),
        ("__a__ _b_c", "<b:a> _b_c"),
    ] {
        assert_eq!(show(md), out, "{md}");
    }
}

#[test]
fn code_escapes_and_entities() {
    for (md, out) in [
        ("`a*b*`", "<c:a*b*>"),
        ("``a`b``", "<c:a`b>"),
        ("` `` `", "<c:``>"),
        ("`  `", "<c:  >"),
        ("`open", "`open"),
        ("``a`", "``a`"),
        (r"\*a\* \q \\", r"*a* \q \"),
        ("&amp; &copy; &#65; &#x42; &nope; &", "& © A B &nope; &"),
        ("*a `*` b*", "<i:a ><ic:*><i: b>"),
        ("a <br> <b class=\"x\">c</b>", "a <br> <b class=\"x\">c</b>"),
        ("1 < 2 > 0", "1 < 2 > 0"),
        ("  keeps   spaces  ", "  keeps   spaces  "),
    ] {
        assert_eq!(show(md), out, "{md}");
    }
}

#[test]
fn links_and_images() {
    for (md, out) in [
        ("[a](b)", "<@b:a>"),
        ("[a **b**](c \"t\") d", "<@c:a ><b@c:b> d"),
        ("[a](<my file.md>)", "<@my file.md:a>"),
        ("[a](my file.md)", "[a](my file.md)"),
        ("[a](b(c)d)", "<@b(c)d:a>"),
        ("[a](b\\)c&amp;)", "<@b)c&:a>"),
        ("[a] [b][c]", "[a] [b][c]"),
        ("[a]()", "a"),
        ("[a [b](c)](d)", "[a <@c:b>](d)"),
        ("x ![alt](i.png) y", "x <!i.png:alt> y"),
        ("[![alt](i.png)](u)", "<@u!i.png:alt>"),
        ("*[a*](b)", "*<@b:a*>"),
        ("**[a](b)**", "<b@b:a>"),
        (
            "<https://a.b/c> <me@a.b>",
            "<@https://a.b/c:https://a.b/c> <@mailto:me@a.b:me@a.b>",
        ),
    ] {
        assert_eq!(show(md), out, "{md}");
    }
}

#[test]
fn bare_addresses_are_links() {
    for (md, out) in [
        ("see https://a.b/c.", "see <@https://a.b/c:https://a.b/c>."),
        (
            "(http://localhost:3000/x)",
            "(<@http://localhost:3000/x:http://localhost:3000/x>)",
        ),
        (
            "https://a.b/x_(y)",
            "<@https://a.b/x_(y):https://a.b/x_(y)>",
        ),
        ("**https://a.b**", "<b@https://a.b:https://a.b>"),
        ("www.a.b, x", "<@http://www.a.b:www.a.b>, x"),
        ("awww.a.b", "awww.a.b"),
        (
            "write to first_last@a.b.",
            "write to <@mailto:first_last@a.b:first_last@a.b>.",
        ),
        ("a@b", "a@b"),
        ("file://x and xhttps://a.b", "file://x and xhttps://a.b"),
        ("é@a.b", "é@a.b"),
        ("[https://a.b](c)", "<@c:https://a.b>"),
        ("https://", "https://"),
    ] {
        assert_eq!(show(md), out, "{md}");
    }
}

#[test]
fn hostile_text_stays_fast() {
    let start = std::time::Instant::now();
    for unit in [
        "*a ", "**a* ", "[", "![", "`", "<", "_a_*", "&", "[a](", "a@", "~a ~~", "\\", "*a_",
    ] {
        runs(&unit.repeat(50_000 / unit.len()));
    }
    // Backtick runs of growing length, none closed.
    let ticks: String = (1..300).map(|n| format!("{} ", "`".repeat(n))).collect();
    runs(&ticks);
    assert!(start.elapsed().as_secs() < 20, "{:?}", start.elapsed());
}

fn options() -> MarkdownOptions {
    let skill = |name: &str, path: &str| MarkdownSkill {
        name: name.into(),
        path: path.into(),
    };
    MarkdownOptions {
        render_math: false,
        skills: vec![
            skill("test", "/s/test.md"),
            skill("test-all", ""),
            skill("web", "https://x"),
        ],
        models: vec![MarkdownModel {
            instance_id: "claude".into(),
            provider_label: "Claude".into(),
            model_id: "opus".into(),
            label: "Opus 5.5".into(),
        }],
        link_models: true,
    }
}

fn targets(md: &str) -> Vec<(String, MarkdownLinkTarget)> {
    let text = markdown_inline(md.into(), options());
    let units: Vec<u16> = text.text.encode_utf16().collect();
    let slice =
        |s: &MarkdownSpan| String::from_utf16_lossy(&units[s.start as usize..s.end as usize]);
    let link = |s: &MarkdownSpan| Some((slice(s), s.link.clone()?.target));
    text.spans.iter().filter_map(link).collect()
}

fn target(url: &str) -> MarkdownLinkTarget {
    super::super::links::target(url, &Names::new(options().skills, options().models))
}

#[test]
fn only_safe_links_open() {
    use MarkdownLinkTarget as T;
    let file = |p: &str| T::File { path: p.into() };
    assert_eq!(target("src/a%20b.rs"), file("src/a b.rs"));
    assert_eq!(target("/abs/a.rs#L3"), file("/abs/a.rs#L3"));
    assert_eq!(
        target("file:///tmp/My%20Shot.png"),
        file("/tmp/My Shot.png")
    );
    assert_eq!(target("100%.txt"), file("100%.txt"));
    assert_eq!(target("HTTPS://a.b"), T::Web { loopback: false });
    for local in [
        "http://localhost:80/x",
        "http://127.0.0.1",
        "http://[::1]:3/",
        "https://app.localhost",
    ] {
        assert_eq!(target(local), T::Web { loopback: true }, "{local}");
    }
    assert_eq!(target("mailto:a@b.c"), T::Mail);
    let thread = T::Thread {
        thread_id: "thr_1".into(),
    };
    assert_eq!(target("fondation://thread/thr_1?message=x"), thread);
    for refused in [
        "#anchor",
        "http:///x",
        "fondation://auth/x",
        "fondation://pair?code=1",
        "fondation://share",
        "fondation://thread",
        "javascript:alert(1)",
        "data:text/html,x",
        "tel:1",
        "other-app://x",
        "",
    ] {
        assert_eq!(target(refused), T::Refused, "{refused}");
    }
}

#[test]
fn skills_and_models_become_links() {
    use MarkdownLinkTarget as T;
    let skill = |name: &str, path: Option<&str>| {
        let target = T::Skill {
            name: name.into(),
            instructions_path: path.map(Into::into),
        };
        (format!("${name}"), target)
    };
    assert_eq!(
        targets("$test then $test-all, x$test `$test` $testing $$test $web."),
        [
            skill("test", Some("/s/test.md")),
            skill("test-all", None),
            skill("web", None)
        ]
    );
    assert_eq!(
        targets("[$test](a.md)"),
        [(
            "$test".into(),
            T::File {
                path: "a.md".into()
            }
        )]
    );
    let model = |source: &str, label: &str, provider: &str| {
        let target = T::Model {
            source: source.into(),
            label: label.into(),
            provider_label: provider.into(),
        };
        (label.to_string(), target)
    };
    assert_eq!(
        targets("👋 use model:claude/opus. Or model:x/y-1, not /model:a/b nor `model:a/b`"),
        [
            model("model:claude/opus", "Opus 5.5", "Claude"),
            model("model:x/y-1", "y-1", "x")
        ]
    );
    // The Mac leaves the text.
    let mac = markdown_inline("model:claude/opus".into(), MarkdownOptions::default());
    assert_eq!(
        (mac.text.as_str(), mac.spans.len()),
        ("model:claude/opus", 0)
    );
}

#[test]
fn replaced_parts_keep_the_rest() {
    let t = markdown_inline("**a model:claude/opus b** $test".into(), options());
    assert_eq!(t.text, "a Opus 5.5 b $test");
    let spans: Vec<_> = t.spans.iter().map(|s| (s.start, s.end, s.bold)).collect();
    assert_eq!(
        spans,
        [(0, 2, true), (2, 10, true), (10, 12, true), (13, 18, false)]
    );
}

#[test]
fn offsets_are_utf16_units() {
    let t = markdown_inline("👨‍👩‍👧 é **b**".into(), MarkdownOptions::default());
    let span = &t.spans[0];
    assert_eq!((span.start, span.end), (11, 12));
}

#[test]
fn menus_of_links() {
    let titles = |url: &str, title: Option<&str>| {
        let link = MarkdownLink {
            url: url.into(),
            target: target(url),
        };
        let menu = markdown_link_menu(link, title.map(Into::into));
        let items = menu.items.iter().map(|i| {
            let mark = if i.enabled { "" } else { " (off)" };
            format!("{}{mark}", i.title)
        });
        format!("{}: {}", menu.title, items.collect::<Vec<_>>().join(", "))
    };
    let model = super::super::links::model_url("model:claude/opus");
    for (url, title, menu) in [
        (
            model.as_str(),
            None,
            "Opus 5.5: Copy model reference, Share model reference",
        ),
        (
            "fondation-skill:test",
            None,
            "test: View instructions, Copy skill",
        ),
        (
            "fondation-skill:web",
            None,
            "web: View instructions (off), Copy skill",
        ),
        (
            "fondation://thread/t",
            Some("Fix it"),
            "Fix it: Open thread, Copy link",
        ),
        (
            "fondation://thread/t",
            Some(""),
            "Thread: Open thread, Copy link",
        ),
        (
            "http://localhost:1",
            None,
            "http://localhost:1: Open on this device, Copy link",
        ),
        (
            "https://a.b",
            None,
            "https://a.b: Open link, Copy link, Share link",
        ),
        (
            "tel:1",
            None,
            "tel:1: Open link (off), Copy link, Share link",
        ),
        (
            "a/b.rs",
            None,
            "a/b.rs: Copy full path, Copy relative path, Open in file viewer, Save or share",
        ),
        (
            "b.PNG",
            None,
            "b.PNG: Copy full path, Copy relative path, Open in file viewer, Save image, Share",
        ),
        (
            "b.mov",
            None,
            "b.mov: Copy full path, Copy relative path, Open in file viewer, Save video, Share",
        ),
    ] {
        assert_eq!(titles(url, title), menu);
    }
    let names = |items: Vec<MarkdownMenuItem>| {
        items
            .into_iter()
            .map(|i| i.title)
            .collect::<Vec<_>>()
            .join(", ")
    };
    let mac = markdown_file_menu("a.svg#L2".into());
    assert_eq!(mac.title, "File options for a.svg#L2");
    assert_eq!(
        names(mac.items),
        "Preview media, Open, Open diff, Open in integrated browser, Reveal in Finder, Download, \
         Copy relative path, Copy full path"
    );
    assert_eq!(
        names(markdown_media_menu(false, false)),
        "Copy URL, Save image, Copy image"
    );
    assert_eq!(
        names(markdown_media_menu(true, true)),
        "Copy full path, Copy relative path, Open in file viewer, Save video"
    );
}

#[test]
fn selection_copies_as_markdown() {
    let text = markdown_inline(
        "é **bold** *it* `c` [l](u.md) ![a](i.png) model:claude/opus end".into(),
        options(),
    );
    let all = text.text.encode_utf16().count() as u32;
    let s = markdown_selection(text.clone(), 0, all, false);
    assert_eq!(
        s.markdown,
        "é **bold** *it* `c` [l](u.md) ![a](i.png) model:claude/opus end"
    );
    assert_eq!(s.image_urls, ["i.png"]);
    assert_eq!(s.copy_images_title.as_deref(), Some("Copy Image URL"));
    assert!(!s.can_select_all && !s.too_long_to_cite);
    // Part of the bold word, and what follows it.
    let part = markdown_selection(text.clone(), 4, 9, false);
    assert_eq!(
        (part.text.as_str(), part.markdown.as_str()),
        ("ld it", "**ld** *it*")
    );
    assert!(part.can_select_all && part.from_here.starts_with("ld it"));
    let title = markdown_selection(text, 0, 1, true);
    assert_eq!(title.markdown, "**é**");
    let long = markdown_inline("x".repeat(8_001), MarkdownOptions::default());
    assert!(markdown_selection(long.clone(), 0, 8_001, false).too_long_to_cite);
    assert!(!markdown_selection(long, 0, 8_000, false).too_long_to_cite);
}
