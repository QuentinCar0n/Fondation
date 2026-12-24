use std::io::Write;

use super::*;
use crate::logic::search::TextRange;

// ---- Intake ----

const MIB: u64 = 1024 * 1024;

fn file(name: &str, mime: &str, bytes: impl Into<Option<u64>>) -> IncomingFile {
    IncomingFile {
        name: name.into(),
        mime: mime.into(),
        bytes: bytes.into(),
    }
}

#[test]
fn kinds() {
    use AttachmentKind::*;
    let look = |name: &str, mime: &str| attachment_look(name.into(), mime.into());
    for (name, mime, kind) in [
        ("a.PDF", "", Pdf),
        ("main.swift", "", Code),
        ("notes.md", "", Text),
        ("x.zip", "", Archive),
        ("Photo1", "image/heic", Image),
        ("Dockerfile", "", Code),
        ("data.csv", "", Spreadsheet),
        ("blob", "", Other),
        ("logo.svg", "image/svg+xml", Code),
        ("a.key", "", Presentation),
        ("a.webm", "", Video),
    ] {
        assert_eq!(look(name, mime).kind, kind, "{name}");
    }
    assert_eq!(look("report.pdf", "").badge, "PDF");
    assert_eq!(look("noext", "").badge, "File");
    assert_eq!(look("a.verylongext", "").badge, "File");
    assert_eq!(mime_for_file_name("a.png".into()), "image/png");
    assert_eq!(mime_for_file_name("a".into()), "application/octet-stream");
}

#[test]
fn size_limits() {
    let v = check_attachments(
        vec![
            file("big.png", "image/png", 10 * MIB + 1),
            file("a.pdf", "application/pdf", 20 * MIB),
            file("h.zip", "application/zip", 50 * MIB + 1),
        ],
        0,
        0,
    );
    assert_eq!(v.accepted, [1]);
    assert_eq!(
        v.message.as_deref(),
        Some(
            "'big.png' exceeds the 10 MB attachment limit.\n\
             'h.zip' exceeds the 50 MB attachment limit."
        )
    );
}

#[test]
fn count_limit_says_once() {
    let v = check_attachments(vec![file("a.txt", "text/plain", 10); 3], 99, 0);
    assert_eq!(v.accepted, [0]);
    assert_eq!(
        v.message.as_deref(),
        Some("The attachment limit has been reached.")
    );
}

#[test]
fn unsupported_image_type_is_refused() {
    let v = check_attachments(
        vec![
            file("scan.tiff", "image/tiff", 100),
            file("logo.svg", "image/svg+xml", 100),
            file("p.png", "image/png", 100),
        ],
        0,
        0,
    );
    assert_eq!(v.accepted, [1, 2]);
    assert_eq!(
        v.message.as_deref(),
        Some(
            "'scan.tiff' is not a supported image type. Attach GIF, HEIC, HEIF, JPEG, PNG, or WebP images."
        )
    );
}

#[test]
fn total_image_bytes() {
    let v = check_attachments(vec![file("p.jpg", "image/jpeg", 9 * MIB); 3], 0, 70 * MIB);
    assert_eq!(v.accepted, [0]);
    assert_eq!(
        v.message.as_deref(),
        Some("Images in this message exceed the 80 MB total limit.")
    );
}

#[test]
fn shared_items_keep_order_and_warn_in_plain_words() {
    let v = check_shared_files(
        vec![
            file("a.png", "image/png", 100),
            file("lost.pdf", "application/pdf", None),
            file("empty.txt", "text/plain", 0),
            file("pic.bmp", "image/bmp", 10),
            file("big.jpg", "image/jpeg", 10 * MIB + 1),
            file("photo.heic", "image/HEIC", 10 * MIB + 1),
            file("notes.md", "text/markdown", 12),
        ],
        true,
    );
    assert_eq!(v.accepted, [0, 5, 6]);
    assert_eq!(
        v.message.unwrap().lines().collect::<Vec<_>>(),
        [
            "The size of 'lost.pdf' could not be determined.",
            "'empty.txt' is empty or could not be read.",
            "'pic.bmp' is not a supported image type.",
            "'big.jpg' exceeds the 10 MB attachment limit.",
        ]
    );
}

#[test]
fn server_without_files_skips_files() {
    let v = check_shared_files(
        vec![
            file("x.zip", "application/zip", 5),
            file("y.png", "image/png", 5),
        ],
        false,
    );
    assert_eq!(v.accepted, [1]);
    assert_eq!(
        v.message.as_deref(),
        Some("'x.zip' was skipped because this server does not support files.")
    );
}

#[test]
fn composer_read_messages() {
    use IntakeWarning::*;
    for (w, name, text) in [
        (Unreadable, "a", "Could not read 'a'."),
        (FailedToRead, "Photo1", "Failed to read 'Photo1'."),
        (
            UnsupportedFileType,
            "Photo2",
            "Unsupported file type for 'Photo2'.",
        ),
        (
            UnsupportedUploadImageType,
            "i.tga",
            "Unsupported image type for 'i.tga'.",
        ),
        (FileTooLarge, "z", "'z' exceeds the 50 MB attachment limit."),
    ] {
        assert_eq!(intake_warning_text(w, name.into()), text);
    }
    assert_eq!(check_shared_files(vec![], true).message, None);
}

// ---- Previewers ----

/// The dispatch of the panel before the registry, as in the Swift test.
fn legacy(path: &str, binary: bool) -> &'static str {
    let ext = previewers::extension(path);
    let is = |list: &[&str]| list.contains(&ext.as_str());
    if is(&[
        "png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tif", "tiff", "ico",
    ]) {
        "image"
    } else if path.to_lowercase().ends_with(".pdf") {
        "pdf"
    } else if document_preview_kind(path.into()).is_some() {
        "document"
    } else if binary {
        "hex"
    } else if is(&["mmd", "mermaid"]) {
        "mermaid"
    } else if is(&["html", "htm"]) {
        "html"
    } else if is(&["csv", "tsv"]) {
        "csv"
    } else if is(&["md", "markdown", "mdx"]) {
        "markdown"
    } else {
        "source"
    }
}

fn id(p: FilePreviewer) -> &'static str {
    match p {
        FilePreviewer::Image => "image",
        FilePreviewer::Pdf => "pdf",
        FilePreviewer::Document { .. } => "document",
        FilePreviewer::Hex => "hex",
        FilePreviewer::Mermaid => "mermaid",
        FilePreviewer::Html => "html",
        FilePreviewer::Csv => "csv",
        FilePreviewer::Markdown => "markdown",
        FilePreviewer::Source => "source",
    }
}

#[test]
fn registry_matches_legacy_dispatch() {
    let binary = "a.png b.pdf e.xlsx g.sqlite h.bin i.JPG j.jpeg k.gif l.webp m.heic n.ico \
        o.tiff p.docx q.pptx r.epub s.zip t.tar.gz u.tgz v.ttf w.db aj.html ak.csv al.md an.otf ao.jar";
    let text = "c.mmd d.csv f.ipynb x.html y.htm z.tsv aa.mermaid ab.md ac.MDX ad.markdown \
        ae.swift af.rs ag.json ah ai.svg am.txt ap.Dockerfile";
    let samples: Vec<(&str, bool)> = binary
        .split_whitespace()
        .map(|p| (p, true))
        .chain(text.split_whitespace().map(|p| (p, false)))
        .collect();
    assert!(samples.len() >= 40);
    for (path, binary) in samples {
        let chosen = file_previewer(path.into(), binary);
        assert_eq!(id(chosen), legacy(path, binary), "{path} {binary}");
    }
    // The order of the chain is the order of the scores.
    let scores = [
        FilePreviewer::Image,
        FilePreviewer::Pdf,
        FilePreviewer::Hex,
        FilePreviewer::Csv,
        FilePreviewer::Markdown,
        FilePreviewer::Source,
    ]
    .map(file_previewer_score);
    assert!(scores.is_sorted_by(|a, b| a > b));
}

#[test]
fn the_panel_falls_back_until_the_bytes_are_there() {
    let state = |path: &str, binary, bytes, editing, rendered| {
        file_preview_state(path.into(), binary, 1_200_000, bytes, editing, rendered)
    };
    let pdf = state("a.pdf", true, false, false, true);
    assert_eq!((pdf.pane, pdf.needs_bytes), (FilePane::Placeholder, true));
    assert_eq!(pdf.binary_note, "Binary file (1.2 MB)");
    assert_eq!(state("a.pdf", true, true, false, true).pane, FilePane::Pdf);
    assert_eq!(state("a.bin", true, true, false, true).pane, FilePane::Hex);
    let md = state("a.md", false, false, false, true);
    assert_eq!(
        (md.pane, md.can_find, md.needs_bytes),
        (FilePane::Markdown, false, false)
    );
    assert_eq!(md.toggle.as_deref(), Some("Show markdown source"));
    let source = state("a.md", false, false, false, false);
    assert_eq!((source.pane, source.can_find), (FilePane::Source, true));
    assert_eq!(source.toggle.as_deref(), Some("Show rendered markdown"));
    assert_eq!(
        state("a.md", false, false, true, true).pane,
        FilePane::Editor
    );
    assert_eq!(
        state("a.csv", false, false, false, true).toggle.as_deref(),
        Some("Show source")
    );
    assert_eq!(state("a.rs", false, false, false, true).toggle, None);
}

/// A text of 1 MiB named by many cells: the document gives 64 MiB of text at most.
#[test]
fn a_small_file_cannot_fill_the_memory() {
    let long = "A".repeat(1 << 20);
    let rows: String = (1..=100)
        .map(|r| format!("<row r=\"{r}\"><c r=\"A{r}\" t=\"s\"><v>0</v></c></row>"))
        .collect();
    let shared = format!("<sst><si><t>{long}</t></si></sst>");
    let sheet = format!("<worksheet><sheetData>{rows}</sheetData></worksheet>");
    let book = zip(&[
        (
            "xl/workbook.xml",
            "<workbook><sheets><sheet name=\"a\" r:id=\"r1\"/></sheets></workbook>",
        ),
        (
            "xl/_rels/workbook.xml.rels",
            "<Relationships><Relationship Id=\"r1\" Target=\"worksheets/s.xml\"/></Relationships>",
        ),
        ("xl/sharedStrings.xml", &shared),
        ("xl/worksheets/s.xml", &sheet),
    ]);
    let sheets = read_spreadsheet(book).unwrap();
    let held: usize = sheets[0].rows.iter().flatten().map(String::len).sum();
    assert_eq!(held, 64 << 20);
}

/// A view that never ends reads as an empty table, and the preview goes on.
#[test]
fn a_view_without_end_does_not_hold_the_preview() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("db");
    let db = rusqlite::Connection::open(&file).unwrap();
    db.execute_batch(
        "CREATE TABLE t(a); INSERT INTO t VALUES (1);
         CREATE VIEW v AS WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n)
           SELECT x FROM n;",
    )
    .unwrap();
    drop(db);
    let data = std::fs::read(&file).unwrap();
    let p = SqlitePreview::open(data, dir.path().to_string_lossy().into()).unwrap();
    let start = std::time::Instant::now();
    p.page("v".into(), 0);
    assert!(start.elapsed() < std::time::Duration::from_secs(20));
    assert_eq!(p.page("t".into(), 0).total, "1 row");
}

#[test]
fn icons_and_tables() {
    assert_eq!(file_icon("README.MD".into()).tint, FileTint::Added);
    assert_eq!(file_icon(".gitignore".into()).symbol, "diamond.fill");
    assert_eq!(file_icon("logo.svg".into()).symbol, "photo");
    assert_eq!(file_icon("x".into()).symbol, "doc");
    assert_eq!(
        csv_table("a,b\r\n\n1,,3\n".into()),
        [vec!["a", "b"], vec!["1", "", "3"]]
    );
    assert_eq!(csv_table("a\tb".into()), [["a", "b"]]);
    assert_eq!(csv_table("a\tb,c".into()), [["a\tb", "c"]]);
    assert_eq!(csv_table("x\n".repeat(600)).len(), 500);
}

// ---- Tree ----

fn entry(path: &str, is_dir: bool) -> serde_json::Value {
    let name = path.rsplit('/').next().unwrap();
    serde_json::json!({"name": name, "path": path, "is_dir": is_dir, "size_bytes": 1})
}

fn list(items: &[(&str, bool)]) -> String {
    let items: Vec<_> = items.iter().map(|(p, d)| entry(p, *d)).collect();
    serde_json::json!(items).to_string()
}

fn drawn(t: &FileTree) -> Vec<String> {
    let rows = t.view(None).rows.into_iter();
    rows.map(|r| {
        let text = r.note.unwrap_or(r.name);
        format!("{}{text}", " ".repeat(r.depth as usize))
    })
    .collect()
}

#[test]
fn the_tree_says_what_it_waits_for() {
    let t = FileTree::new();
    assert_eq!(t.view(None).message.as_deref(), Some("Loading files…"));
    t.loaded(
        String::new(),
        list(&[
            ("z.rs", false),
            ("B.rs", false),
            ("src", true),
            (".git", true),
        ]),
    );
    assert_eq!(drawn(&t), [".git", "src", "B.rs", "z.rs"]);
    assert!(t.view(None).rows[0].dimmed);
    assert!(t.toggle("src".into()));
    assert_eq!(
        drawn(&t),
        [".git", "src", " Loading folder…", "B.rs", "z.rs"]
    );
    t.loaded("src".into(), "[]".into());
    assert_eq!(drawn(&t)[2], " This folder is empty.");
    t.loaded("src".into(), list(&[("src/a.rs", false)]));
    let v = t.view(Some("src/a.rs".into()));
    assert!(v.rows[2].selected && v.rows[2].depth == 1 && v.any_open);
    // Closed and open again: nothing to load.
    assert!(!t.toggle("src".into()));
    assert!(!t.toggle("src".into()));
    t.toggle(".git".into());
    assert_eq!(t.refresh(), ["", ".git", "src"]);
    t.loaded(String::new(), String::new());
    assert_eq!(
        t.view(None).message.as_deref(),
        Some("This folder is empty.")
    );
}

#[test]
fn expand_all_goes_by_level_and_stops() {
    let t = FileTree::new();
    let mut asked = vec![];
    while let Some(dir) = t.expand_all() {
        let answer = match dir.as_str() {
            "" => list(&[("a", true), ("b", true), ("f", false)]),
            "a" => list(&[("a/c", true)]),
            _ => "[]".into(),
        };
        t.loaded(dir.clone(), answer);
        asked.push(dir);
    }
    assert_eq!(asked, ["", "a", "b", "a/c"]);
    assert_eq!(t.view(None).rows.iter().filter(|r| r.open).count(), 3);
    t.collapse_all();
    assert!(!t.view(None).any_open);

    let t = FileTree::new();
    let mut asked = 0;
    while let Some(dir) = t.expand_all() {
        let children: Vec<String> = (0..100).map(|i| format!("{dir}/{i}")).collect();
        let items: Vec<(&str, bool)> = children.iter().map(|c| (c.as_str(), true)).collect();
        t.loaded(dir, list(&items));
        asked += 1;
    }
    assert_eq!(asked, 4);
}

#[test]
fn breadcrumbs_open_every_parent() {
    let t = FileTree::new();
    t.loaded("a".into(), "[]".into());
    assert_eq!(t.browse("a/b/c".into()), ["a/b", "a/b/c"]);
    let texts = file_row_texts("src/a.rs".into(), Some("/p/".into()));
    assert_eq!(texts.path, "/p/src/a.rs");
    assert_eq!(
        (texts.mention.as_str(), texts.chat_text.as_str()),
        ("@src/a.rs", "@src/a.rs ")
    );
    assert_eq!(file_row_texts("a".into(), None).path, "a");
    let pc = project_absolute_path(Some(r"C:\p".into()), "src/a.rs".into());
    assert_eq!(pc.as_deref(), Some(r"C:\p\src\a.rs"));
    assert_eq!(
        project_absolute_path(Some("/p".into()), String::new()).as_deref(),
        Some("/p")
    );
    let save = ProjectFileCall::Save {
        path: "a".into(),
        content: "b".into(),
    };
    let plan = project_file_plan("p".into(), save);
    assert_eq!(plan.body.as_deref(), Some(r#"{"content":"b","path":"a"}"#));
}

// ---- Source ----

#[test]
fn a_long_file_says_what_it_hides() {
    let info = |text: String, size| SourceText::new(text, size).info();
    assert_eq!(
        info(String::new(), 0).empty_note.as_deref(),
        Some("0 bytes")
    );
    let small = info("a\nb".into(), 3);
    assert_eq!((small.line_count, small.gutter), (2, 34));
    assert_eq!((small.clipped_note, small.rows_note), (None, None));
    let long = info("x\n".repeat(1233), 1);
    assert_eq!((long.line_count, long.gutter), (1234, 42));
    assert_eq!(long.rows_note.as_deref(), Some("1,234 rows"));
    let wide = SourceText::new("é".repeat(1025), 1);
    assert!(wide.info().clipped_note.is_some());
    assert_eq!(wide.lines(0, 5), ["é".repeat(1024)]);
}

#[test]
fn find_goes_round() {
    let s = SourceText::new("Fix the fix\nnone\n😀É FIX".into(), 9);
    let f = s.find("fix".into(), 0);
    assert_eq!(f.counter.as_deref(), Some("1 of 2"));
    assert_eq!(f.matches.iter().map(|m| m.line).collect::<Vec<_>>(), [0, 2]);
    assert_eq!(f.matches[0].ranges.len(), 2);
    assert_eq!(f.matches[1].ranges, [TextRange { start: 4, end: 7 }]);
    assert_eq!(s.find("fix".into(), 1).current, Some(1));
    assert_eq!(s.find("fix".into(), 1).current, Some(0));
    assert_eq!(s.find("fix".into(), -1).counter.as_deref(), Some("2 of 2"));
    // Case does not count, accents do.
    assert_eq!(s.find("é".into(), 0).matches.len(), 1);
    assert_eq!(s.find("e".into(), 0).matches.len(), 2);
    let none = s.find("zz".into(), 1);
    assert_eq!(
        (none.counter.as_deref(), none.current),
        (Some("No results"), None)
    );
    assert_eq!(s.find(String::new(), 0).counter, None);
}

#[test]
fn zoom_has_its_bounds() {
    use PreviewZoomStep::*;
    let zoom = |fit, scale| PreviewZoom { fit, scale };
    assert_eq!(image_fit_scale(224.0, 1024.0, 400.0, 100.0), 0.5);
    assert_eq!(image_fit_scale(1000.0, 1000.0, 10.0, 10.0), 1.0);
    assert_eq!(image_fit_scale(1000.0, 1000.0, 0.0, 0.0), 1.0);
    assert_eq!(image_zoom(zoom(true, 0.3), In), zoom(false, 1.25));
    assert_eq!(image_zoom(zoom(false, 30.0), In), zoom(false, 32.0));
    assert_eq!(image_zoom(zoom(false, 0.05), Out), zoom(false, 0.05));
    assert_eq!(image_zoom(zoom(false, 3.0), Fit), zoom(true, 1.0));
    let base = image_pinch_base(zoom(true, 1.0), 224.0, 400.0);
    let pinch = Pinch {
        base,
        magnification: 3.0,
    };
    assert_eq!(image_zoom(zoom(true, 1.0), pinch), zoom(false, 1.5));
    assert_eq!(pdf_zoom(zoom(true, 5.5), In), zoom(false, 6.0));
    assert_eq!(pdf_zoom(zoom(false, 0.26), Out), zoom(false, 0.25));
    assert_eq!(preview_zoom_label(zoom(true, 2.0)), "Fit");
    assert_eq!(preview_zoom_label(zoom(false, 1.25)), "125%");
    assert_eq!(
        image_size_label(1920, 1080, 1_200_000),
        "1920×1080 · 1.2 MB"
    );
    assert_eq!(image_failure(false), "Unable to load workspace image.");
}

#[test]
fn pdf_search_and_reading_size() {
    assert_eq!(pdf_find_query("  a b ".into()).as_deref(), Some("a b"));
    assert_eq!(pdf_find_query("  ".into()), None);
    let status = |t: &str, s, i, n| pdf_find_status(t.into(), s, i, n);
    assert_eq!(status("a", true, 0, 0).as_deref(), Some("Searching…"));
    assert_eq!(status("a", false, 1, 7).as_deref(), Some("2/7"));
    assert_eq!(status("a", false, 0, 0).as_deref(), Some("0/0"));
    assert_eq!(status("", false, 0, 0), None);
    assert_eq!((pdf_find_next(6, 7), pdf_find_next(0, 0)), (0, 0));
    assert_eq!(
        (
            reading_size(28, 1),
            reading_size(11, -1),
            reading_size(20, 0)
        ),
        (28, 11, 15)
    );
}

#[test]
fn hex_rows_have_their_columns() {
    let data: Vec<u8> = (0..18).chain(*b"A").collect();
    let rows = hex_rows(data.clone(), 0, 10);
    assert_eq!(
        rows[0],
        "00000000  00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f  ................"
    );
    assert_eq!(
        rows[1],
        format!("00000010  10 11 41{}  ..A", " ".repeat(39))
    );
    assert_eq!(hex_rows(data, 1, 1), rows[1..]);
}

// ---- Archives and documents ----

/// A ZIP written by hand, with DEFLATE for the entries longer than 20 bytes.
fn zip(files: &[(&str, &str)]) -> Vec<u8> {
    let (mut out, mut directory) = (Vec::new(), Vec::new());
    for (name, text) in files {
        let at = out.len() as u32;
        let (method, body) = if text.len() > 20 {
            let mut e = flate2::write::DeflateEncoder::new(vec![], flate2::Compression::fast());
            e.write_all(text.as_bytes()).unwrap();
            (8u16, e.finish().unwrap())
        } else {
            (0, text.as_bytes().to_vec())
        };
        let mut common = Vec::new();
        common.extend(20u16.to_le_bytes());
        common.extend(0u16.to_le_bytes());
        common.extend(method.to_le_bytes());
        // 10:30:02 on 2026-12-23.
        common.extend((10u16 << 11 | 30 << 5 | 1).to_le_bytes());
        common.extend((46u16 << 9 | 12 << 5 | 23).to_le_bytes());
        common.extend(0u32.to_le_bytes());
        common.extend((body.len() as u32).to_le_bytes());
        common.extend((text.len() as u32).to_le_bytes());
        common.extend((name.len() as u16).to_le_bytes());
        common.extend(0u16.to_le_bytes());
        out.extend(0x0403_4B50u32.to_le_bytes());
        out.extend(&common);
        out.extend(name.as_bytes());
        out.extend(body);
        directory.extend(0x0201_4B50u32.to_le_bytes());
        directory.extend(20u16.to_le_bytes());
        directory.extend(&common);
        directory.extend([0; 10]);
        directory.extend(at.to_le_bytes());
        directory.extend(name.as_bytes());
    }
    let start = out.len() as u32;
    out.extend(&directory);
    out.extend(0x0605_4B50u32.to_le_bytes());
    out.extend([0; 4]);
    out.extend((files.len() as u16).to_le_bytes());
    out.extend((files.len() as u16).to_le_bytes());
    out.extend((directory.len() as u32).to_le_bytes());
    out.extend(start.to_le_bytes());
    out.extend(0u16.to_le_bytes());
    out
}

fn tar(files: &[(&str, u8, &str)]) -> Vec<u8> {
    let mut out = Vec::new();
    for (name, kind, text) in files {
        let mut h = [0u8; 512];
        h[..name.len()].copy_from_slice(name.as_bytes());
        h[124..135].copy_from_slice(format!("{:011o}", text.len()).as_bytes());
        h[136..147].copy_from_slice(format!("{:011o}", 1_000_000).as_bytes());
        h[156] = *kind;
        out.extend(h);
        out.extend(text.as_bytes());
        out.resize(out.len().next_multiple_of(512), 0);
    }
    out.extend([0; 1024]);
    out
}

fn gzip(data: &[u8]) -> Vec<u8> {
    let mut e = flate2::GzBuilder::new()
        .filename("x.tar")
        .write(vec![], flate2::Compression::fast());
    e.write_all(data).unwrap();
    e.finish().unwrap()
}

fn names(f: &ArchiveFolder) -> Vec<&str> {
    f.rows.iter().map(|r| r.name.as_str()).collect()
}

fn failure(r: Result<std::sync::Arc<ArchiveFile>, ArchiveError>) -> ArchiveError {
    r.err().expect("an error")
}

#[test]
fn a_zip_is_browsed_by_folder() {
    let long = "hello ".repeat(100);
    let data = zip(&[
        ("src/b.txt", long.as_str()),
        ("src/a.txt", "x"),
        ("src/deep/c.txt", "y"),
        ("empty/", ""),
        ("readme", "z"),
        ("raw.bin", "a\0b"),
        ("p.png", "png"),
    ]);
    let a = ArchiveFile::open(data.clone(), false).unwrap();
    let root = a.folder(String::new());
    assert_eq!(
        (root.title.as_str(), root.parent.as_deref()),
        ("Archive contents", None)
    );
    assert_eq!(names(&root), ["empty", "src", "p.png", "raw.bin", "readme"]);
    assert_eq!(root.count, "6 entries");
    let src = a.folder(root.rows[1].path.clone());
    assert_eq!(
        (src.title.as_str(), src.parent.as_deref()),
        ("src/", Some(""))
    );
    assert_eq!(names(&src), ["deep", "a.txt", "b.txt"]);
    assert_eq!(src.rows[2].size, "600 bytes");
    let iso = ArchiveDate::Local {
        iso: "2026-12-23T10:30:02".into(),
    };
    assert_eq!(src.rows[2].modified, Some(iso));
    assert_eq!(a.folder("src/deep/".into()).parent.as_deref(), Some("src/"));
    assert_eq!(
        a.open_entry("src/b.txt".into()),
        ArchiveContent::Text { text: long }
    );
    assert!(matches!(
        a.open_entry("p.png".into()),
        ArchiveContent::Image { .. }
    ));
    let ArchiveContent::Message { text } = a.open_entry("raw.bin".into()) else {
        panic!("binary")
    };
    assert_eq!(
        text,
        "Only UTF-8 text and images can be opened inside an archive."
    );
    // Damaged directory, no archive at all, an empty one.
    let mut cut = data;
    let at = cut.len() - 22 - 46 - 5;
    cut[at..at + 20].fill(1);
    assert_eq!(
        failure(ArchiveFile::open(cut, false)),
        ArchiveError::Damaged
    );
    assert_eq!(
        failure(ArchiveFile::open(vec![0; 100], false)),
        ArchiveError::NotAnArchive
    );
    assert_eq!(
        failure(ArchiveFile::open(zip(&[]), false)),
        ArchiveError::NotAnArchive
    );
    assert_eq!(
        ArchiveError::NotAnArchive.to_string(),
        "This archive has no readable entries."
    );
}

#[test]
fn limits_hold_before_anything_is_read() {
    let mut big = zip(&[("a.txt", "abc")]);
    let end = big.len() - 22;
    big[end + 10..end + 12].copy_from_slice(&2049u16.to_le_bytes());
    assert_eq!(
        failure(ArchiveFile::open(big, false)),
        ArchiveError::TooManyEntries
    );
    let mut big = zip(&[("a.txt", "abc")]);
    let size = big.len() - 22 - 46 - 5 + 24;
    big[size..size + 4].copy_from_slice(&(10 * 1024 * 1024 + 1u32).to_le_bytes());
    let a = ArchiveFile::open(big, false).unwrap();
    let text = "Entry previews are limited to 10 MB.".to_string();
    assert_eq!(
        a.open_entry("a.txt".into()),
        ArchiveContent::Message { text }
    );
}

#[test]
fn a_tar_is_read_with_or_without_gzip() {
    let data = tar(&[
        ("dir", b'5', ""),
        ("dir/a.txt", b'0', "hello"),
        ("link", b'2', ""),
        ("b.txt", 0, "x"),
    ]);
    for data in [gzip(&data), data] {
        let a = ArchiveFile::open(data, true).unwrap();
        assert_eq!(names(&a.folder(String::new())), ["dir", "b.txt"]);
        let dir = a.folder("dir/".into());
        assert_eq!(names(&dir), ["a.txt"]);
        let date = ArchiveDate::Instant {
            unix_ms: 1_000_000_000,
        };
        assert_eq!(dir.rows[0].modified, Some(date));
        let text = "hello".to_string();
        assert_eq!(
            a.open_entry("dir/a.txt".into()),
            ArchiveContent::Text { text }
        );
    }
    let mut binary = tar(&[("a", b'0', "x")]);
    binary[124] = 0x80;
    assert_eq!(
        failure(ArchiveFile::open(binary, true)),
        ArchiveError::UnsupportedTar
    );
    let mut letters = tar(&[("a", b'0', "x")]);
    letters[124..127].copy_from_slice(b"9zz");
    assert_eq!(
        failure(ArchiveFile::open(letters, true)),
        ArchiveError::Damaged
    );
}

const RELS: &str = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";

#[test]
fn a_workbook_gives_its_values() {
    let workbook = format!(
        r#"<workbook xmlns:r="{RELS}"><sheets><sheet name="One" sheetId="1" r:id="r1"/>
        <sheet name="Two" r:id="r2"/><sheet name="Lost" r:id="r9"/></sheets></workbook>"#
    );
    let data = zip(&[
        ("xl/workbook.xml", workbook.as_str()),
        (
            "xl/_rels/workbook.xml.rels",
            r#"<Relationships><Relationship Id="r1" Target="worksheets/sheet1.xml"/>
            <Relationship Id="r2" Target="/xl/worksheets/sheet2.xml"/></Relationships>"#,
        ),
        (
            "xl/sharedStrings.xml",
            "<sst><si><t>Name</t></si><si><r><t>A &amp; </t></r><r><t>B&#233;</t></r></si></sst>",
        ),
        (
            "xl/worksheets/sheet1.xml",
            r#"<x:worksheet xmlns:x="u"><x:sheetData><x:row r="1"><x:c r="A1" t="s"><x:v>0</x:v></x:c>
            <x:c r="C1" t="b"><x:v>1</x:v></x:c></x:row>
            <x:row r="3"><x:c r="B3" t="s"><x:v>1</x:v></x:c><x:c r="A3" t="inlineStr"><x:is><x:t>in</x:t></x:is></x:c>
            <x:c r="AY3"><x:v>9</x:v></x:c></x:row>
            <x:row r="501"><x:c r="A501"><x:v>9</x:v></x:c></x:row></x:sheetData></x:worksheet>"#,
        ),
        (
            "xl/worksheets/sheet2.xml",
            "<worksheet><sheetData/></worksheet>",
        ),
    ]);
    let sheets = read_spreadsheet(data).unwrap();
    assert_eq!(sheets.len(), 2);
    assert_eq!(
        sheets[0].rows,
        [
            vec!["Name", "", "TRUE"],
            vec!["", "", ""],
            vec!["in", "A & Bé", ""]
        ]
    );
    assert!(sheets[0].truncated_columns);
    assert!(sheets[1].rows.is_empty() && !sheets[1].truncated_columns);
    assert_eq!(
        read_spreadsheet(zip(&[("a", "b")])),
        Err(DocumentError::NoSheets)
    );
    let letters = [0, 25, 26, 701, 702].map(spreadsheet_column_name);
    assert_eq!(letters, ["A", "Z", "AA", "ZZ", "AAA"]);
}

#[test]
fn a_word_file_gives_its_pages() {
    let xml = r#"<w:document xmlns:w="u"><w:p><w:r><w:t>before</w:t></w:r></w:p><w:body>
        <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Title</w:t></w:r></w:p>
        <w:p><w:r><w:t>a</w:t><w:tab/><w:t>b</w:t><w:br/><w:t xml:space="preserve"> c</w:t></w:r></w:p>
        <w:p><w:r><w:br w:type="page"/><w:t>next</w:t></w:r></w:p>
        <w:p><w:r><w:lastRenderedPageBreak/><w:t>third</w:t></w:r></w:p></w:body></w:document>"#;
    let pages = read_word(zip(&[("word/document.xml", xml)])).unwrap();
    let texts: Vec<Vec<(&str, bool)>> = pages
        .iter()
        .map(|p| p.iter().map(|b| (b.text.as_str(), b.heading)).collect())
        .collect();
    assert_eq!(
        texts,
        [
            vec![("Title", true), ("a\tb\n c", false)],
            vec![("next", false)],
            vec![("third", false)]
        ]
    );
    assert_eq!(read_word(zip(&[("a", "b")])), Err(DocumentError::NoBody));
}

fn slide_xml(title: &str, line: &str, attributes: &str) -> String {
    format!(
        r#"<p:sld xmlns:p="u" xmlns:a="v" {attributes}><p:sp><p:nvSpPr><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr>
        <p:txBody><a:p><a:r><a:t>{title}</a:t></a:r></a:p></p:txBody></p:sp>
        <p:sp><p:txBody><a:p><a:r><a:t> {line} </a:t></a:r></a:p><a:p/></p:txBody></p:sp></p:sld>"#
    )
}

#[test]
fn slides_come_in_the_order_of_the_show() {
    let (one, two) = (
        slide_xml("One", "a", ""),
        slide_xml("Two", "b", r#"show="0""#),
    );
    let main = format!(
        r#"<p:presentation xmlns:p="u" xmlns:r="{RELS}"><p:sldIdLst><p:sldId id="256" r:id="b"/>
        <p:sldId id="257" r:id="a"/></p:sldIdLst></p:presentation>"#
    );
    let rels = r#"<Relationships><Relationship Id="a" Target="slides/slide1.xml"/>
        <Relationship Id="b" Target="slides/slide10.xml"/></Relationships>"#;
    let files = [
        ("ppt/slides/slide10.xml", two.as_str()),
        ("ppt/slides/slide1.xml", one.as_str()),
        ("ppt/presentation.xml", main.as_str()),
        ("ppt/_rels/presentation.xml.rels", rels),
    ];
    let slides = read_slides(zip(&files)).unwrap();
    assert_eq!((slides[0].title.as_str(), slides[0].hidden), ("Two", true));
    assert_eq!((slides[1].title.as_str(), slides[1].hidden), ("One", false));
    assert_eq!(slides[1].lines, ["a"]);
    // Without the list of the show, by number.
    let slides = read_slides(zip(&files[..2])).unwrap();
    assert_eq!(slides[0].title, "One");
    assert_eq!(
        read_slides(zip(&[("a", "b")])),
        Err(DocumentError::NoSlides)
    );
}

#[test]
fn a_book_gives_its_chapters() {
    let container = r#"<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>"#;
    let opf = r#"<package><manifest>
        <item id="c1" href="text/one%201.xhtml" media-type="application/xhtml+xml"/>
        <item id="c2" href="two.xhtml" media-type="application/xhtml+xml"/>
        <item id="img" href="x.png" media-type="image/png"/></manifest>
        <spine><itemref idref="c1"/><itemref idref="img"/><itemref idref="c2"/></spine></package>"#;
    let one = "<html><head><title>no</title></head><body><h1>Start</h1><div>loose<p>a&nbsp;b<br/>c</p></div>\
        <script>bad()</script></body></html>";
    let two = "<html><body><p>only text</p></body></html>";
    let book = |opf: &str| {
        zip(&[
            ("META-INF/container.xml", container),
            ("OEBPS/content.opf", opf),
            ("OEBPS/text/one 1.xhtml", one),
            ("OEBPS/two.xhtml", two),
        ])
    };
    let chapters = read_epub(book(opf)).unwrap();
    assert_eq!(
        (chapters[0].title.as_str(), chapters[1].title.as_str()),
        ("Start", "Chapter 2")
    );
    assert_eq!(chapters[0].spoken, "Start\nloose\na\u{A0}b\nc");
    assert!(chapters[0].blocks[0].heading && !chapters[0].blocks[1].heading);
    assert_eq!(read_epub(zip(&[("a", "b")])), Err(DocumentError::NoPackage));
    let empty = read_epub(book("<package><spine></spine></package>"));
    assert_eq!(empty, Err(DocumentError::NoChapters));
}

#[test]
fn a_notebook_gives_its_saved_outputs() {
    let json = r##"{"cells":[
        {"cell_type":"markdown","source":["# T\n","x"]},
        {"cell_type":"code","source":"1+1","outputs":[
            {"data":{"image/png":"QUJD\n","text/plain":"no"}},
            {"data":{"image/png":"***","text/html":["<b>","x</b>"]}},
            {"data":{"text/plain":"2"}},
            {"data":{"application/json":{}}},
            {"text":["out\n","put"]},
            {"ename":"ValueError","evalue":"bad"},
            {"other":1}]}]}"##;
    let cells = read_notebook(json.into()).unwrap();
    assert!(cells[0].is_markdown && cells[0].source == "# T\nx");
    let text = |t: &str| NotebookOutput::Text { text: t.into() };
    assert_eq!(
        cells[1].outputs,
        [
            NotebookOutput::Image {
                png: b"ABC".to_vec()
            },
            NotebookOutput::Html {
                source: "<b>x</b>".into()
            },
            text("2"),
            text("out\nput"),
            text("ValueError: bad"),
        ]
    );
    for json in ["{}", r#"{"cells":[]}"#, "x"] {
        assert_eq!(
            read_notebook(json.into()),
            Err(DocumentError::EmptyNotebook)
        );
    }
}

#[test]
fn counters_name_their_parts() {
    use DocumentPreviewKind::*;
    assert_eq!(document_counter(Spreadsheet, 0, 1), "1 / 1 sheet");
    assert_eq!(document_counter(Slides, 1, 7), "2 / 7 slides");
    assert_eq!(document_counter(Epub, 1, 7), "2 / 7");
    assert_eq!(document_preview_kind("a.TAR.GZ".into()), Some(Tar));
    assert_eq!(document_preview_kind("a.gz".into()), None);
}

#[test]
fn a_database_is_read_by_pages() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("x.db");
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute_batch(
        "CREATE TABLE \"we\"\"ird\" (id INTEGER, t TEXT, b BLOB, n);
         INSERT INTO \"we\"\"ird\"
           WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c WHERE i < 150)
           SELECT i, CASE i WHEN 1 THEN printf('%.*c', 1500, 'x') ELSE 't' END, x'00', NULL FROM c;
         CREATE TABLE empty (a);
         CREATE VIEW v AS SELECT 1.5 AS x;",
    )
    .unwrap();
    drop(db);
    let data = std::fs::read(&path).unwrap();
    let cache = tempfile::tempdir().unwrap();
    let cache_path = cache.path().to_string_lossy().into_owned();
    let p = SqlitePreview::open(data, cache_path.clone()).unwrap();
    assert_eq!(p.tables(), ["empty", "v", "we\"ird"]);
    assert!(!p.has_more_tables());
    let first = p.page("we\"ird".into(), 0);
    assert_eq!(first.columns, ["id", "t", "b", "n"]);
    assert_eq!(
        (first.total.as_str(), first.range.as_str()),
        ("150 rows", "1–100")
    );
    assert_eq!(
        (first.previous, first.next, first.rows.len()),
        (None, Some(100), 100)
    );
    assert_eq!(first.rows[0][1].chars().count(), 1025);
    assert_eq!(first.rows[0][2..], ["BLOB", "NULL"]);
    let last = p.page("we\"ird".into(), 100);
    assert_eq!(
        (last.range.as_str(), last.previous, last.next),
        ("101–150", Some(0), None)
    );
    assert_eq!(p.page("v".into(), 0).rows, [["1.5"]]);
    let empty = p.page("empty".into(), 0);
    assert_eq!(
        (empty.total.as_str(), empty.range.as_str()),
        ("0 rows", "0")
    );
    drop(p);
    assert_eq!(std::fs::read_dir(cache.path()).unwrap().count(), 0);
    let not_one = SqlitePreview::open(b"SQLite format 3 but no".to_vec(), cache_path);
    assert_eq!(not_one.err(), Some(DocumentError::NoTables));
    assert_eq!(std::fs::read_dir(cache.path()).unwrap().count(), 0);
}

// ---- Media and icons ----

#[test]
fn media_have_their_kind_and_name() {
    use InlineMediaKind::*;
    for (url, kind) in [
        ("https://h/a.MP4?x=1", Video),
        ("/tmp/a.opus", Audio),
        ("file:///a.pdf#p", File),
        ("https://h/a", Image),
        ("/a.png", Image),
    ] {
        assert_eq!(inline_media_kind(url.into()), kind, "{url}");
    }
    let name = |url: &str, alt: &str| inline_file_name(url.into(), alt.into());
    assert_eq!(name("https://h/a%20b.pdf?x", "alt"), "a b.pdf");
    assert_eq!(name("https://h", "alt"), "alt");
    assert_eq!(name("https://h/", ""), "Open file");
    assert_eq!(
        media_gallery_index(vec!["a".into(), "b".into()], "b".into()),
        1
    );
    assert_eq!(media_gallery_index(vec!["a".into()], "z".into()), 0);
}

#[test]
fn one_job_at_a_time_per_media() {
    let jobs = MediaJobs::new();
    let button = || jobs.save_button("u".into(), "Photos".into());
    assert_eq!((button().title.as_str(), button().enabled), ("Save", true));
    assert!(jobs.start("u".into(), MediaJob::SaveToLibrary));
    assert!(!jobs.start("u".into(), MediaJob::Share));
    assert!(jobs.start("v".into(), MediaJob::Share));
    assert_eq!(
        (button().title.as_str(), button().enabled),
        ("Saving…", false)
    );
    jobs.finish("u".into(), false);
    assert_eq!(button().title, "Save");
    jobs.start("u".into(), MediaJob::SaveToLibrary);
    jobs.finish("u".into(), true);
    assert_eq!(
        (button().title.as_str(), button().spoken.as_str()),
        ("Saved", "Saved to Photos")
    );
    jobs.finish("v".into(), true);
    assert_eq!(jobs.save_button("v".into(), "Photos".into()).title, "Save");
    let texts = media_save_texts(true, "Photos".into());
    assert_eq!(texts.failed_title, "Could not save video");
    assert_eq!(
        texts.no_access,
        "Allow Photos access in Settings to save media."
    );
}

#[test]
fn transparent_margins_are_trimmed() {
    let square = |from: usize, to: usize| -> Vec<u8> {
        let inside = |i: &usize| (from..to).contains(i);
        (0..100 * 100)
            .map(|p| {
                if inside(&(p % 100)) && inside(&(p / 100)) {
                    255
                } else {
                    0
                }
            })
            .collect()
    };
    let crop = icon_crop(square(20, 80), 100, 100);
    assert_eq!(
        crop,
        Some(IconCrop {
            x: 20,
            y: 20,
            side: 60
        })
    );
    assert_eq!(icon_crop(square(0, 100), 100, 100), None);
    assert_eq!(icon_crop(square(3, 97), 100, 100), None);
    assert_eq!(icon_crop(vec![0; 10_000], 100, 100), None);
    assert_eq!(icon_crop(vec![24; 64], 8, 8), None);
}

#[test]
fn icons_come_from_the_disk_then_from_the_machine() {
    let s = ProjectIconStore::new();
    let ids = || std::collections::HashMap::from([("Proj".to_string(), "p/1".to_string())]);
    assert!(s.sync("http://Mac:1".into(), ids()));
    let ask = || s.request(None, "Proj".into());
    let ProjectIconStep::ReadDisk {
        project_id,
        folder,
        image_file,
    } = ask()
    else {
        panic!("disk first")
    };
    assert_eq!(folder, "fondation-project-icons/http___mac_1");
    assert_eq!(
        (project_id.as_str(), image_file.as_str()),
        ("p/1", "p_1.img")
    );
    let step = s.disk_read("p/1".into(), true);
    let ProjectIconStep::Fetch {
        call,
        base,
        use_etag,
        ..
    } = step
    else {
        panic!("then the machine")
    };
    assert_eq!(
        (call.path.as_str(), use_etag),
        ("/api/projects/p%2F1/icon", true)
    );
    assert_eq!(ask(), ProjectIconStep::Nothing);
    let answer = |status, drawn| s.fetched("p/1".into(), base.clone(), status, drawn);
    assert_eq!(answer(304, false), ProjectIconAnswer::Keep);
    // Once per session.
    assert_eq!(ask(), ProjectIconStep::Nothing);
    s.invalidate("p/1".into());
    assert!(matches!(ask(), ProjectIconStep::ReadDisk { .. }));
    let step = s.disk_read("p/1".into(), false);
    assert!(matches!(
        step,
        ProjectIconStep::Fetch {
            use_etag: false,
            ..
        }
    ));
    assert_eq!(answer(404, false), ProjectIconAnswer::Remove);
    assert_eq!(ask(), ProjectIconStep::Nothing);
    // An answer of the machine before does not count.
    assert!(s.sync("http://other".into(), ids()));
    assert_eq!(answer(200, true), ProjectIconAnswer::Keep);
    assert!(matches!(ask(), ProjectIconStep::ReadDisk { .. }));
    assert_eq!(s.request(None, "?".into()), ProjectIconStep::Nothing);
}
