//! Files that go into a message: their kind, the limits, and why one was left out
//! (`AttachmentIntake.swift`, `IncomingShareIntake.swift`).

use crate::logic::swift::count;
use crate::logic::swift_text::{last_path_component, path_extension};

const MIB: u64 = 1024 * 1024;
const MAX_COUNT: usize = 100;
const MAX_FILE: u64 = 50 * MIB;
const MAX_IMAGE: u64 = 10 * MIB;
const MAX_IMAGES: u64 = 80 * MIB;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum AttachmentKind {
    Image,
    Video,
    Audio,
    Pdf,
    Code,
    Text,
    Archive,
    Spreadsheet,
    Presentation,
    Document,
    Other,
}

/// How an attachment is drawn.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AttachmentLook {
    pub kind: AttachmentKind,
    /// SF Symbol of the Apple apps.
    pub symbol: String,
    /// Color of the icon.
    pub tint: u32,
    /// Under the name: "PDF", "SWIFT", or "File".
    pub badge: String,
}

fn kind(filename: &str, mime: &str) -> AttachmentKind {
    use AttachmentKind::*;
    let ext = path_extension(filename).to_lowercase();
    let ext = ext.as_str();
    let base = last_path_component(filename).to_lowercase();
    let is = |list: &[&str]| list.contains(&ext);
    if mime.starts_with("image/")
        || is(&[
            "png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tiff", "bmp", "svg",
        ])
    {
        return if ext == "svg" { Code } else { Image };
    }
    if mime.starts_with("video/") || is(&["mov", "mp4", "m4v", "avi", "mkv", "webm"]) {
        return Video;
    }
    if mime.starts_with("audio/") || is(&["mp3", "m4a", "wav", "aac", "flac", "ogg", "aiff"]) {
        return Audio;
    }
    if mime == "application/pdf" || ext == "pdf" {
        return Pdf;
    }
    if is(&["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "zst"]) || mime.contains("zip") {
        return Archive;
    }
    if is(&["csv", "tsv", "xls", "xlsx", "numbers", "ods"]) {
        return Spreadsheet;
    }
    if is(&["ppt", "pptx", "key", "odp"]) {
        return Presentation;
    }
    if is(&["doc", "docx", "pages", "odt", "epub"]) {
        return Document;
    }
    if is(CODE) || base == "dockerfile" || base == "makefile" {
        return Code;
    }
    if is(&[
        "txt", "md", "markdown", "rtf", "log", "rst", "tex", "srt", "vtt",
    ]) || mime.starts_with("text/")
    {
        return Text;
    }
    Other
}

const CODE: &[&str] = &[
    "swift",
    "rs",
    "go",
    "py",
    "js",
    "jsx",
    "ts",
    "tsx",
    "mjs",
    "cjs",
    "c",
    "h",
    "cc",
    "cpp",
    "hpp",
    "m",
    "mm",
    "java",
    "kt",
    "kts",
    "rb",
    "php",
    "cs",
    "sh",
    "zsh",
    "bash",
    "fish",
    "sql",
    "html",
    "css",
    "scss",
    "vue",
    "svelte",
    "json",
    "yaml",
    "yml",
    "toml",
    "xml",
    "plist",
    "gradle",
    "lua",
    "dart",
    "zig",
    "ex",
    "exs",
    "hs",
    "scala",
    "r",
    "pl",
    "ini",
    "env",
    "dockerfile",
    "makefile",
    "proto",
    "graphql",
    "ipynb",
];

fn badge(filename: &str, mime: &str) -> String {
    let ext = path_extension(filename);
    if mime == "application/pdf" {
        "PDF".into()
    } else if ext.is_empty() || count(ext) > 8 {
        "File".into()
    } else {
        ext.to_uppercase()
    }
}

#[uniffi::export]
pub fn attachment_look(filename: String, mime: String) -> AttachmentLook {
    use AttachmentKind::*;
    let kind = kind(&filename, &mime);
    let (symbol, tint) = match kind {
        Image => ("photo", 0x5C9EFA),
        Video => ("play.rectangle.fill", 0xB073FA),
        Audio => ("waveform", 0xFA739E),
        Pdf => ("doc.richtext.fill", 0xF2544A),
        Code => ("chevron.left.forwardslash.chevron.right", 0x529EFA),
        Text => ("doc.text.fill", 0x9EA3AD),
        Archive => ("doc.zipper", 0xF5AD3B),
        Spreadsheet => ("tablecells.fill", 0x40BF73),
        Presentation => ("rectangle.on.rectangle.angled.fill", 0xFA8C3D),
        Document => ("doc.fill", 0x4D85F2),
        Other => ("doc.fill", 0x8C919E),
    };
    AttachmentLook {
        kind,
        symbol: symbol.into(),
        tint,
        badge: badge(&filename, &mime),
    }
}

/// MIME type of a file name, `application/octet-stream` when it is not known. Prefer the type the
/// system gives with the file.
#[uniffi::export]
pub fn mime_for_file_name(filename: String) -> String {
    mime_guess::from_ext(path_extension(&filename))
        .first_raw()
        .unwrap_or("application/octet-stream")
        .into()
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct AttachmentLimits {
    pub max_count: u32,
    pub max_file_bytes: u64,
    pub max_image_bytes: u64,
    pub max_total_image_bytes: u64,
    /// Longest side of an image made smaller (setting "Resize image attachments").
    pub resize_longest_edge: u32,
}

#[uniffi::export]
pub fn attachment_limits() -> AttachmentLimits {
    AttachmentLimits {
        max_count: MAX_COUNT as u32,
        max_file_bytes: MAX_FILE,
        max_image_bytes: MAX_IMAGE,
        max_total_image_bytes: MAX_IMAGES,
        resize_longest_edge: 2000,
    }
}

/// A file someone gives. Of the composer: its size is known.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IncomingFile {
    pub name: String,
    pub mime: String,
    /// None when the size could not be read (a share from another app).
    pub bytes: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct IntakeVerdict {
    /// Places of the files to take, in order.
    pub accepted: Vec<u32>,
    /// One line per reason, none when every file was taken.
    pub message: Option<String>,
}

fn verdict(accepted: Vec<u32>, lines: Vec<String>) -> IntakeVerdict {
    IntakeVerdict {
        accepted,
        message: (!lines.is_empty()).then(|| lines.join("\n")),
    }
}

fn too_large(name: &str, limit: u64) -> String {
    format!("'{name}' exceeds the {} MB attachment limit.", limit / MIB)
}

/// The files added to a message that holds `existing_count` already, with
/// `existing_image_bytes` of images. A size that is not known counts as 0.
#[uniffi::export]
pub fn check_attachments(
    files: Vec<IncomingFile>,
    existing_count: u32,
    existing_image_bytes: u64,
) -> IntakeVerdict {
    const IMAGES: [&str; 7] = [
        "image/gif",
        "image/heic",
        "image/heif",
        "image/jpeg",
        "image/jpg",
        "image/png",
        "image/webp",
    ];
    let mut total = existing_count as usize;
    let mut image_bytes = existing_image_bytes;
    let (mut accepted, mut lines) = (vec![], vec![]);
    let (mut said_count, mut said_images) = (false, false);
    for (i, f) in (0u32..).zip(&files) {
        let is_image = f.mime.starts_with("image/");
        let bytes = f.bytes.unwrap_or(0);
        // An SVG stays a text file.
        if is_image && f.mime != "image/svg+xml" && !IMAGES.contains(&f.mime.as_str()) {
            lines.push(format!(
                "'{}' is not a supported image type. Attach GIF, HEIC, HEIF, JPEG, PNG, or WebP images.",
                f.name
            ));
            continue;
        }
        let limit = if is_image { MAX_IMAGE } else { MAX_FILE };
        if bytes > limit {
            lines.push(too_large(&f.name, limit));
            continue;
        }
        if total >= MAX_COUNT {
            if !std::mem::replace(&mut said_count, true) {
                lines.push("The attachment limit has been reached.".into());
            }
            continue;
        }
        if is_image && image_bytes + bytes > MAX_IMAGES {
            if !std::mem::replace(&mut said_images, true) {
                lines.push("Images in this message exceed the 80 MB total limit.".into());
            }
            continue;
        }
        accepted.push(i);
        total += 1;
        if is_image {
            image_bytes += bytes;
        }
    }
    verdict(accepted, lines)
}

/// Why one file is left out, for what the app finds itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum IntakeWarning {
    FilesUnsupported,
    SizeUnknown,
    EmptyOrUnreadable,
    Unreadable,
    UnsupportedImageType,
    ImageTooLarge,
    FileTooLarge,
    /// A photo of the gallery that did not load.
    FailedToRead,
    UnsupportedFileType,
    /// An image to send whose type no provider reads.
    UnsupportedUploadImageType,
}

/// The line under the composer for one file.
#[uniffi::export]
pub fn intake_warning_text(warning: IntakeWarning, name: String) -> String {
    use IntakeWarning::*;
    let n = name;
    match warning {
        FilesUnsupported => {
            format!("'{n}' was skipped because this server does not support files.")
        }
        SizeUnknown => format!("The size of '{n}' could not be determined."),
        EmptyOrUnreadable => format!("'{n}' is empty or could not be read."),
        Unreadable => format!("Could not read '{n}'."),
        UnsupportedImageType => format!("'{n}' is not a supported image type."),
        ImageTooLarge => too_large(&n, MAX_IMAGE),
        FileTooLarge => too_large(&n, MAX_FILE),
        FailedToRead => format!("Failed to read '{n}'."),
        UnsupportedFileType => format!("Unsupported file type for '{n}'."),
        UnsupportedUploadImageType => format!("Unsupported image type for '{n}'."),
    }
}

/// Files shared into the app. HEIC and HEIF images pass at any size: the app makes a JPEG of them
/// before it sends them.
#[uniffi::export]
pub fn check_shared_files(files: Vec<IncomingFile>, server_takes_files: bool) -> IntakeVerdict {
    use IntakeWarning::*;
    let (mut accepted, mut lines) = (vec![], vec![]);
    for (i, f) in (0u32..).zip(files) {
        let mime = f.mime.to_lowercase();
        let converted = mime.contains("heic") || mime.contains("heif");
        let read = ["image/png", "image/jpeg", "image/gif", "image/webp"];
        let refused = match f.bytes {
            None => Some(SizeUnknown),
            Some(0) => Some(EmptyOrUnreadable),
            Some(_) if mime.starts_with("image/") && converted => None,
            Some(n) if mime.starts_with("image/") => {
                if !read.contains(&mime.as_str()) {
                    Some(UnsupportedImageType)
                } else {
                    (n > MAX_IMAGE).then_some(ImageTooLarge)
                }
            }
            Some(_) if !server_takes_files => Some(FilesUnsupported),
            Some(n) => (n > MAX_FILE).then_some(FileTooLarge),
        };
        match refused {
            Some(w) => lines.push(intake_warning_text(w, f.name)),
            None => accepted.push(i),
        }
    }
    verdict(accepted, lines)
}
