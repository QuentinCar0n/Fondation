//! What the panel shows of the Office files, the books and the notebooks: their text, read from
//! the bytes (`DocumentParsers.swift`, `FilePreviewExtras.swift`). Nothing in them is run.

use std::collections::{BTreeMap, HashMap};

use base64::Engine;
use serde_json::{Map, Value};

use super::archives::Zip;
use super::previewers::extension;
use super::xml::{Xml, walk};
use crate::logic::percent::decode_or_raw;
use crate::logic::swift::{self, str_of};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DocumentPreviewKind {
    Spreadsheet,
    Word,
    Slides,
    Epub,
    Archive,
    Tar,
    Sqlite,
    Notebook,
    Font,
}

#[uniffi::export]
pub fn document_preview_kind(path: String) -> Option<DocumentPreviewKind> {
    use DocumentPreviewKind::*;
    let lower = path.to_lowercase();
    if [".tar.gz", ".tgz", ".tar"]
        .iter()
        .any(|e| lower.ends_with(e))
    {
        return Some(Tar);
    }
    Some(match extension(&path).as_str() {
        "xlsx" | "xlsm" => Spreadsheet,
        "docx" | "docm" => Word,
        "pptx" | "pptm" => Slides,
        "epub" => Epub,
        "zip" | "jar" | "whl" | "apk" | "ipa" | "xpi" | "nupkg" | "aar" => Archive,
        "sqlite" | "sqlite3" | "db" | "db3" => Sqlite,
        "ipynb" => Notebook,
        "ttf" | "otf" | "ttc" => Font,
        _ => return None,
    })
}

/// The document has nothing to show. The text is for the user.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum DocumentError {
    #[error("This workbook has no sheets or too many sheets to preview.")]
    NoSheets,
    #[error("This Word document has no readable body.")]
    NoBody,
    #[error("Could not render this Office document.")]
    NoSlides,
    #[error("This EPUB has no readable package.")]
    NoPackage,
    #[error("This EPUB has no readable chapters or image pages.")]
    NoChapters,
    #[error("This notebook is empty.")]
    EmptyNotebook,
    #[error("This database has no readable tables.")]
    NoTables,
}

/// Folder of a path inside a ZIP, "" at the root.
fn dir_of(part: &str) -> &str {
    part.rsplit_once('/').map_or("", |(dir, _)| dir)
}

/// `../media/x.png` seen from a folder.
fn resolve(base: &str, target: &str) -> String {
    if let Some(from_root) = target.strip_prefix('/') {
        return from_root.into();
    }
    let mut parts: Vec<&str> = base.split('/').filter(|p| !p.is_empty()).collect();
    for part in target.split('/').filter(|p| !p.is_empty()) {
        match part {
            ".." => {
                parts.pop();
            }
            "." => {}
            _ => parts.push(part),
        }
    }
    parts.join("/")
}

/// The parts of an Office file that another part names, by id.
fn relations(zip: &Zip, part: &str) -> HashMap<String, String> {
    let (dir, name) = part.rsplit_once('/').unwrap_or(("", part));
    let slash = if dir.is_empty() { "" } else { "/" };
    let mut out = HashMap::new();
    let Some(d) = zip.read(&format!("{dir}{slash}_rels/{name}.rels")) else {
        return out;
    };
    walk(&d, |x| {
        if let Xml::Start("Relationship", a) = x
            && let (Some(id), Some(target)) = (a.get("Id"), a.get("Target"))
        {
            out.insert(id.into(), resolve(dir, target));
        }
    });
    out
}

/// Text one document may give. A file of a few KB can name one long text thousands of times;
/// an honest full sheet stays far below. Past it, cells and lines are empty.
const MAX_TEXT: usize = 64 << 20;

struct Budget(usize);

impl Budget {
    fn new() -> Self {
        Budget(MAX_TEXT)
    }

    fn take(&mut self, text: &str) -> String {
        if text.len() > self.0 {
            self.0 = 0;
            return String::new();
        }
        self.0 -= text.len();
        text.into()
    }

    fn is_spent(&self) -> bool {
        self.0 == 0
    }
}

// ---- Workbook ----

const MAX_ROWS: usize = 500;
const MAX_COLUMNS: usize = 50;

/// The values of a sheet: no format, no date, no formula.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SpreadsheetSheet {
    pub name: String,
    /// Every row has the same length; empty when the sheet is.
    pub rows: Vec<Vec<String>>,
    /// "This sheet has values beyond the previewed columns."
    pub truncated_columns: bool,
}

/// Column of a cell, from the letters of `BC12`.
fn column(reference: &str) -> usize {
    let letters = reference.bytes().map(|b| b.to_ascii_uppercase());
    let n = letters
        .take_while(u8::is_ascii_uppercase)
        .fold(0usize, |n, b| {
            n.saturating_mul(26)
                .saturating_add(usize::from(b - b'A') + 1)
        });
    n.saturating_sub(1)
}

/// Letters above a column: A, Z, AA.
#[uniffi::export]
pub fn spreadsheet_column_name(index: u32) -> String {
    let mut n = index + 1;
    let mut letters = Vec::new();
    while n > 0 {
        letters.push(b'A' + ((n - 1) % 26) as u8);
        n = (n - 1) / 26;
    }
    letters.iter().rev().map(|b| char::from(*b)).collect()
}

/// The sheets of an xlsx file, 500 rows and 50 columns at most.
#[uniffi::export]
pub fn read_spreadsheet(data: Vec<u8>) -> Result<Vec<SpreadsheetSheet>, DocumentError> {
    let zip = Zip::open(data).map_err(|_| DocumentError::NoSheets)?;
    let shared = shared_strings(&zip);
    let relations = relations(&zip, "xl/workbook.xml");
    let mut parts: Vec<(String, &String)> = Vec::new();
    if let Some(d) = zip.read("xl/workbook.xml") {
        walk(&d, |x| {
            if let Xml::Start("sheet", a) = x
                && let Some(name) = a.get("name")
                && let Some(part) = a.relation().and_then(|id| relations.get(id))
            {
                parts.push((name.into(), part));
            }
        });
    }
    if parts.is_empty() {
        return Err(DocumentError::NoSheets);
    }
    let sheets = parts.into_iter();
    let mut budget = Budget::new();
    Ok(sheets
        .map(|(name, part)| {
            let (rows, truncated_columns) = zip
                .read(part)
                .map(|d| sheet(&d, &shared, &mut budget))
                .unwrap_or_default();
            SpreadsheetSheet {
                name,
                rows,
                truncated_columns,
            }
        })
        .collect())
}

fn shared_strings(zip: &Zip) -> Vec<String> {
    let mut out = Vec::new();
    let (mut cur, mut in_text, mut in_item) = (String::new(), false, false);
    if let Some(d) = zip.read("xl/sharedStrings.xml") {
        walk(&d, |x| match x {
            Xml::Start("si", _) => {
                in_item = true;
                cur.clear();
            }
            Xml::Start("t", _) => in_text = true,
            Xml::Text(t) if in_item && in_text => cur.push_str(t),
            Xml::End("t") => in_text = false,
            Xml::End("si") => {
                out.push(std::mem::take(&mut cur));
                in_item = false;
            }
            _ => {}
        });
    }
    out
}

fn sheet(xml: &[u8], shared: &[String], budget: &mut Budget) -> (Vec<Vec<String>>, bool) {
    let mut grid: BTreeMap<usize, BTreeMap<usize, String>> = BTreeMap::new();
    let mut truncated = false;
    let (mut reference, mut kind, mut value) = (String::new(), String::new(), String::new());
    let (mut in_value, mut in_inline) = (false, false);
    let mut row_index = 0i64;
    walk(xml, |x| match x {
        Xml::Start("row", a) => {
            let r = a.get("r").and_then(|r| r.parse().ok());
            row_index = r.unwrap_or(row_index.saturating_add(1));
        }
        Xml::Start("c", a) => {
            reference = a.get("r").unwrap_or_default().into();
            kind = a.get("t").unwrap_or_default().into();
            value.clear();
        }
        Xml::Start("v", _) => in_value = true,
        Xml::Start("is", _) => in_inline = true,
        Xml::Start("t", _) if in_inline => in_value = true,
        Xml::Text(t) if in_value => value.push_str(t),
        Xml::End("v" | "t") => in_value = false,
        Xml::End("is") => in_inline = false,
        Xml::End("c") => {
            let digits = reference.trim_start_matches(char::is_alphabetic);
            let row = digits.parse::<i64>().unwrap_or(row_index).max(1) as usize - 1;
            if row >= MAX_ROWS {
                return;
            }
            let col = column(&reference);
            if col >= MAX_COLUMNS {
                truncated = true;
                return;
            }
            let text = match kind.as_str() {
                "s" => {
                    let text = value.parse().ok().and_then(|i: usize| shared.get(i));
                    budget.take(text.unwrap_or(&value))
                }
                "b" => if value == "1" { "TRUE" } else { "FALSE" }.into(),
                _ => budget.take(&value),
            };
            if !text.is_empty() {
                grid.entry(row).or_default().insert(col, text);
            }
        }
        _ => {}
    });
    let height = grid.keys().next_back().map_or(0, |r| r + 1);
    let last = |row: &BTreeMap<usize, String>| row.keys().next_back().map_or(0, |c| c + 1);
    let width = grid.values().map(last).max().unwrap_or(0);
    let rows = (0..height)
        .map(|r| {
            let mut cells = vec![String::new(); width];
            for (c, text) in grid.remove(&r).unwrap_or_default() {
                cells[c] = text;
            }
            cells
        })
        .collect();
    (rows, truncated)
}

// ---- Text documents ----

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DocumentParagraph {
    pub text: String,
    pub heading: bool,
}

/// The pages of a docx file: paragraphs only, tables flattened, cut where Word broke the page.
#[uniffi::export]
pub fn read_word(data: Vec<u8>) -> Result<Vec<Vec<DocumentParagraph>>, DocumentError> {
    let zip = Zip::open(data).map_err(|_| DocumentError::NoBody)?;
    let d = zip.read("word/document.xml").ok_or(DocumentError::NoBody)?;
    let mut pages: Vec<Vec<DocumentParagraph>> = vec![vec![]];
    let (mut cur, mut heading) = (String::new(), false);
    let (mut in_text, mut in_body) = (false, false);
    walk(&d, |x| match x {
        Xml::Start("body", _) => in_body = true,
        Xml::Start("p", _) => {
            cur.clear();
            heading = false;
        }
        Xml::Start("pStyle", a) => {
            let style = a.get("w:val").or(a.get("val")).unwrap_or_default();
            let style = style.to_lowercase();
            heading |= style.starts_with("heading") || style == "title";
        }
        Xml::Start("t", _) => in_text = true,
        Xml::Start("tab", _) => cur.push('\t'),
        Xml::Start("br", a) => {
            if a.get("w:type").or(a.get("type")) == Some("page") {
                pages.push(vec![]);
            } else {
                cur.push('\n');
            }
        }
        Xml::Start("lastRenderedPageBreak", _) if pages.last().is_some_and(|p| !p.is_empty()) => {
            pages.push(vec![]);
        }
        Xml::Text(t) if in_text => cur.push_str(t),
        Xml::End("t") => in_text = false,
        Xml::End("p") if in_body => {
            if let Some(page) = pages.last_mut() {
                page.push(DocumentParagraph {
                    text: cur.clone(),
                    heading,
                });
            }
        }
        _ => {}
    });
    pages.retain(|p| !p.is_empty());
    if pages.is_empty() {
        return Err(DocumentError::NoBody);
    }
    Ok(pages)
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DocumentSlide {
    pub title: String,
    pub lines: Vec<String>,
    /// "Hidden slide": the show skips it.
    pub hidden: bool,
}

/// The slides of a pptx file, text only.
#[uniffi::export]
pub fn read_slides(data: Vec<u8>) -> Result<Vec<DocumentSlide>, DocumentError> {
    const MAIN: &str = "ppt/presentation.xml";
    let zip = Zip::open(data).map_err(|_| DocumentError::NoSlides)?;
    let relations = relations(&zip, MAIN);
    let mut order: Vec<String> = Vec::new();
    if let Some(d) = zip.read(MAIN) {
        walk(&d, |x| {
            if let Xml::Start("sldId", a) = x {
                order.extend(a.relation().and_then(|id| relations.get(id)).cloned());
            }
        });
    }
    if order.is_empty() {
        let is_slide = |p: &&String| p.starts_with("ppt/slides/slide") && p.ends_with(".xml");
        order = zip
            .entries
            .iter()
            .map(|e| &e.path)
            .filter(is_slide)
            .cloned()
            .collect();
        order.sort_by_key(|p| {
            let digits: String = p.chars().filter(|c| swift::is_number(*c)).collect();
            digits.parse::<i64>().unwrap_or(0)
        });
    }
    let mut budget = Budget::new();
    let slides: Vec<_> = order
        .iter()
        .map_while(|part| (!budget.is_spent()).then(|| Some(slide(&zip.read(part)?, &mut budget))))
        .flatten()
        .collect();
    if slides.is_empty() {
        return Err(DocumentError::NoSlides);
    }
    Ok(slides)
}

fn slide(xml: &[u8], budget: &mut Budget) -> DocumentSlide {
    let mut out = DocumentSlide {
        title: String::new(),
        lines: vec![],
        hidden: false,
    };
    let (mut cur, mut in_text, mut is_title) = (String::new(), false, false);
    walk(xml, |x| match x {
        Xml::Start("sld", a) => out.hidden = matches!(a.get("show"), Some("0" | "false")),
        Xml::Start("ph", a) => is_title |= matches!(a.get("type"), Some("title" | "ctrTitle")),
        Xml::Start("sp", _) => is_title = false,
        Xml::Start("p", _) => cur.clear(),
        Xml::Start("t", _) => in_text = true,
        Xml::Text(t) if in_text => cur.push_str(t),
        Xml::End("t") => in_text = false,
        Xml::End("p") => {
            let line = swift::trim_spaces(&cur);
            if line.is_empty() {
            } else if is_title && out.title.is_empty() {
                out.title = budget.take(line);
            } else {
                out.lines.push(budget.take(line));
            }
        }
        _ => {}
    });
    out
}

// ---- Books ----

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct EpubChapter {
    /// Its first heading, else "Chapter 3".
    pub title: String,
    pub blocks: Vec<DocumentParagraph>,
    /// The blocks one under the other, to read aloud.
    pub spoken: String,
}

/// The chapters of an EPUB book, text only.
#[uniffi::export]
pub fn read_epub(data: Vec<u8>) -> Result<Vec<EpubChapter>, DocumentError> {
    use DocumentError::{NoChapters, NoPackage};
    let zip = Zip::open(data).map_err(|_| NoPackage)?;
    let container = zip.read("META-INF/container.xml").ok_or(NoPackage)?;
    let mut package = String::new();
    walk(&container, |x| {
        if let Xml::Start("rootfile", a) = x
            && package.is_empty()
        {
            package = a.get("full-path").unwrap_or_default().into();
        }
    });
    let opf = zip.read(&package).ok_or(NoPackage)?;
    let mut manifest: HashMap<String, (String, String)> = HashMap::new();
    let mut spine: Vec<String> = Vec::new();
    walk(&opf, |x| match x {
        Xml::Start("item", a) => {
            if let (Some(id), Some(href)) = (a.get("id"), a.get("href")) {
                let path = resolve(dir_of(&package), &decode_or_raw(href));
                let kind = a.get("media-type").unwrap_or_default();
                manifest.insert(id.into(), (path, kind.into()));
            }
        }
        Xml::Start("itemref", a) => spine.extend(a.get("idref").map(Into::into)),
        _ => {}
    });
    if spine.is_empty() || spine.len() > 2000 {
        return Err(NoChapters);
    }
    let mut chapters: Vec<EpubChapter> = Vec::new();
    let mut budget = Budget::new();
    for id in &spine {
        if budget.is_spent() {
            break;
        }
        let page = manifest.get(id).filter(|(_, kind)| kind.contains("html"));
        let Some(d) = page.and_then(|(path, _)| zip.read(path)) else {
            continue;
        };
        let (title, blocks) = chapter(&d);
        if blocks.is_empty() {
            continue;
        }
        let texts: Vec<&str> = blocks.iter().map(|b| b.text.as_str()).collect();
        let spoken = budget.take(&texts.join("\n"));
        if spoken.is_empty() {
            break;
        }
        chapters.push(EpubChapter {
            spoken,
            title: title.unwrap_or_else(|| format!("Chapter {}", chapters.len() + 1)),
            blocks,
        });
    }
    if chapters.is_empty() {
        return Err(NoChapters);
    }
    Ok(chapters)
}

fn chapter(xml: &[u8]) -> (Option<String>, Vec<DocumentParagraph>) {
    #[derive(Default)]
    struct Page {
        title: Option<String>,
        blocks: Vec<DocumentParagraph>,
        cur: String,
        heading: bool,
        skip: u32,
    }
    impl Page {
        fn flush(&mut self) {
            let text = swift::trim(&self.cur);
            if !text.is_empty() {
                if self.heading && self.title.is_none() {
                    self.title = Some(text.into());
                }
                self.blocks.push(DocumentParagraph {
                    text: text.into(),
                    heading: self.heading,
                });
            }
            self.cur.clear();
            self.heading = false;
        }
    }
    let is_heading = |tag: &str| matches!(tag, "h1" | "h2" | "h3" | "h4" | "h5" | "h6");
    let is_block = |tag: &str| {
        is_heading(tag) || matches!(tag, "p" | "div" | "li" | "blockquote" | "pre" | "tr")
    };
    let is_hidden = |tag: &str| matches!(tag, "head" | "script" | "style");
    let mut page = Page::default();
    walk(xml, |x| match x {
        Xml::Start(name, _) => {
            let tag = name.to_lowercase();
            page.skip += u32::from(is_hidden(&tag));
            if is_block(&tag) {
                page.flush();
                page.heading = is_heading(&tag);
            }
            if tag == "br" {
                page.cur.push('\n');
            }
        }
        Xml::Text(t) if page.skip == 0 => page.cur.push_str(t),
        Xml::Text(_) => {}
        Xml::End(name) => {
            let tag = name.to_lowercase();
            if is_hidden(&tag) {
                page.skip = page.skip.saturating_sub(1);
            }
            if is_block(&tag) {
                page.flush();
            }
        }
    });
    page.flush();
    (page.title, page.blocks)
}

// ---- Notebooks ----

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum NotebookOutput {
    Text {
        text: String,
    },
    /// Shown as text, never as a page.
    Html {
        source: String,
    },
    Image {
        png: Vec<u8>,
    },
}

/// Saved outputs only. Code is never executed.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct NotebookCell {
    /// Else code or raw text, in the code font.
    pub is_markdown: bool,
    pub source: String,
    pub outputs: Vec<NotebookOutput>,
}

/// A text, or a list of texts put together.
fn joined(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(a)) => {
            let parts: Option<Vec<&str>> = a.iter().map(Value::as_str).collect();
            parts.unwrap_or_default().concat()
        }
        _ => String::new(),
    }
}

/// `as? [[String: Any]]`: a list where one item is not an object is no list.
fn objects(v: Option<&Value>) -> Option<Vec<&Map<String, Value>>> {
    v?.as_array()?.iter().map(Value::as_object).collect()
}

fn notebook_output(o: &Map<String, Value>) -> Option<NotebookOutput> {
    if let Some(data) = o.get("data").and_then(Value::as_object) {
        let png = data.get("image/png").and_then(|png| {
            let text = joined(Some(png)).replace('\n', "");
            base64::engine::general_purpose::STANDARD.decode(text).ok()
        });
        if let Some(png) = png {
            return Some(NotebookOutput::Image { png });
        }
        if let Some(html) = data.get("text/html") {
            return Some(NotebookOutput::Html {
                source: joined(Some(html)),
            });
        }
        let text = joined(Some(data.get("text/plain")?));
        return Some(NotebookOutput::Text { text });
    }
    if let Some(text) = o.get("text") {
        let text = joined(Some(text));
        return Some(NotebookOutput::Text { text });
    }
    let value = str_of(o, "evalue").unwrap_or_default();
    Some(NotebookOutput::Text {
        text: format!("{}: {value}", str_of(o, "ename")?),
    })
}

/// The cells of an ipynb file. 40 are drawn at first, 40 more at each tap.
#[uniffi::export]
pub fn read_notebook(data: Vec<u8>) -> Result<Vec<NotebookCell>, DocumentError> {
    let root: Value = serde_json::from_slice(&data).map_err(|_| DocumentError::EmptyNotebook)?;
    let cells = objects(root.get("cells")).filter(|c| !c.is_empty());
    let cell = |c: &Map<String, Value>| NotebookCell {
        is_markdown: str_of(c, "cell_type") == Some("markdown"),
        source: joined(c.get("source")),
        outputs: objects(c.get("outputs"))
            .unwrap_or_default()
            .into_iter()
            .filter_map(notebook_output)
            .collect(),
    };
    let cells = cells.ok_or(DocumentError::EmptyNotebook)?;
    Ok(cells.into_iter().map(cell).collect())
}

/// The counter between "Previous" and "Next": "2 / 7 sheets".
#[uniffi::export]
pub fn document_counter(kind: DocumentPreviewKind, index: u32, count: u32) -> String {
    let (one, many) = match kind {
        DocumentPreviewKind::Spreadsheet => (" sheet", " sheets"),
        DocumentPreviewKind::Word => (" page", " pages"),
        DocumentPreviewKind::Slides => (" slide", " slides"),
        _ => ("", ""),
    };
    format!(
        "{} / {count}{}",
        index + 1,
        if count == 1 { one } else { many }
    )
}
