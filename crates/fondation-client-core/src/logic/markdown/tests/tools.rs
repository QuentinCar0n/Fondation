use super::super::annotation::*;
use super::super::highlight::*;
use super::super::large::{file_size, preview};
use super::super::mermaid::{self, MermaidDiagram, MermaidResult, MermaidShape, mermaid_diagram};
use super::super::template::*;
use super::*;

const DIRECTIVE: &str = r#"::artifact-template{artifact_kind=document display_name="Board memo" skill_directory=/abs skill_name=artifact-template-board-memo}"#;

#[test]
fn template_directive() {
    let t = parse_directive(DIRECTIVE).unwrap();
    assert_eq!(
        (t.display_name.as_str(), t.kind_label.as_str()),
        ("Board memo", "Document template")
    );
    assert_eq!(
        t.prompt,
        "Create a document using this $artifact-template-board-memo about…"
    );
    assert_eq!(t.symbol, "doc.text");
    assert_eq!(parse(DIRECTIVE), [Block::Template(t)]);
    let bad = [
        ("document", "pdf"),
        ("Board memo", "  "),
        ("=/abs", "=abs"),
        ("=/abs", "=//abs"),
        ("artifact-template-board", "board"),
        ("}", ""),
    ];
    for (from, to) in bad {
        let line = DIRECTIVE.replace(from, to);
        assert_eq!(parse_directive(&line), None, "{line}");
    }
    assert!(parse_directive(&DIRECTIVE.replace("=/abs", r"=C:\abs")).is_some());
    assert!(parse_directive(&DIRECTIVE.replace("{", "{alone ")).is_some());
}

#[test]
fn template_prompts() {
    let prompt = |kind: &str| {
        let line = DIRECTIVE.replace("=document", &format!("={kind}"));
        parse_directive(&line)
            .unwrap()
            .prompt
            .replace("$artifact-template-board-memo", "$")
    };
    for (kind, text) in [
        (
            "presentation",
            "Create a presentation using the $ template about…",
        ),
        ("spreadsheet", "Create a spreadsheet using this $ about…"),
        ("site", "Create a Site using this $ about…"),
        ("google-docs", "Create a Google Doc using this $ about…"),
        (
            "google-slides",
            "Create a Google Slides presentation using this $ about…",
        ),
        ("google-sheets", "Create a Google Sheet using this $ about…"),
        ("image", "Create an image using this $ of…"),
        ("email", "Draft an email using this $ about…"),
        ("slack", "Draft a Slack message using this $ about…"),
    ] {
        assert_eq!(prompt(kind), text);
    }
}

#[test]
fn template_goes_at_the_end_of_the_draft_once() {
    let add = |draft: &str| markdown_template_append("Do it…".into(), draft.into());
    assert_eq!(add(""), "Do it…");
    assert_eq!(add("Hi"), "Hi Do it…");
    assert_eq!(add("Hi\n"), "Hi\nDo it…");
    assert_eq!(add("Hi Do it…  "), "Hi Do it…  ");
    assert_eq!(add("HiDo it…"), "HiDo it… Do it…");
}

fn diagram(source: &str) -> MermaidDiagram {
    match mermaid_diagram(source.into()) {
        MermaidResult::Diagram { diagram } => diagram,
        MermaidResult::Failed { reason } => panic!("{reason}"),
    }
}

#[test]
fn flowchart_nodes_and_edges() {
    let g = mermaid::parse(
        "%% note\nflowchart LR\nsubgraph one\nA[Start here] -->|yes| B{\"Ok?\"} -.-> C((End)); B ==> D([Round])\nend\nstyle A fill:#fff\nA --- E(Soft)\nC[New label]",
    )
    .unwrap();
    assert!(g.horizontal);
    let nodes: Vec<_> = g
        .nodes
        .iter()
        .map(|n| (n.id.as_str(), n.label.as_str(), n.shape))
        .collect();
    use MermaidShape as S;
    assert_eq!(
        nodes,
        [
            ("A", "Start here", S::Rect),
            ("B", "Ok?", S::Diamond),
            ("C", "New label", S::Rect),
            ("D", "Round", S::Round),
            ("E", "Soft", S::Round),
        ]
    );
    let edges: Vec<_> = g
        .edges
        .iter()
        .map(|e| (e.from, e.to, e.label.as_deref(), e.dashed, e.arrow))
        .collect();
    assert_eq!(
        edges,
        [
            (0, 1, Some("yes"), false, true),
            (1, 2, None, true, true),
            (1, 3, None, false, true),
            (0, 4, None, false, false),
        ]
    );
}

#[test]
fn flowchart_failures_say_why() {
    for (source, reason) in [
        ("", "the diagram is empty"),
        ("%% only a note", "the diagram is empty"),
        (
            "sequenceDiagram\nA->>B: hi",
            "sequenceDiagram diagrams are not supported here",
        ),
        ("graph TD", "no nodes were found"),
        ("graph TD\nA & B --> C D", "no nodes were found"),
    ] {
        let failed = MermaidResult::Failed {
            reason: reason.into(),
        };
        assert_eq!(mermaid_diagram(source.into()), failed);
    }
}

#[test]
fn flowchart_layout_ignores_cycles() {
    let d = diagram("graph TD\nA-->B\nA-->C\nB-->D\nC-->D\nD-->A");
    let places: Vec<_> = d.nodes.iter().map(|n| (n.rank, n.slot, n.x, n.y)).collect();
    assert_eq!(
        places,
        [
            (0, 0, 80.0, 0.0),
            (1, 0, 0.0, 96.0),
            (1, 1, 160.0, 96.0),
            (2, 0, 80.0, 192.0)
        ]
    );
    let back = &d.edges[4];
    assert!(back.curve.is_some());
    assert_eq!(
        (back.x1, back.y1, back.x2, back.y2),
        (212.0, 212.0, 212.0, 20.0)
    );
    assert_eq!((d.width, d.height), (354.0, 234.0));
    let ahead = &d.edges[0];
    assert_eq!(
        (ahead.x1, ahead.y1, ahead.x2, ahead.y2),
        (146.0, 40.0, 66.0, 96.0)
    );
    assert_eq!((ahead.label_x, ahead.label_y), (106.0, 68.0));
}

fn colors(path: &str, text: &str) -> Vec<String> {
    let lines = text
        .split('\n')
        .zip(syntax_highlight(path.into(), text.into()));
    let line = |(line, spans): (&str, Vec<SyntaxSpan>)| {
        let units: Vec<u16> = line.encode_utf16().collect();
        let span = |s: &SyntaxSpan| {
            let part = String::from_utf16_lossy(&units[s.start as usize..s.end as usize]);
            let kind = format!("{:?}", s.kind);
            format!("{}:{part}", &kind[..1])
        };
        spans.iter().map(span).collect::<Vec<_>>().join("|")
    };
    lines.map(line).collect()
}

#[test]
fn highlights_line_by_line() {
    assert_eq!(
        colors(
            "a.rs",
            "let x: Vec<u8> = foo(0x1F, 'a, \"é\\\"\"); // end\n/* a\nlet b */ fn X\nx2 T"
        ),
        [
            "K:let|T:Vec|N:0x1F|S:\"é\\\"\"|C:// end",
            "C:/* a",
            "C:let b */|K:fn",
            "",
        ]
    );
    assert_eq!(
        colors("a.swift", "@State var a: Foo\n#if DEBUG"),
        ["K:@State|K:var|T:Foo", "K:#if|T:DEBUG"]
    );
    assert_eq!(
        colors("a.py", "def f(): # x\nTrue"),
        ["K:def|C:# x", "K:True"]
    );
    assert_eq!(colors("Dockerfile", "FROM Rust \"a"), ["K:FROM|S:\"a"]);
    assert_eq!(
        colors("a.html", "<!-- a\nb --> 1.5"),
        ["C:<!-- a", "C:b -->|N:1.5"]
    );
    assert_eq!(colors("a.txt", "let 1"), [""]);
    assert!(syntax_is_known(".env.local".into()) && !syntax_is_known("LICENSE".into()));
}

#[test]
fn a_quote_hides_a_comment_mark() {
    assert_eq!(colors("a.js", "'/*' + x\nlet"), ["S:'/*'", "K:let"]);
    assert_eq!(colors("a.js", "// /*\nlet"), ["C:// /*", "K:let"]);
}

#[test]
fn numbers_swift_never_gets_past() {
    assert_eq!(colors("a.rs", "½ 二 1"), ["N:1"]);
}

#[test]
fn a_large_message_shows_its_start() {
    assert!(preview(&"a".repeat(200_000)).is_none());
    let p = preview(&"a".repeat(200_001)).unwrap();
    assert_eq!(p.preview.len(), 20_000);
    assert_eq!(p.notice, "Large message (200 KB), shown as plain text.");
    let line = format!("{}\n", "é".repeat(5_999));
    let p = preview(&line.repeat(40)).unwrap();
    assert_eq!(
        p.preview.chars().count(),
        17_999,
        "cut at the third line end"
    );
    let early = format!("ab\n{}", "x".repeat(300_000));
    assert_eq!(preview(&early).unwrap().preview.len(), 20_000);
}

#[test]
fn file_sizes_in_decimal_units() {
    for (bytes, text) in [
        (0, "Zero KB"),
        (1, "1 byte"),
        (999, "999 bytes"),
        (1_500, "2 KB"),
        (12_345, "12 KB"),
        (999_999, "1 MB"),
        (1_234_567, "1.2 MB"),
        (5_000_000, "5 MB"),
        (1_234_567_890, "1.23 GB"),
    ] {
        assert_eq!(file_size(bytes), text);
    }
}

#[test]
fn erases_the_nearest_stroke() {
    let p = |x, y| AnnotationPoint { x, y };
    let stroke = |tool, points| AnnotationStroke {
        tool,
        color: AnnotationColor::Red,
        points,
        text: "Hi".into(),
    };
    let strokes = vec![
        stroke(AnnotationTool::Draw, vec![p(0.1, 0.1), p(0.5, 0.5)]),
        stroke(AnnotationTool::Text, vec![p(0.52, 0.5)]),
    ];
    let near = |x, y| annotation_nearest(strokes.clone(), p(x, y), 100.0, 100.0);
    assert_eq!(
        (near(0.515, 0.5), near(0.5, 0.5), near(0.9, 0.9)),
        (Some(1), Some(0), None)
    );
}

#[test]
fn draws_strokes_at_the_size_of_the_image() {
    let p = |x, y| AnnotationPoint { x, y };
    let stroke = |tool, points| AnnotationStroke {
        tool,
        color: AnnotationColor::Green,
        points,
        text: "Hi".into(),
    };
    let shapes = annotation_layer(
        vec![
            stroke(AnnotationTool::Text, vec![p(0.5, 0.25)]),
            stroke(AnnotationTool::Draw, vec![]),
            stroke(AnnotationTool::Arrow, vec![p(0.0, 0.5), p(1.0, 0.5)]),
        ],
        800.0,
        480.0,
    );
    assert_eq!(shapes.len(), 2);
    let AnnotationShape::Lines { width, paths, .. } = &shapes[0] else {
        panic!("lines first")
    };
    assert_eq!((*width, paths.len()), (3.0, 3));
    assert_eq!(paths[0], [p(0.0, 240.0), p(800.0, 240.0)]);
    let tip = paths[1][1];
    assert!(tip.x < 800.0 && tip.y > 240.0 && paths[2][1].y < 240.0);
    let AnnotationShape::Label {
        size,
        center,
        accessibility_label,
        ..
    } = &shapes[1]
    else {
        panic!("then texts")
    };
    assert_eq!((*size, *center), (20.0, p(400.0, 120.0)));
    assert_eq!(accessibility_label, "Text label Hi");
}
