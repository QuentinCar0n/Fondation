//! ZIP and TAR read in memory, never written (`DocumentArchives.swift`), and the browser of an
//! archive (`DocumentPreviews.swift`).

use std::collections::{BTreeMap, BTreeSet};
use std::io::Read;
use std::sync::Arc;

use super::previewers::extension;
use crate::logic::markdown::file_size;
use crate::logic::plan::grouped;
use crate::logic::swift_text::trim;

const MAX_ENTRIES: usize = 2048;
const MAX_ENTRY: usize = 10 * 1024 * 1024;
/// A TAR.GZ is read up to this size once open. Swift has no limit here; a small file that unfolds
/// to gigabytes would end the app.
const MAX_TAR: usize = 256 * 1024 * 1024;

/// Why an archive or one of its entries cannot be read. The text is for the user.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum ArchiveError {
    #[error("This archive has no readable entries.")]
    NotAnArchive,
    #[error("This archive contains more than 2,048 entries.")]
    TooManyEntries,
    #[error("Entry previews are limited to 10 MB.")]
    EntryTooLarge,
    #[error("An archive entry is too large or damaged.")]
    Damaged,
    #[error("This TAR uses an unsupported numeric format.")]
    UnsupportedTar,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Entry {
    pub path: String,
    size: usize,
    modified: Option<ArchiveDate>,
    is_dir: bool,
    method: u16,
    compressed: usize,
    /// None: the local header is not where the directory says.
    offset: Option<usize>,
}

/// A ZIP keeps the time of the clock on the wall, a TAR an instant.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ArchiveDate {
    /// `2026-12-23T10:30:00`, in no known time zone: show it as the local time.
    Local {
        iso: String,
    },
    Instant {
        unix_ms: i64,
    },
}

fn u16_at(d: &[u8], at: usize) -> u16 {
    match d.get(at..at + 2) {
        Some(b) => u16::from_le_bytes([b[0], b[1]]),
        None => 0,
    }
}

fn u32_at(d: &[u8], at: usize) -> u32 {
    u32::from(u16_at(d, at)) | u32::from(u16_at(d, at + 2)) << 16
}

fn dos_date(date: u16, time: u16) -> Option<ArchiveDate> {
    let (year, month, day) = (1980 + (date >> 9), date >> 5 & 0xF, date & 0x1F);
    let (hour, minute, second) = (time >> 11, time >> 5 & 0x3F, (time & 0x1F) * 2);
    let valid = (1..=12).contains(&month) && day > 0 && hour < 24 && minute < 60 && second < 60;
    valid.then(|| ArchiveDate::Local {
        iso: format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}"),
    })
}

/// Raw DEFLATE, cut at the size announced. What came before a mistake counts, as with the
/// Compression framework.
fn inflate(source: &[u8], expected: usize) -> Result<Vec<u8>, ArchiveError> {
    if expected == 0 {
        return Ok(vec![]);
    }
    let mut out = Vec::new();
    let mut from = flate2::read::DeflateDecoder::new(source).take(expected.max(64) as u64);
    let _ = from.read_to_end(&mut out);
    if out.is_empty() {
        return Err(ArchiveError::Damaged);
    }
    Ok(out)
}

pub(super) struct Zip {
    data: Vec<u8>,
    pub entries: Vec<Entry>,
}

impl Zip {
    pub fn open(data: Vec<u8>) -> Result<Self, ArchiveError> {
        let n = data.len();
        if n < 22 {
            return Err(ArchiveError::NotAnArchive);
        }
        let end = (n.saturating_sub(65_557)..=n - 22)
            .rev()
            .find(|i| u32_at(&data, *i) == 0x0605_4B50)
            .ok_or(ArchiveError::NotAnArchive)?;
        let total = usize::from(u16_at(&data, end + 10));
        if total > MAX_ENTRIES {
            return Err(ArchiveError::TooManyEntries);
        }
        let mut p = u32_at(&data, end + 16) as usize;
        let mut entries = Vec::with_capacity(total);
        for _ in 0..total {
            if p + 46 > n || u32_at(&data, p) != 0x0201_4B50 {
                return Err(ArchiveError::Damaged);
            }
            let len = |at| usize::from(u16_at(&data, p + at));
            let (name, extra, comment) = (len(28), len(30), len(32));
            let local = u32_at(&data, p + 42) as usize;
            let bytes = data
                .get(p + 46..p + 46 + name)
                .ok_or(ArchiveError::Damaged)?;
            let path = String::from_utf8_lossy(bytes).into_owned();
            let has_header = local + 30 <= n && u32_at(&data, local) == 0x0403_4B50;
            entries.push(Entry {
                is_dir: path.ends_with('/'),
                path,
                size: u32_at(&data, p + 24) as usize,
                modified: dos_date(u16_at(&data, p + 14), u16_at(&data, p + 12)),
                method: u16_at(&data, p + 10),
                compressed: u32_at(&data, p + 20) as usize,
                offset: has_header.then(|| {
                    let len = |at| usize::from(u16_at(&data, local + at));
                    local + 30 + len(26) + len(28)
                }),
            });
            p += 46 + name + extra + comment;
        }
        Ok(Self { data, entries })
    }

    fn read_entry(&self, e: &Entry) -> Result<Vec<u8>, ArchiveError> {
        if e.size > MAX_ENTRY {
            return Err(ArchiveError::EntryTooLarge);
        }
        let raw = e
            .offset
            .and_then(|at| self.data.get(at..at.checked_add(e.compressed)?))
            .ok_or(ArchiveError::Damaged)?;
        match e.method {
            0 => Ok(raw.to_vec()),
            8 => inflate(raw, e.size),
            _ => Err(ArchiveError::Damaged),
        }
    }

    /// The content of the first entry with this path.
    pub fn read(&self, path: &str) -> Option<Vec<u8>> {
        let e = self.entries.iter().find(|e| e.path == path)?;
        self.read_entry(e).ok()
    }
}

struct Tar {
    data: Vec<u8>,
    entries: Vec<Entry>,
}

/// The body of a GZIP file.
fn gunzip(d: &[u8]) -> Result<Vec<u8>, ArchiveError> {
    let flags = d[3];
    let mut p = 10;
    if flags & 4 != 0 {
        p += 2 + usize::from(u16_at(d, p));
    }
    for text in [8, 16] {
        if flags & text != 0 {
            while d.get(p).is_some_and(|b| *b != 0) {
                p += 1;
            }
            p += 1;
        }
    }
    if flags & 2 != 0 {
        p += 2;
    }
    let size = u32_at(d, d.len() - 4) as usize;
    let body = d.get(p..d.len() - 8).filter(|b| !b.is_empty());
    inflate(body.ok_or(ArchiveError::Damaged)?, size.clamp(512, MAX_TAR))
}

impl Tar {
    fn open(data: Vec<u8>) -> Result<Self, ArchiveError> {
        let data = if data.len() > 18 && data.starts_with(&[0x1F, 0x8B]) {
            gunzip(&data)?
        } else {
            data
        };
        let mut entries = Vec::new();
        let mut p = 0usize;
        while let Some(h) = data.get(p..p.saturating_add(512)) {
            if h.iter().all(|b| *b == 0) {
                break;
            }
            let field = |at: usize, len: usize| {
                let bytes = h[at..at + len].split(|b| *b == 0).next().unwrap_or(&[]);
                String::from_utf8_lossy(bytes).into_owned()
            };
            let octal = |s: String| i64::from_str_radix(trim(&s), 8).ok();
            if h[124] & 0x80 != 0 {
                return Err(ArchiveError::UnsupportedTar);
            }
            let size = field(124, 12);
            let size = if trim(&size).is_empty() {
                0
            } else {
                octal(size)
                    .and_then(|n| usize::try_from(n).ok())
                    .ok_or(ArchiveError::Damaged)?
            };
            let mut name = field(0, 100);
            let prefix = field(345, 155);
            if !prefix.is_empty() {
                name = format!("{prefix}/{name}");
            }
            if matches!(h[156], b'0' | 0 | b'5') {
                let is_dir = h[156] == b'5' || name.ends_with('/');
                if is_dir && !name.ends_with('/') {
                    name.push('/');
                }
                entries.push(Entry {
                    path: name,
                    size,
                    modified: octal(field(136, 12)).map(|s| ArchiveDate::Instant {
                        unix_ms: s.saturating_mul(1000),
                    }),
                    is_dir,
                    method: 0,
                    compressed: size,
                    offset: Some(p + 512),
                });
                if entries.len() > MAX_ENTRIES {
                    return Err(ArchiveError::TooManyEntries);
                }
            }
            p = p
                .saturating_add(512)
                .saturating_add(size.div_ceil(512).saturating_mul(512));
        }
        Ok(Self { data, entries })
    }

    fn read_entry(&self, e: &Entry) -> Result<Vec<u8>, ArchiveError> {
        if e.size > MAX_ENTRY {
            return Err(ArchiveError::EntryTooLarge);
        }
        let at = e.offset.ok_or(ArchiveError::Damaged)?;
        let bytes = self.data.get(at..at + e.size);
        bytes.map(<[u8]>::to_vec).ok_or(ArchiveError::Damaged)
    }
}

enum Container {
    Zip(Zip),
    Tar(Tar),
}

/// A line of a folder of the archive.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ArchiveRow {
    pub name: String,
    /// The folder to open next, or the entry to give to `open_entry`.
    pub path: String,
    pub is_dir: bool,
    /// "1.2 MB", empty for a folder.
    pub size: String,
    pub modified: Option<ArchiveDate>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ArchiveFolder {
    /// "Archive contents", or the path of the folder.
    pub title: String,
    /// The folder above, none at the root.
    pub parent: Option<String>,
    /// Files of the whole archive: "1,234 entries".
    pub count: String,
    /// Folders, then files, each by name.
    pub rows: Vec<ArchiveRow>,
}

/// An entry opened inside the archive.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ArchiveContent {
    /// Bytes of an image; "Could not preview this file." when it cannot be drawn.
    Image {
        data: Vec<u8>,
    },
    Text {
        text: String,
    },
    /// Neither text nor image, or a damaged entry.
    Message {
        text: String,
    },
}

/// An archive on screen.
#[derive(uniffi::Object)]
pub struct ArchiveFile {
    container: Container,
}

impl ArchiveFile {
    fn entries(&self) -> &[Entry] {
        match &self.container {
            Container::Zip(z) => &z.entries,
            Container::Tar(t) => &t.entries,
        }
    }
}

#[uniffi::export]
impl ArchiveFile {
    /// `is_tar`: the kind of the path is `DocumentPreviewKind::Tar`, compressed or not. An archive
    /// without entries is an error too.
    #[uniffi::constructor]
    pub fn open(data: Vec<u8>, is_tar: bool) -> Result<Arc<Self>, ArchiveError> {
        let file = Self {
            container: if is_tar {
                Container::Tar(Tar::open(data)?)
            } else {
                Container::Zip(Zip::open(data)?)
            },
        };
        if file.entries().is_empty() {
            return Err(ArchiveError::NotAnArchive);
        }
        Ok(Arc::new(file))
    }

    /// The content of a folder: "" for the root, else a path that ends with a slash. Folders
    /// without an entry of their own are found in the paths.
    pub fn folder(&self, path: String) -> ArchiveFolder {
        let mut dirs = BTreeSet::new();
        let mut files = BTreeMap::new();
        for e in self.entries() {
            let Some(rest) = e.path.strip_prefix(&path).filter(|r| !r.is_empty()) else {
                continue;
            };
            match rest.split_once('/') {
                Some((dir, _)) => {
                    dirs.insert(dir);
                }
                // Two entries with one name: the first is opened.
                None if !e.is_dir => {
                    files.entry(rest).or_insert(e);
                }
                None => {}
            }
        }
        let count = self.entries().iter().filter(|e| !e.is_dir).count();
        let dir = |name: &str| ArchiveRow {
            name: name.into(),
            path: format!("{path}{name}/"),
            is_dir: true,
            size: String::new(),
            modified: None,
        };
        let file = |(name, e): (&str, &Entry)| ArchiveRow {
            name: name.into(),
            path: e.path.clone(),
            is_dir: false,
            size: file_size(e.size as u64),
            modified: e.modified.clone(),
        };
        let above = path.trim_end_matches('/');
        ArchiveFolder {
            title: if path.is_empty() {
                "Archive contents".into()
            } else {
                path.clone()
            },
            parent: (!path.is_empty()).then(|| {
                above
                    .rsplit_once('/')
                    .map_or(String::new(), |p| format!("{}/", p.0))
            }),
            count: format!(
                "{} {}",
                grouped(count as i64),
                if count == 1 { "entry" } else { "entries" }
            ),
            rows: dirs
                .into_iter()
                .map(dir)
                .chain(files.into_iter().map(file))
                .collect(),
        }
    }

    /// Reads an entry, 10 MiB at most. The title is then its path, and the button of the folder
    /// above closes it.
    pub fn open_entry(&self, path: String) -> ArchiveContent {
        let message = |text: &str| ArchiveContent::Message { text: text.into() };
        let Some(e) = self.entries().iter().find(|e| e.path == path) else {
            return message("Could not preview this file.");
        };
        let read = match &self.container {
            Container::Zip(z) => z.read_entry(e),
            Container::Tar(t) => t.read_entry(e),
        };
        let data = match read {
            Ok(d) => d,
            Err(e) => return message(&e.to_string()),
        };
        if matches!(
            extension(&path).as_str(),
            "png" | "jpg" | "jpeg" | "gif" | "webp" | "heic" | "bmp" | "tiff"
        ) {
            return ArchiveContent::Image { data };
        }
        match String::from_utf8(data) {
            Ok(text) if !text.contains('\0') => ArchiveContent::Text { text },
            _ => message("Only UTF-8 text and images can be opened inside an archive."),
        }
    }
}
