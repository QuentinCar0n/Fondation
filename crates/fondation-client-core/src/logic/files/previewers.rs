//! Which preview a file gets, its icon and the texts of its bar (`Previewers/`,
//! `SurfaceViews.swift`).

use super::documents::DocumentPreviewKind;
use crate::logic::markdown::file_size;
use crate::logic::swift;
use crate::logic::swift_text::path_extension;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FilePreviewer {
    Image,
    Pdf,
    Document {
        kind: DocumentPreviewKind,
    },
    /// The bytes of a file nothing else can show.
    Hex,
    Mermaid,
    Html,
    Csv,
    Markdown,
    Source,
}

pub(crate) fn extension(path: &str) -> String {
    path_extension(path).to_lowercase()
}

fn is_image(path: &str) -> bool {
    matches!(
        extension(path).as_str(),
        "png" | "jpg" | "jpeg" | "gif" | "webp" | "heic" | "bmp" | "tif" | "tiff" | "ico"
    )
}

/// The previewer of a file. `is_binary`: the machine found no text in it. A previewer of an
/// extension comes before the built-in ones only with a score above theirs: image 100, PDF 90,
/// document 80, hex 70, Mermaid, HTML and CSV 60, Markdown 50, source 1.
#[uniffi::export]
pub fn file_previewer(path: String, is_binary: bool) -> FilePreviewer {
    if is_image(&path) {
        return FilePreviewer::Image;
    }
    if path.to_lowercase().ends_with(".pdf") {
        return FilePreviewer::Pdf;
    }
    if let Some(kind) = super::documents::document_preview_kind(path.clone()) {
        return FilePreviewer::Document { kind };
    }
    if is_binary {
        return FilePreviewer::Hex;
    }
    match extension(&path).as_str() {
        "mmd" | "mermaid" => FilePreviewer::Mermaid,
        "html" | "htm" => FilePreviewer::Html,
        "csv" | "tsv" => FilePreviewer::Csv,
        "md" | "markdown" | "mdx" => FilePreviewer::Markdown,
        _ => FilePreviewer::Source,
    }
}

/// Score of the previewer above, to compare with one of an extension (an equal score goes to the
/// built-in one). A previewer loads 50 MiB at most.
#[uniffi::export]
pub fn file_previewer_score(previewer: FilePreviewer) -> u32 {
    match previewer {
        FilePreviewer::Image => 100,
        FilePreviewer::Pdf => 90,
        FilePreviewer::Document { .. } => 80,
        FilePreviewer::Hex => 70,
        FilePreviewer::Mermaid | FilePreviewer::Html | FilePreviewer::Csv => 60,
        FilePreviewer::Markdown => 50,
        FilePreviewer::Source => 1,
    }
}

/// What the panel shows for an open file.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FilePane {
    Image,
    Pdf,
    Document {
        kind: DocumentPreviewKind,
    },
    Hex,
    /// "No preview for this file", or a spinner while the bytes load, with `binary_note`.
    Placeholder,
    Editor,
    Mermaid,
    Html,
    Csv,
    Markdown,
    Source,
}

/// The view of the panel and the texts of its bar.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FilePreviewState {
    pub pane: FilePane,
    /// The bytes must be read (`ProjectFileCall::ReadRaw`).
    pub needs_bytes: bool,
    /// The button that changes between the source and the drawing, none for a file with one view.
    pub toggle: Option<String>,
    /// Text files only.
    pub can_edit: bool,
    /// Text files only, and not over a drawn Markdown.
    pub can_find: bool,
    /// "Binary file (1.2 MB)".
    pub binary_note: String,
}

/// `rendered`: the drawing is chosen (true again when another file opens). `has_bytes`: they were
/// read.
#[uniffi::export]
pub fn file_preview_state(
    path: String,
    is_binary: bool,
    size_bytes: u64,
    has_bytes: bool,
    editing: bool,
    rendered: bool,
) -> FilePreviewState {
    let previewer = file_previewer(path, is_binary);
    let pane = match previewer {
        FilePreviewer::Image => FilePane::Image,
        FilePreviewer::Pdf if has_bytes => FilePane::Pdf,
        FilePreviewer::Document { kind } if has_bytes => FilePane::Document { kind },
        FilePreviewer::Hex if has_bytes => FilePane::Hex,
        _ if is_binary => FilePane::Placeholder,
        _ if editing => FilePane::Editor,
        FilePreviewer::Mermaid if rendered => FilePane::Mermaid,
        FilePreviewer::Html if rendered => FilePane::Html,
        FilePreviewer::Csv if rendered => FilePane::Csv,
        FilePreviewer::Markdown if rendered => FilePane::Markdown,
        _ => FilePane::Source,
    };
    let labels = match previewer {
        FilePreviewer::Mermaid => Some(("Show Mermaid source", "Show rendered diagram")),
        FilePreviewer::Html => Some(("Show HTML source", "Show rendered page")),
        FilePreviewer::Csv => Some(("Show source", "Show table")),
        FilePreviewer::Markdown => Some(("Show markdown source", "Show rendered markdown")),
        _ => None,
    };
    FilePreviewState {
        pane,
        needs_bytes: is_binary
            || matches!(
                previewer,
                FilePreviewer::Image | FilePreviewer::Pdf | FilePreviewer::Document { .. }
            ),
        toggle: labels
            .filter(|_| !is_binary)
            .map(|(source, drawing)| if rendered { source } else { drawing }.into()),
        can_edit: !is_binary,
        can_find: !is_binary && pane != FilePane::Markdown,
        binary_note: format!("Binary file ({})", file_size(size_bytes)),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FileTint {
    /// Green of the added lines.
    Added,
    /// The muted text.
    Muted,
    Color {
        rgb: u32,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FileIcon {
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    pub tint: FileTint,
}

pub(crate) fn icon(name: &str) -> FileIcon {
    let lower = name.to_lowercase();
    let ends = |list: &[&str]| list.iter().any(|e| lower.ends_with(e));
    let color = |rgb| FileTint::Color { rgb };
    let (symbol, tint) = if ends(&[".md"]) {
        ("arrow.down.doc", FileTint::Added)
    } else if lower == ".gitignore" || lower == ".gitattributes" {
        ("diamond.fill", color(0xE0623B))
    } else if ends(&[".swift"]) {
        ("swift", color(0xF05138))
    } else if ends(&[".rs"]) {
        ("gearshape", color(0xDEA584))
    } else if ends(&[".json", ".toml", ".yml", ".yaml"]) {
        ("curlybraces", color(0xCBCB41))
    } else if is_image(&lower) || ends(&[".svg"]) {
        ("photo", color(0xA074C4))
    } else {
        ("doc", FileTint::Muted)
    };
    FileIcon {
        symbol: symbol.into(),
        tint,
    }
}

/// Icon of a file name in the tree and the search.
#[uniffi::export]
pub fn file_icon(name: String) -> FileIcon {
    icon(&name)
}

/// The table of a CSV or TSV file: 500 rows at most, the first one is the header. Quotes are not
/// read. The separator is a tab when the text has one and no comma.
#[uniffi::export]
pub fn csv_table(text: String) -> Vec<Vec<String>> {
    let separator = if text.contains('\t') && !text.contains(',') {
        '\t'
    } else {
        ','
    };
    swift::lines(&text)
        .take(500)
        .map(|l| l.split(separator).map(Into::into).collect())
        .collect()
}

/// How long a message of the panel stays ("Could not read file"), and the text while a file was
/// asked for and did not come.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FilePanelTexts {
    pub toast_ms: u32,
    pub unreadable: String,
    pub checking: String,
}

#[uniffi::export]
pub fn file_panel_texts() -> FilePanelTexts {
    FilePanelTexts {
        toast_ms: 2_400,
        unreadable: "Could not read file".into(),
        checking: "Checking file access...".into(),
    }
}
