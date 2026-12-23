use super::super::incremental::IncrementalParse;
use super::super::parser::{ListItem, NumberedItem, parse_image};
use super::super::table::*;
use super::*;

/// Replies as the agents write them (`MarkdownIncrementalTests.samples`).
const SAMPLES: [&str; 6] = [
    r#"Here is the plan. First **read** the `store`, then fix it.

1. Measure the stream.
   - with the probe
   - and `sample`
2. Parse only the tail.
  continued line of item two
3. Done.

```rust
fn main() {

    let x = vec![1, 2, 3];
}
```
| Col | Left | Right |
|:--|:-:|--:|
| a | b | c |
| d | e |
After the table, a paragraph
that wraps.

$$
E = mc^2
\int_0^1 x dx
$$
$$a^2 + b^2 = c^2$$

> Quoted line
> > nested quote
> back

- [ ] todo
- [x] done
  - nested bullet
* star bullet
![diagram](https://example.com/d.png)
### Heading three
::not-a-template
| not | a table
last line without newline"#,
    "Line one\r\nLine two\r\n\r\n- a\r\n- b\r\n```\r\ncode\r\n```\r\n",
    "```swift\nlet open = true\n// fence never closed",
    "Résumé 🚀 ünïcödé\n\n| 表 | 列 |\n|---|---|\n| 一 | 二 |\n\n> 引用 ✅\n\n```mermaid\ngraph TD; A-->B\n```\n",
    "",
    "\n\n\n",
];

const REPLY: &str = include_str!("../../../../../../scripts/perf/stream_reply.md");

/// Prefixes of `text`, each `step(i)` bytes longer, cut at a character.
fn snapshots(text: &str, mut step: impl FnMut(usize) -> usize) -> Vec<&str> {
    let (mut out, mut bytes, mut i) = (Vec::new(), 0, 0);
    while bytes < text.len() {
        bytes = text.len().min(bytes + step(i).max(1));
        i += 1;
        out.push(&text[..text.floor_char_boundary(bytes)]);
    }
    if out.last() != Some(&text) {
        out.push(text);
    }
    out
}

/// `SplitMix` of the Swift tests.
struct SplitMix(u64);

impl SplitMix {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
}

#[test]
fn full_parse_of_the_sample() {
    let blocks = parse(SAMPLES[0]);
    let item = |text: &str, n, nested, bullet| NumberedItem {
        text: text.into(),
        n,
        nested,
        bullet,
    };
    let bullet = |text: &str, checked, nested| ListItem {
        text: text.into(),
        checked,
        nested,
    };
    let quote = |text: &str, nested| Block::Quote {
        text: text.into(),
        nested,
    };
    let expected = vec![
        paragraph("Here is the plan. First **read** the `store`, then fix it."),
        Block::Numbered(vec![
            item("Measure the stream.", 1, false, false),
            item("with the probe", 0, true, true),
            item("and `sample`", 0, true, true),
            item(
                "Parse only the tail. continued line of item two",
                2,
                false,
                false,
            ),
            item("Done.", 3, false, false),
        ]),
        Block::Code {
            language: "rust".into(),
            text: "fn main() {\n\n    let x = vec![1, 2, 3];\n}".into(),
        },
        Block::Table {
            header: strings(&["Col", "Left", "Right"]),
            rows: vec![strings(&["a", "b", "c"]), strings(&["d", "e", ""])],
            aligns: vec![
                TableAlign::Leading,
                TableAlign::Center,
                TableAlign::Trailing,
            ],
        },
        paragraph("After the table, a paragraph that wraps."),
        Block::Math("E = mc^2 \\int_0^1 x dx".into()),
        Block::Math("a^2 + b^2 = c^2".into()),
        quote("Quoted line", false),
        quote("nested quote", true),
        quote("back", false),
        Block::Bullet(vec![
            bullet("todo", Some(false), false),
            bullet("done", Some(true), false),
            bullet("nested bullet", None, true),
            bullet("star bullet", None, false),
        ]),
        Block::Image {
            alt: "diagram".into(),
            url: "https://example.com/d.png".into(),
        },
        Block::Heading(3, "Heading three".into()),
        paragraph("::not-a-template"),
        paragraph("| not | a table"),
        paragraph("last line without newline"),
    ];
    assert_eq!(blocks, expected);
}

#[test]
fn not_common_mark() {
    assert_eq!(parse("---"), [paragraph("---")]);
    assert_eq!(parse("Title\n==="), [paragraph("Title ===")]);
    assert_eq!(parse("    code"), [paragraph("code")]);
    assert_eq!(parse("#tag"), [Block::Heading(1, "tag".into())]);
    assert_eq!(parse("####### x"), [Block::Heading(7, "x".into())]);
    assert_eq!(parse("1) one"), [paragraph("1) one")]);
    assert_eq!(parse("+ one\n-"), [paragraph("+ one -")]);
    let Block::Numbered(items) = &parse("5. five\n9. nine")[0] else {
        panic!("no list")
    };
    assert_eq!((items[0].n, items[1].n), (1, 2));
    // The keycap emoji does not start a title.
    assert_eq!(parse("#️⃣ x"), [paragraph("#️⃣ x")]);
}

#[test]
fn fences_close_on_any_fence() {
    let code = |language: &str, text: &str| Block::Code {
        language: language.into(),
        text: text.into(),
    };
    assert_eq!(
        parse("```swift title=x\n  a\n```js\nb"),
        [code("swift title=x", "  a"), paragraph("b")]
    );
    assert_eq!(parse("```"), [code("", "")]);
    // The end of a line of Windows stays, as in Swift.
    assert_eq!(parse(SAMPLES[1]).last(), Some(&code("\r", "code\r")));
}

#[test]
fn an_empty_quote_line_keeps_the_quote_open() {
    let quote = |text: &str, nested| Block::Quote {
        text: text.into(),
        nested,
    };
    assert_eq!(
        parse("> a\n>\n> b\nc"),
        [quote("a b", false), paragraph("c")]
    );
    assert_eq!(parse(">> a\n>b"), [quote("a", true), quote("b", false)]);
    assert_eq!(
        parse("- a\n> b"),
        [
            Block::Bullet(vec![ListItem {
                text: "a".into(),
                checked: None,
                nested: false
            }]),
            quote("b", false)
        ]
    );
}

#[test]
fn incremental_equals_full_parse_for_many_chunk_splits() {
    let mut random = SplitMix(0x5EED);
    for text in std::iter::once(REPLY).chain(SAMPLES) {
        let mut splits = vec![
            snapshots(text, |_| 7),
            snapshots(text, |_| 16),
            snapshots(text, |_| 61),
            snapshots(text, |_| 257),
            snapshots(text, |i| [1, 40, 2, 90, 5][i % 5]),
        ];
        if text.len() < 3_000 {
            splits.push(snapshots(text, |_| 1));
            splits.push(snapshots(text, |_| 3));
        }
        for _ in 0..5 {
            splits.push(snapshots(text, |_| (random.next() % 48) as usize + 1));
        }
        let last = parse(text);
        for split in splits {
            let mut updated = IncrementalParse::default();
            let mut appended = IncrementalParse::default();
            let mut shown: Vec<Block> = Vec::new();
            let mut before = 0;
            for s in split {
                updated.update(s);
                appended.append(&s[before..]);
                before = s.len();
                let full = parse(s);
                assert_eq!(updated.blocks, full, "at {} bytes", s.len());
                assert_eq!(appended.blocks, full);
                // What an app that applies the updates shows.
                shown.truncate(updated.changed_from);
                shown.extend_from_slice(&updated.blocks[updated.changed_from..]);
                assert_eq!(shown, full);
                // Blocks said complete are the final ones.
                let stable = updated.stable;
                assert!(stable <= full.len());
                assert_eq!(full[..stable], last[..stable]);
            }
        }
    }
}

#[test]
fn only_the_tail_is_parsed_again() {
    let lines = REPLY.split('\n').count();
    let mut inc = IncrementalParse::default();
    let mut most = 0;
    for (n, s) in snapshots(REPLY, |_| 24).into_iter().enumerate() {
        inc.update(s);
        if n > 40 {
            most = most.max(inc.last_parsed_lines);
        }
    }
    assert!(lines > 150);
    assert!(most < 40, "parsed {most} of {lines} lines for one chunk");
    assert!(inc.frozen_bytes > REPLY.len() / 2);
}

#[test]
fn a_rewritten_text_starts_over() {
    let mut inc = IncrementalParse::default();
    inc.update("# Title\n\nfirst para\n\nsecond");
    assert!(inc.frozen_bytes > 0);
    let other = "Completely different\n\n- list";
    inc.update(other);
    assert_eq!(inc.blocks, parse(other));
    assert_eq!(inc.changed_from, 0);
}

#[test]
fn a_stream_ends_as_the_document() {
    let stream = MarkdownStream::new(MarkdownOptions::default());
    let mut shown: Vec<MarkdownBlock> = Vec::new();
    let mut before = 0;
    for s in snapshots(REPLY, |_| 33) {
        let update = stream.append(s[before..].to_string());
        before = s.len();
        shown.truncate(update.from as usize);
        shown.extend(update.blocks);
        assert_eq!(shown.len(), update.total as usize);
    }
    let document = markdown_document(REPLY.into(), MarkdownOptions::default());
    assert_eq!(shown, document.blocks);
    let again = stream.update(REPLY.into());
    assert!(again.blocks.is_empty() && again.from == again.total);
}

#[test]
fn bullet_under_numbered_item_stays_a_bullet() {
    let md = "1. First step\n2. Second step\n   - Default stays at 30.\n   - Values above 300 are clamped.\n3. Third step";
    let Block::Numbered(items) = &parse(md)[0] else {
        panic!("no numbered list")
    };
    let texts: Vec<&str> = items.iter().map(|i| i.text.as_str()).collect();
    assert_eq!(
        texts,
        [
            "First step",
            "Second step",
            "Default stays at 30.",
            "Values above 300 are clamped.",
            "Third step"
        ]
    );
    let bullets: Vec<bool> = items.iter().map(|i| i.bullet).collect();
    assert_eq!(bullets, [false, false, true, true, false]);
    let numbers: Vec<u32> = items.iter().filter(|i| !i.bullet).map(|i| i.n).collect();
    assert_eq!(numbers, [1, 2, 3]);
    assert!(items[2].nested && items[3].nested);
}

#[test]
fn nested_numbers_ignore_nested_bullets() {
    let md = "1. Parent\n   - note\n   1. child one\n   2. child two";
    let Block::Numbered(items) = &parse(md)[0] else {
        panic!("no numbered list")
    };
    let nested = items.iter().filter(|i| i.nested && !i.bullet);
    assert_eq!(nested.map(|i| i.n).collect::<Vec<_>>(), [1, 2]);
}

#[test]
fn checkboxes() {
    let first = |md: &str| match parse(md).remove(0) {
        Block::Bullet(mut items) => {
            let i = items.remove(0);
            (i.text, i.checked)
        }
        b => panic!("{b:?}"),
    };
    assert_eq!(first("- [ ] a"), ("a".into(), Some(false)));
    assert_eq!(first("- [X]  b "), ("b".into(), Some(true)));
    assert_eq!(first("* [x]"), ("".into(), Some(true)));
    assert_eq!(first("- [x]y"), ("[x]y".into(), None));
    assert_eq!(first("- [é] y"), ("[é] y".into(), None));
}

#[test]
fn image_lines() {
    let image = |alt: &str, url: &str| Some((alt.to_string(), url.to_string()));
    assert_eq!(parse_image("![a](b.png)"), image("a", "b.png"));
    assert_eq!(parse_image("![](b.png \"title\")"), image("", "b.png"));
    assert_eq!(parse_image("![a](my file.png)"), image("a", "my"));
    assert_eq!(parse_image("![a]( )"), None);
    assert_eq!(parse_image("![a](b) and more"), None);
    assert_eq!(parse_image("![a]b](c)"), None);
    assert_eq!(parse("see ![a](b)"), [paragraph("see ![a](b)")]);
}

#[test]
fn parses_column_alignment() {
    let blocks = parse("| A | B | C | D |\n|:--|:-:|--:|---|\n| 1 | 2 | 3 | 4 |");
    let Block::Table {
        header,
        rows,
        aligns,
    } = &blocks[0]
    else {
        panic!("no table")
    };
    assert_eq!(header, &["A", "B", "C", "D"]);
    assert_eq!(rows, &[strings(&["1", "2", "3", "4"])]);
    use TableAlign as A;
    assert_eq!(aligns, &[A::Leading, A::Center, A::Trailing, A::None]);
    assert!(to_markdown(header, rows, aligns).contains("| :--- | :---: | ---: | --- |"));
}

#[test]
fn detects_numeric_and_code_columns() {
    let rows = [
        strings(&["`tools/g2g`", "12,480", "18.2 ms", "Glass to glass"]),
        strings(&["`x`", "9,902", "0.4%", "short"]),
    ];
    assert!(numeric(&rows, 1) && numeric(&rows, 2) && !numeric(&rows, 3));
    assert!(!compressible(&rows, 0) && compressible(&rows, 3));
    assert_eq!(effective(&[], 1, numeric(&rows, 1)), TableAlign::Trailing);
    assert_eq!(
        effective(&[TableAlign::Center], 0, false),
        TableAlign::Center
    );
    assert!(compressible(&rows, 9) && !numeric(&rows, 9));
}

#[test]
fn numbers_a_person_reads() {
    for s in [
        "1",
        "-3",
        "−3.5",
        "~$1,200",
        "**42**",
        "1 200 KB",
        "3×",
        "5 px",
        "≈12 fps",
        "7 ",
    ] {
        assert!(is_numeric(s), "{s}");
    }
    for s in ["", "a1", "1.", "1.2.3", "3 apples", "$", "v2", "1 kb"] {
        assert!(!is_numeric(s), "{s}");
    }
    assert!(is_code("`a b`") && !is_code("`a` `b`") && !is_code("`"));
}

#[test]
fn shrinks_widest_text_column_first() {
    let natural = [150.0, 500.0, 200.0];
    let minimum = [150.0, 140.0, 140.0];
    assert_eq!(fitted_widths(&natural, &minimum, 1000.0), natural);
    let w = fitted_widths(&natural, &minimum, 600.0);
    assert_eq!((w[0], w[2]), (150.0, 200.0));
    assert!((248.0..=250.0).contains(&w[1]));
    assert_eq!(fitted_widths(&natural, &minimum, 300.0), minimum);
}

#[test]
fn a_table_too_wide_scrolls_with_comfortable_columns() {
    let widths = |available| {
        markdown_table_widths(
            vec![129.2, 480.0, 400.0],
            vec![false, true, false],
            available,
        )
    };
    let fitted = widths(700.0);
    assert!(!fitted.scrolls);
    assert_eq!(fitted.widths[0], 150.0);
    let narrow = widths(500.0);
    assert!(narrow.scrolls);
    assert_eq!(narrow.widths, [150.0, 260.0, 280.0]);
}

#[test]
fn copy_formats() {
    let header = strings(&["a", "b"]);
    assert_eq!(to_tsv(&header, &[strings(&["x\ty", "z"])]), "a\tb\nx y\tz");
    let md = "| Name | N |\n|---|--:|\n| é, \"q\" | <1> |\n| b |";
    let export = |f| markdown_table_export(md.into(), f);
    use MarkdownTableFormat as F;
    assert_eq!(
        export(F::Markdown),
        "| Name | N |\n| --- | ---: |\n| é, \"q\" | <1> |\n| b |  |"
    );
    assert_eq!(export(F::Csv), "Name,N\n\"é, \"\"q\"\"\",<1>\nb,");
    assert_eq!(
        export(F::Html),
        "<table><thead><tr><th>Name</th><th>N</th></tr></thead><tbody><tr><td>é, \"q\"</td>\
         <td>&lt;1&gt;</td></tr><tr><td>b</td><td></td></tr></tbody></table>"
    );
    assert_eq!(export(F::Chat), "Name    N\n------  ---\né, \"q\"  <1>\nb");
    assert_eq!(markdown_table_export("no table".into(), F::Csv), "");
    // The Markdown of a table reads as the same table.
    assert_eq!(
        markdown_table_export(export(F::Markdown), F::Csv),
        export(F::Csv)
    );
}

#[test]
fn tables_need_a_separator() {
    assert_eq!(parse("| a |\n| b |"), [paragraph("| a | | b |")]);
    assert_eq!(parse("| a |\n| :: |"), [paragraph("| a | | :: |")]);
    let document = markdown_document("| a |\n|-|\n| `x` |".into(), MarkdownOptions::default());
    let MarkdownBlock::Table { table } = &document.blocks[0] else {
        panic!("no table")
    };
    assert_eq!(table.row_labels, ["Row 1: a", "Row 2: `x`"]);
    assert!(table.rows[0][0].spans[0].code);
}

#[test]
fn code_kinds() {
    let kind = |language: &str| {
        let md = format!("```{language}\nx\n```");
        match markdown_document(md, MarkdownOptions::default())
            .blocks
            .remove(0)
        {
            MarkdownBlock::Code { kind, .. } => kind,
            b => panic!("{b:?}"),
        }
    };
    use MarkdownCodeKind as K;
    for shell in [
        "sh",
        "BASH",
        "zsh",
        "shell",
        "console",
        "shellscript",
        "fish",
    ] {
        assert_eq!(kind(shell), K::Shell);
    }
    let others = ["Mermaid", "md", "markdown", "rust", ""].map(kind);
    assert_eq!(
        others,
        [K::Mermaid, K::Markdown, K::Markdown, K::Plain, K::Plain]
    );
}
