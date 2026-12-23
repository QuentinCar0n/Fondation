//! Images of Markdown messages (`![alt](path)`), served to every client.
//!
//! An agent writes an image on the host and cites it by its absolute path (or a path relative
//! to the thread's folder). The Mac app could read that file directly, but the iPhone cannot:
//! it reaches the daemon through the Fondation Connect tunnel. These routes serve the file, or
//! a smaller copy sized for the screen, through the same channel as everything else.
//!
//! - `GET /api/media/meta?path=<p>&thread=<id>`: `{ name, width, height, bytes, mime, version }`.
//!   `width`/`height` are the displayed pixel size (EXIF rotation applied), read from the file
//!   header only, so a client can reserve the right box before any pixel arrives.
//! - `GET /api/media?path=<p>&thread=<id>&w=<px>&v=<version>`: the image. With `w`, a copy
//!   at most `w` pixels wide (JPEG, or PNG when the source may have transparency), made once
//!   and kept in `<data>/cache/media` under a key of path, modification time, size and width.
//!   The original is served when it is already small enough. `v` (the `version` of `meta`)
//!   makes the answer immutable for the client cache: a rewritten file gets a new version.
//! - `POST /api/media/open` `{ path, thread }`: opens the file on the host (macOS `open`).
//!
//! Path safety: the path is resolved (`~`, `file://`, relative to the thread folder),
//! canonicalized (so `..` and symlinks are followed first), and must then lie inside a
//! project root, a thread worktree or the system temporary folders, and carry an image
//! extension. Anything else is refused before the file is opened.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::UNIX_EPOCH;

use axum::extract::{Query, State};
use axum::http::{HeaderMap, HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_platform::drive_path;
use serde::Deserialize;
use serde_json::json;
use sha2::{Digest, Sha256};

use crate::FondationRuntime;

/// Widths a thumbnail is rounded up to, so nearby screen sizes share one cached copy.
const WIDTH_BUCKETS: [u32; 10] = [256, 384, 512, 640, 828, 1024, 1280, 1600, 2048, 2560];
/// Largest file served as is.
const MAX_ORIGINAL_BYTES: u64 = 64 << 20;
/// An original at most this big, and not wider than asked, is served without a copy.
const SMALL_ORIGINAL_BYTES: u64 = 1_500_000;
/// Total size of the thumbnail cache before the oldest copies are removed.
const CACHE_CAP_BYTES: u64 = 512 << 20;

const IMAGE_EXTENSIONS: [&str; 11] = [
    "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif",
];

pub fn media_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/media", get(api_media))
        .route("/api/media/meta", get(api_meta))
        .route("/api/media/open", post(api_open))
        .with_state(rt)
}

/// Why a path is refused. Each maps to a status and a short `reason` the clients show.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MediaError {
    BadPath,
    NotFound,
    OutsideRoots,
    NotImage,
    TooLarge,
    Failed,
}

impl MediaError {
    fn status(self) -> StatusCode {
        match self {
            MediaError::BadPath => StatusCode::BAD_REQUEST,
            MediaError::NotFound => StatusCode::NOT_FOUND,
            MediaError::OutsideRoots => StatusCode::FORBIDDEN,
            MediaError::NotImage => StatusCode::UNSUPPORTED_MEDIA_TYPE,
            MediaError::TooLarge => StatusCode::PAYLOAD_TOO_LARGE,
            MediaError::Failed => StatusCode::INTERNAL_SERVER_ERROR,
        }
    }

    fn reason(self) -> &'static str {
        match self {
            MediaError::BadPath => "bad-path",
            MediaError::NotFound => "not-found",
            MediaError::OutsideRoots => "outside-workspace",
            MediaError::NotImage => "not-image",
            MediaError::TooLarge => "too-large",
            MediaError::Failed => "failed",
        }
    }

    fn message(self) -> &'static str {
        match self {
            MediaError::BadPath => "This image path cannot be read.",
            MediaError::NotFound => "The image file is not on the host.",
            MediaError::OutsideRoots => "The image is outside the project folders.",
            MediaError::NotImage => "This file is not an image.",
            MediaError::TooLarge => "The image is too large to send.",
            MediaError::Failed => "The image could not be read.",
        }
    }
}

impl IntoResponse for MediaError {
    fn into_response(self) -> Response {
        (
            self.status(),
            Json(json!({ "error": self.message(), "reason": self.reason() })),
        )
            .into_response()
    }
}

#[derive(Debug, Deserialize)]
pub struct MediaQuery {
    pub path: String,
    pub thread: Option<String>,
    pub w: Option<u32>,
    pub v: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct OpenBody {
    pub path: String,
    pub thread: Option<String>,
}

fn home_dir() -> PathBuf {
    fondation_platform::paths::home_dir_or("/")
}

/// Decodes `%XX` escapes (file URLs). Invalid escapes are kept as written.
fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(h), Some(l)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push(h << 4 | l);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// `/C:/a.png`, the path of `file:///C:/a.png`, is `C:/a.png` on Windows. Only a drive with its
/// root loses the `/`: anything else (`//host/share`, `/C:a`) is judged as written.
fn without_root_before_drive(path: &str) -> &str {
    let is_drive =
        matches!(path.as_bytes(), [b'/', d, b':', b'/' | b'\\', ..] if d.is_ascii_alphabetic());
    if cfg!(windows) && is_drive {
        &path[1..]
    } else {
        path
    }
}

/// Turns what a message cites into a canonical file path: `file://` URLs, `~/`, absolute
/// paths, and paths relative to `cwd` (the thread folder). The file must exist. Windows: a
/// share or a device outside `known` is refused before anything is opened: this route takes no
/// token, and Windows signs in to the server a path names.
pub fn resolve_media_path(
    raw: &str,
    cwd: Option<&Path>,
    home: &Path,
    known: &[PathBuf],
) -> Result<PathBuf, MediaError> {
    let raw = raw.trim();
    if raw.is_empty() || raw.contains('\0') {
        return Err(MediaError::BadPath);
    }
    let decoded;
    let text = if let Some(rest) = raw.strip_prefix("file://") {
        // `file:///Users/a.png` or `file://localhost/Users/a.png`.
        let rest = rest.strip_prefix("localhost").unwrap_or(rest);
        decoded = percent_decode(rest);
        without_root_before_drive(&decoded)
    } else {
        raw
    };
    let path = if text == "~" {
        home.to_path_buf()
    } else if let Some(rest) = fondation_platform::paths::strip_home_prefix(text) {
        home.join(rest)
    } else if Path::new(text).is_absolute() {
        PathBuf::from(text)
    } else {
        cwd.ok_or(MediaError::BadPath)?.join(text)
    };
    drive_path::check(&path, known).map_err(|_| MediaError::OutsideRoots)?;
    let canon = path.canonicalize().map_err(|_| MediaError::NotFound)?;
    if !canon.is_file() {
        return Err(MediaError::NotFound);
    }
    Ok(canon)
}

/// True when `path` (canonical) lies inside one of `roots` (canonical).
pub fn inside_roots(path: &Path, roots: &[PathBuf]) -> bool {
    roots.iter().any(|r| path.starts_with(r))
}

pub fn is_image_path(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| IMAGE_EXTENSIONS.contains(&e.to_ascii_lowercase().as_str()))
        .unwrap_or(false)
}

/// The system temporary folders (agents write generated images there).
fn temp_roots() -> Vec<PathBuf> {
    let mut v = vec![std::env::temp_dir(), PathBuf::from("/tmp")];
    if cfg!(target_os = "macos") {
        v.push(PathBuf::from("/private/tmp"));
    }
    v
}

/// Folders images may be served from: every project root and thread worktree, plus the
/// temporary folders. Canonical and deduplicated.
fn allowed_roots(rt: &FondationRuntime, with_temp: bool) -> Vec<PathBuf> {
    let mut raw: Vec<PathBuf> = rt
        .with_locations(|idx| {
            Some(
                idx.projects
                    .values()
                    .map(PathBuf::from)
                    .chain(
                        idx.threads
                            .values()
                            .filter_map(|t| t.worktree_path.as_ref().map(PathBuf::from)),
                    )
                    .collect::<Vec<_>>(),
            )
        })
        .unwrap_or_default();
    if with_temp {
        raw.extend(temp_roots());
    }
    let mut roots: Vec<PathBuf> = raw
        .into_iter()
        .filter(|p| p.is_absolute() && p != Path::new("/"))
        .filter_map(|p| p.canonicalize().ok())
        .filter(|p| p != Path::new("/"))
        .collect();
    roots.sort();
    roots.dedup();
    roots
}

/// Temporary folders count as roots in the daemon, not in unit tests (their own fixtures
/// live in a temporary folder).
const TEMP_ROOTS: bool = !cfg!(test);

/// Resolves and checks a cited path for `thread`.
fn checked_path(
    rt: &FondationRuntime,
    raw: &str,
    thread: Option<&str>,
) -> Result<PathBuf, MediaError> {
    let cwd = thread.and_then(|t| rt.resolve_thread_cwd(t));
    let path = resolve_media_path(raw, cwd.as_deref(), &home_dir(), &rt.known_folders())?;
    if !inside_roots(&path, &allowed_roots(rt, TEMP_ROOTS)) {
        return Err(MediaError::OutsideRoots);
    }
    if !is_image_path(&path) {
        return Err(MediaError::NotImage);
    }
    Ok(path)
}

// ── Image header ──

/// What the header of an image says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ImageInfo {
    /// Displayed size (EXIF rotation applied).
    pub width: u32,
    pub height: u32,
    /// The format may carry transparency (PNG with alpha or palette, GIF, WebP).
    pub alpha: bool,
}

fn be16(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from(u16::from_be_bytes(
        b.get(at..at + 2)?.try_into().ok()?,
    )))
}

fn be32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(b.get(at..at + 4)?.try_into().ok()?))
}

fn le16(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from(u16::from_le_bytes(
        b.get(at..at + 2)?.try_into().ok()?,
    )))
}

fn le24(b: &[u8], at: usize) -> Option<u32> {
    let s = b.get(at..at + 3)?;
    Some(u32::from(s[0]) | u32::from(s[1]) << 8 | u32::from(s[2]) << 16)
}

/// Reads width and height from the first bytes of a PNG, JPEG, GIF, WebP or BMP file.
pub fn parse_image_header(b: &[u8]) -> Option<ImageInfo> {
    if b.starts_with(b"\x89PNG\r\n\x1a\n") {
        let color = *b.get(25)?;
        return Some(ImageInfo {
            width: be32(b, 16)?,
            height: be32(b, 20)?,
            alpha: matches!(color, 3 | 4 | 6),
        });
    }
    if b.starts_with(b"GIF8") {
        return Some(ImageInfo {
            width: le16(b, 6)?,
            height: le16(b, 8)?,
            alpha: true,
        });
    }
    if b.starts_with(b"BM") {
        let w = i32::from_le_bytes(b.get(18..22)?.try_into().ok()?);
        let h = i32::from_le_bytes(b.get(22..26)?.try_into().ok()?);
        return Some(ImageInfo {
            width: w.unsigned_abs(),
            height: h.unsigned_abs(),
            alpha: false,
        });
    }
    if b.len() >= 30 && &b[0..4] == b"RIFF" && &b[8..12] == b"WEBP" {
        let (w, h) = match &b[12..16] {
            b"VP8 " => (le16(b, 26)? & 0x3fff, le16(b, 28)? & 0x3fff),
            b"VP8L" => {
                let s = b.get(21..25)?;
                let w = 1 + (u32::from(s[0]) | (u32::from(s[1]) & 0x3f) << 8);
                let h = 1
                    + (u32::from(s[1]) >> 6 | u32::from(s[2]) << 2 | (u32::from(s[3]) & 0xf) << 10);
                (w, h)
            }
            b"VP8X" => (1 + le24(b, 24)?, 1 + le24(b, 27)?),
            _ => return None,
        };
        return Some(ImageInfo {
            width: w,
            height: h,
            alpha: true,
        });
    }
    if b.starts_with(&[0xff, 0xd8]) {
        return parse_jpeg(b);
    }
    None
}

fn parse_jpeg(b: &[u8]) -> Option<ImageInfo> {
    let mut i = 2;
    let mut orientation = 1;
    while i + 4 <= b.len() {
        if b[i] != 0xff {
            i += 1;
            continue;
        }
        let marker = b[i + 1];
        if marker == 0xff {
            i += 1;
            continue;
        }
        if matches!(marker, 0xd0..=0xd9 | 0x01) {
            i += 2;
            continue;
        }
        let len = be16(b, i + 2)? as usize;
        if marker == 0xe1 {
            if let Some(o) = exif_orientation(b.get(i + 4..i + 2 + len)?) {
                orientation = o;
            }
        } else if matches!(marker, 0xc0..=0xcf) && !matches!(marker, 0xc4 | 0xc8 | 0xcc) {
            let h = be16(b, i + 5)?;
            let w = be16(b, i + 7)?;
            let (width, height) = if (5..=8).contains(&orientation) {
                (h, w)
            } else {
                (w, h)
            };
            return Some(ImageInfo {
                width,
                height,
                alpha: false,
            });
        }
        i += 2 + len;
    }
    None
}

/// EXIF orientation (1 to 8) of an APP1 payload, if it has one.
fn exif_orientation(app1: &[u8]) -> Option<u16> {
    let tiff = app1.strip_prefix(b"Exif\0\0")?;
    let little = match tiff.get(0..2)? {
        b"II" => true,
        b"MM" => false,
        _ => return None,
    };
    let rd16 = |at: usize| -> Option<u16> {
        let s: [u8; 2] = tiff.get(at..at + 2)?.try_into().ok()?;
        Some(if little {
            u16::from_le_bytes(s)
        } else {
            u16::from_be_bytes(s)
        })
    };
    let rd32 = |at: usize| -> Option<u32> {
        let s: [u8; 4] = tiff.get(at..at + 4)?.try_into().ok()?;
        Some(if little {
            u32::from_le_bytes(s)
        } else {
            u32::from_be_bytes(s)
        })
    };
    let ifd = rd32(4)? as usize;
    let count = rd16(ifd)? as usize;
    (0..count.min(64)).find_map(|n| {
        let e = ifd + 2 + n * 12;
        (rd16(e)? == 0x0112).then(|| rd16(e + 8)).flatten()
    })
}

/// Size of formats the header parser does not read (HEIC, TIFF, AVIF), through `sips`.
fn sips_size(path: &Path) -> Option<ImageInfo> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let out = std::process::Command::new("/usr/bin/sips")
        .args(["-g", "pixelWidth", "-g", "pixelHeight", "-g", "hasAlpha"])
        .arg(path)
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&out.stdout);
    let field = |name: &str| {
        text.lines().find_map(|l| {
            l.trim()
                .strip_prefix(name)?
                .trim()
                .strip_prefix(':')
                .map(|v| v.trim().to_string())
        })
    };
    Some(ImageInfo {
        width: field("pixelWidth")?.parse().ok()?,
        height: field("pixelHeight")?.parse().ok()?,
        alpha: field("hasAlpha").as_deref() == Some("yes"),
    })
}

/// Header of `path`: its first 256 KiB are enough for every supported format.
pub fn image_info(path: &Path) -> Option<ImageInfo> {
    use std::io::Read;
    let mut f = std::fs::File::open(path).ok()?;
    let mut buf = vec![0u8; 256 * 1024];
    let mut n = 0;
    while n < buf.len() {
        match f.read(&mut buf[n..]) {
            Ok(0) => break,
            Ok(k) => n += k,
            Err(_) => return None,
        }
    }
    buf.truncate(n);
    parse_image_header(&buf).or_else(|| sips_size(path))
}

fn mime_of(path: &Path) -> &'static str {
    match path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase()
        .as_str()
    {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "heic" | "heif" => "image/heic",
        "bmp" => "image/bmp",
        "tif" | "tiff" => "image/tiff",
        "avif" => "image/avif",
        _ => "application/octet-stream",
    }
}

/// Identity of a file's content: modification time (ns) and size.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Stamp {
    mtime_ns: u128,
    len: u64,
}

impl Stamp {
    fn of(path: &Path) -> Result<Self, MediaError> {
        let md = std::fs::metadata(path).map_err(|_| MediaError::NotFound)?;
        let mtime_ns = md
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        Ok(Stamp {
            mtime_ns,
            len: md.len(),
        })
    }

    fn version(self) -> String {
        format!("{:x}-{:x}", self.mtime_ns, self.len)
    }
}

/// Header info per (path, stamp): a timeline asks for the same images again and again.
fn info_cache() -> &'static parking_lot::Mutex<HashMap<PathBuf, (Stamp, ImageInfo)>> {
    static C: OnceLock<parking_lot::Mutex<HashMap<PathBuf, (Stamp, ImageInfo)>>> = OnceLock::new();
    C.get_or_init(Default::default)
}

fn cached_info(path: &Path, stamp: Stamp) -> Option<ImageInfo> {
    if let Some((s, info)) = info_cache().lock().get(path)
        && *s == stamp
    {
        return Some(*info);
    }
    let info = image_info(path)?;
    let mut c = info_cache().lock();
    if c.len() > 4096 {
        c.clear();
    }
    c.insert(path.to_path_buf(), (stamp, info));
    Some(info)
}

// ── Thumbnails ──

/// Width a request for `w` pixels is served at: the next bucket, never above the original.
pub fn bucket_width(w: u32, original: u32) -> u32 {
    let b = WIDTH_BUCKETS
        .iter()
        .copied()
        .find(|&b| b >= w)
        .unwrap_or(WIDTH_BUCKETS[WIDTH_BUCKETS.len() - 1]);
    b.min(original.max(1))
}

/// What to send for a request of width `w`: the original, or a copy `width` pixels wide.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Variant {
    Original,
    Resized { width: u32, png: bool },
}

pub fn choose_variant(info: ImageInfo, bytes: u64, w: Option<u32>, ext: &str) -> Variant {
    let Some(w) = w else {
        return Variant::Original;
    };
    // An animated GIF would lose its animation; vector-free formats only.
    if ext == "gif" {
        return Variant::Original;
    }
    let width = bucket_width(w, info.width);
    let browser_safe = matches!(
        ext,
        "png" | "jpg" | "jpeg" | "webp" | "gif" | "heic" | "heif"
    );
    if width >= info.width && bytes <= SMALL_ORIGINAL_BYTES && browser_safe {
        return Variant::Original;
    }
    Variant::Resized {
        width,
        png: info.alpha && ext != "jpg" && ext != "jpeg",
    }
}

fn cache_dir(rt: &FondationRuntime) -> PathBuf {
    rt.store.data_dir().join("cache").join("media")
}

fn cache_key(path: &Path, stamp: Stamp, width: u32, png: bool) -> String {
    let mut h = Sha256::new();
    h.update(path.as_os_str().as_encoded_bytes());
    h.update(stamp.version().as_bytes());
    h.update(width.to_le_bytes());
    h.update([u8::from(png)]);
    let d = h.finalize();
    let hex: String = d[..16].iter().map(|b| format!("{b:02x}")).collect();
    format!("{hex}.{}", if png { "png" } else { "jpg" })
}

/// One generation per cache key at a time; at most three at once overall.
fn gen_locks() -> &'static parking_lot::Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>> {
    static L: OnceLock<parking_lot::Mutex<HashMap<String, Arc<tokio::sync::Mutex<()>>>>> =
        OnceLock::new();
    L.get_or_init(Default::default)
}

fn gen_slots() -> &'static tokio::sync::Semaphore {
    static S: OnceLock<tokio::sync::Semaphore> = OnceLock::new();
    S.get_or_init(|| tokio::sync::Semaphore::new(3))
}

/// Writes a copy of `src` at most `width` pixels wide to `out` (macOS `sips`).
fn render_thumbnail(
    src: &Path,
    info: ImageInfo,
    width: u32,
    png: bool,
    out: &Path,
) -> Result<(), MediaError> {
    if !cfg!(target_os = "macos") {
        return Err(MediaError::Failed);
    }
    // `sips -Z` bounds the longest side; derive it from the wanted width.
    let longest = if info.height > info.width {
        (u64::from(width) * u64::from(info.height) / u64::from(info.width.max(1))) as u32
    } else {
        width
    };
    let tmp = out.with_extension(format!("tmp{}", std::process::id()));
    let mut cmd = std::process::Command::new("/usr/bin/sips");
    cmd.arg("-Z").arg(longest.max(1).to_string());
    if png {
        cmd.args(["-s", "format", "png"]);
    } else {
        cmd.args(["-s", "format", "jpeg", "-s", "formatOptions", "82"]);
    }
    let status = cmd
        .arg(src)
        .arg("--out")
        .arg(&tmp)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map_err(|_| MediaError::Failed)?;
    if !status.success() || !tmp.is_file() {
        let _ = std::fs::remove_file(&tmp);
        return Err(MediaError::Failed);
    }
    std::fs::rename(&tmp, out).map_err(|_| MediaError::Failed)
}

/// Removes the oldest copies once the cache is over its cap.
fn prune_cache(dir: &Path, cap: u64) {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return;
    };
    let mut files: Vec<(std::time::SystemTime, u64, PathBuf)> = rd
        .filter_map(|e| e.ok())
        .filter_map(|e| {
            let md = e.metadata().ok()?;
            md.is_file()
                .then(|| (md.modified().unwrap_or(UNIX_EPOCH), md.len(), e.path()))
        })
        .collect();
    let mut total: u64 = files.iter().map(|f| f.1).sum();
    if total <= cap {
        return;
    }
    files.sort_by_key(|f| f.0);
    for (_, len, p) in files {
        if total <= cap {
            break;
        }
        if std::fs::remove_file(&p).is_ok() {
            total = total.saturating_sub(len);
        }
    }
}

/// Path of the cached copy, made now if needed.
async fn thumbnail(
    dir: PathBuf,
    src: PathBuf,
    stamp: Stamp,
    info: ImageInfo,
    width: u32,
    png: bool,
) -> Result<PathBuf, MediaError> {
    let key = cache_key(&src, stamp, width, png);
    let out = dir.join(&key);
    if out.is_file() {
        return Ok(out);
    }
    let lock = Arc::clone(gen_locks().lock().entry(key.clone()).or_default());
    let result = {
        let _held = lock.lock().await;
        if out.is_file() {
            Ok(out.clone())
        } else {
            let _slot = gen_slots()
                .acquire()
                .await
                .map_err(|_| MediaError::Failed)?;
            let out2 = out.clone();
            tokio::task::spawn_blocking(move || {
                std::fs::create_dir_all(&dir).map_err(|_| MediaError::Failed)?;
                render_thumbnail(&src, info, width, png, &out2)?;
                prune_cache(&dir, CACHE_CAP_BYTES);
                Ok::<_, MediaError>(())
            })
            .await
            .map_err(|_| MediaError::Failed)??;
            Ok(out.clone())
        }
    };
    let mut locks = gen_locks().lock();
    if locks.get(&key).is_some_and(|l| Arc::strong_count(l) <= 2) {
        locks.remove(&key);
    }
    result
}

// ── Routes ──

async fn api_meta(
    State(rt): State<Arc<FondationRuntime>>,
    Query(q): Query<MediaQuery>,
) -> Result<Response, MediaError> {
    let rt2 = Arc::clone(&rt);
    tokio::task::spawn_blocking(move || {
        let path = checked_path(&rt2, &q.path, q.thread.as_deref())?;
        let stamp = Stamp::of(&path)?;
        let info = cached_info(&path, stamp).ok_or(MediaError::NotImage)?;
        let body = json!({
            "name": path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
            "path": path.to_string_lossy(),
            "width": info.width,
            "height": info.height,
            "bytes": stamp.len,
            "mime": mime_of(&path),
            "version": stamp.version(),
        });
        Ok(([(header::CACHE_CONTROL, "no-cache")], Json(body)).into_response())
    })
    .await
    .map_err(|_| MediaError::Failed)?
}

async fn api_media(
    State(rt): State<Arc<FondationRuntime>>,
    headers: HeaderMap,
    Query(q): Query<MediaQuery>,
) -> Result<Response, MediaError> {
    let rt2 = Arc::clone(&rt);
    let (path, stamp, info) = {
        let raw = q.path.clone();
        let thread = q.thread.clone();
        tokio::task::spawn_blocking(move || {
            let path = checked_path(&rt2, &raw, thread.as_deref())?;
            let stamp = Stamp::of(&path)?;
            let info = cached_info(&path, stamp).ok_or(MediaError::NotImage)?;
            Ok::<_, MediaError>((path, stamp, info))
        })
        .await
        .map_err(|_| MediaError::Failed)??
    };
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    let variant = choose_variant(info, stamp.len, q.w, &ext);
    let tag = match variant {
        Variant::Original => format!("\"{}-o\"", stamp.version()),
        Variant::Resized { width, png } => format!(
            "\"{}-{width}{}\"",
            stamp.version(),
            if png { "p" } else { "j" }
        ),
    };
    // A versioned address names one content for good; otherwise revalidate after a minute.
    let cache = match &q.v {
        Some(v) if *v == stamp.version() => "private, max-age=31536000, immutable",
        _ => "private, max-age=60",
    };
    let mut common = HeaderMap::new();
    common.insert(
        header::ETAG,
        HeaderValue::from_str(&tag).map_err(|_| MediaError::Failed)?,
    );
    common.insert(header::CACHE_CONTROL, HeaderValue::from_static(cache));
    common.insert("x-media-width", HeaderValue::from(info.width));
    common.insert("x-media-height", HeaderValue::from(info.height));
    if headers
        .get(header::IF_NONE_MATCH)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.split(',').any(|t| t.trim() == tag))
    {
        return Ok((StatusCode::NOT_MODIFIED, common).into_response());
    }
    let (file, mime) = match variant {
        Variant::Original => {
            if stamp.len > MAX_ORIGINAL_BYTES {
                return Err(MediaError::TooLarge);
            }
            (path.clone(), mime_of(&path))
        }
        Variant::Resized { width, png } => {
            match thumbnail(cache_dir(&rt), path.clone(), stamp, info, width, png).await {
                Ok(p) => (p, if png { "image/png" } else { "image/jpeg" }),
                // No resizer (Linux) or a format `sips` cannot read: the original still works.
                Err(_) if stamp.len <= MAX_ORIGINAL_BYTES => (path.clone(), mime_of(&path)),
                Err(e) => return Err(e),
            }
        }
    };
    let bytes = tokio::fs::read(&file)
        .await
        .map_err(|_| MediaError::NotFound)?;
    common.insert(header::CONTENT_TYPE, HeaderValue::from_static(mime));
    Ok((common, bytes).into_response())
}

async fn api_open(
    State(rt): State<Arc<FondationRuntime>>,
    Json(body): Json<OpenBody>,
) -> Result<Json<serde_json::Value>, MediaError> {
    let path = {
        let rt = Arc::clone(&rt);
        tokio::task::spawn_blocking(move || checked_path(&rt, &body.path, body.thread.as_deref()))
            .await
            .map_err(|_| MediaError::Failed)??
    };
    if !cfg!(target_os = "macos") {
        return Err(MediaError::Failed);
    }
    std::process::Command::new("/usr/bin/open")
        .arg(&path)
        .spawn()
        .map_err(|_| MediaError::Failed)?;
    Ok(Json(json!({ "opened": path.to_string_lossy() })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(windows)]
    #[test]
    fn a_windows_home_prefix_resolves_under_home() {
        let home = tempfile::tempdir().unwrap();
        std::fs::write(home.path().join("pic.png"), b"x").unwrap();
        let got = resolve_media_path(r"~\pic.png", None, home.path(), &[]).unwrap();
        assert_eq!(got, home.path().join("pic.png").canonicalize().unwrap());
    }
    use axum::body::Body;
    use axum::http::Request;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use tower::ServiceExt;

    /// A valid RGB (or RGBA) PNG, uncompressed (stored deflate blocks).
    pub fn png(w: u32, h: u32, alpha: bool) -> Vec<u8> {
        fn crc32(data: &[u8]) -> u32 {
            let mut c = 0xffff_ffffu32;
            for &b in data {
                c ^= u32::from(b);
                for _ in 0..8 {
                    c = if c & 1 != 0 {
                        0xedb8_8320 ^ (c >> 1)
                    } else {
                        c >> 1
                    };
                }
            }
            !c
        }
        fn chunk(out: &mut Vec<u8>, kind: &[u8], data: &[u8]) {
            out.extend((data.len() as u32).to_be_bytes());
            let mut body = kind.to_vec();
            body.extend(data);
            out.extend(&body);
            out.extend(crc32(&body).to_be_bytes());
        }
        let mut raw = Vec::new();
        for y in 0..h {
            raw.push(0);
            for x in 0..w {
                raw.extend([(x * 255 / w.max(1)) as u8, (y * 255 / h.max(1)) as u8, 128]);
                if alpha {
                    raw.push(200);
                }
            }
        }
        let mut z = vec![0x78, 0x01];
        let (mut a, mut b) = (1u32, 0u32);
        for &x in &raw {
            a = (a + u32::from(x)) % 65521;
            b = (b + a) % 65521;
        }
        let blocks: Vec<&[u8]> = raw.chunks(65535).collect();
        for (i, blk) in blocks.iter().enumerate() {
            z.push(u8::from(i + 1 == blocks.len()));
            let n = blk.len() as u16;
            z.extend(n.to_le_bytes());
            z.extend((!n).to_le_bytes());
            z.extend(*blk);
        }
        z.extend((b << 16 | a).to_be_bytes());
        let mut out = b"\x89PNG\r\n\x1a\n".to_vec();
        let mut ihdr = Vec::new();
        ihdr.extend(w.to_be_bytes());
        ihdr.extend(h.to_be_bytes());
        ihdr.extend([8, if alpha { 6 } else { 2 }, 0, 0, 0]);
        chunk(&mut out, b"IHDR", &ihdr);
        chunk(&mut out, b"IDAT", &z);
        chunk(&mut out, b"IEND", &[]);
        out
    }

    fn runtime(dir: &Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    fn seed(rt: &Arc<FondationRuntime>, root: &Path) {
        rt.dispatch(CommandEnvelope {
            idempotency_key: "cp".into(),
            command: OrchestrationCommand::CreateProject {
                project_id: "prj".into(),
                name: "p".into(),
                root_path: root.to_string_lossy().into(),
            },
        })
        .unwrap();
        rt.dispatch(CommandEnvelope {
            idempotency_key: "ct".into(),
            command: OrchestrationCommand::CreateThread {
                thread_id: "thr".into(),
                project_id: "prj".into(),
                title: "t".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        })
        .unwrap();
    }

    fn enc(s: &str) -> String {
        s.bytes()
            .map(|b| match b {
                b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'/' => {
                    (b as char).to_string()
                }
                _ => format!("%{b:02X}"),
            })
            .collect()
    }

    async fn get(app: &Router, uri: &str) -> (StatusCode, HeaderMap, Vec<u8>) {
        let res = app
            .clone()
            .oneshot(Request::get(uri).body(Body::empty()).unwrap())
            .await
            .unwrap();
        let status = res.status();
        let headers = res.headers().clone();
        let body = axum::body::to_bytes(res.into_body(), usize::MAX)
            .await
            .unwrap();
        (status, headers, body.to_vec())
    }

    struct Fixture {
        _dir: tempfile::TempDir,
        base: PathBuf,
        root: PathBuf,
        app: Router,
        rt: Arc<FondationRuntime>,
    }

    fn fixture() -> Fixture {
        let dir = tempfile::Builder::new().prefix("media").tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        let root = base.join("project with space");
        std::fs::create_dir_all(root.join("design")).unwrap();
        std::fs::create_dir_all(base.join("data")).unwrap();
        let rt = runtime(&base.join("data"));
        seed(&rt, &root);
        let app = media_router(Arc::clone(&rt));
        Fixture {
            _dir: dir,
            base,
            root,
            app,
            rt,
        }
    }

    #[test]
    fn reads_headers() {
        let p = png(300, 200, false);
        assert_eq!(
            parse_image_header(&p),
            Some(ImageInfo {
                width: 300,
                height: 200,
                alpha: false
            })
        );
        assert!(parse_image_header(&png(4, 4, true)).unwrap().alpha);
        let mut gif = b"GIF89a".to_vec();
        gif.extend(640u16.to_le_bytes());
        gif.extend(480u16.to_le_bytes());
        assert_eq!(parse_image_header(&gif).unwrap().width, 640);
        // JPEG: SOI, APP1 with EXIF orientation 6 (rotated), SOF0 600x400.
        let mut jpg = vec![0xff, 0xd8];
        let mut exif = b"Exif\0\0MM\0\x2a\0\0\0\x08".to_vec();
        exif.extend([
            0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0, 0, 0, 0, 0, 0, 0,
        ]);
        jpg.extend([0xff, 0xe1]);
        jpg.extend(((exif.len() + 2) as u16).to_be_bytes());
        jpg.extend(&exif);
        jpg.extend([0xff, 0xc0, 0, 17, 8]);
        jpg.extend(400u16.to_be_bytes());
        jpg.extend(600u16.to_be_bytes());
        jpg.extend([0u8; 12]);
        let info = parse_image_header(&jpg).unwrap();
        assert_eq!(
            (info.width, info.height),
            (400, 600),
            "EXIF rotation swaps the sides"
        );
        assert_eq!(parse_image_header(b"not an image at all"), None);
    }

    #[test]
    fn buckets_and_variants() {
        assert_eq!(bucket_width(300, 4000), 384);
        assert_eq!(bucket_width(1179, 4000), 1280);
        assert_eq!(bucket_width(9000, 4000), 2560);
        assert_eq!(bucket_width(900, 700), 700, "never wider than the original");
        let small = ImageInfo {
            width: 600,
            height: 400,
            alpha: false,
        };
        assert_eq!(
            choose_variant(small, 50_000, Some(1170), "png"),
            Variant::Original
        );
        assert_eq!(
            choose_variant(small, 50_000, None, "png"),
            Variant::Original
        );
        assert_eq!(
            choose_variant(small, 5_000_000, Some(1170), "png"),
            Variant::Resized {
                width: 600,
                png: false
            },
            "a heavy original is recompressed even at its own width"
        );
        let big = ImageInfo {
            width: 4000,
            height: 3000,
            alpha: true,
        };
        assert_eq!(
            choose_variant(big, 9_000_000, Some(1170), "png"),
            Variant::Resized {
                width: 1280,
                png: true
            }
        );
        assert_eq!(
            choose_variant(big, 9_000_000, Some(500), "gif"),
            Variant::Original
        );
    }

    /// `file:///C:/a%20b/x.png` names a file of the drive, under the same rules as its path.
    #[cfg(windows)]
    #[test]
    fn a_file_address_with_a_drive_resolves_windows() {
        let dir = tempfile::Builder::new().prefix("media").tempdir().unwrap();
        let folder = dir.path().join("a b é");
        std::fs::create_dir_all(&folder).unwrap();
        let file = folder.join("x.png");
        std::fs::write(&file, png(2, 2, false)).unwrap();
        let want = file.canonicalize().unwrap();
        let plain = file.to_string_lossy().replace('\\', "/");
        let get = |raw: &str| resolve_media_path(raw, None, dir.path(), &[]);
        let escaped = plain.replace(' ', "%20").replace('é', "%C3%A9");
        for url in [
            format!("file:///{escaped}"),
            format!("file://localhost/{escaped}"),
            format!("file:///{}", escaped.replacen(':', "%3A", 1)),
            format!("file:///{}", file.display()),
        ] {
            assert_eq!(get(&url).as_ref(), Ok(&want), "{url}");
        }
        for (url, error) in [
            (
                "file:////fondation-no-such-host/s/x.png",
                MediaError::OutsideRoots,
            ),
            (
                "file:///%5C%5Cfondation-no-such-host/s/x.png",
                MediaError::BadPath,
            ),
            ("file:///C:/no-such-folder-7f3a/x.png", MediaError::NotFound),
        ] {
            assert_eq!(get(url), Err(error), "{url}");
        }
    }

    #[test]
    fn resolves_paths() {
        let dir = tempfile::Builder::new().prefix("media").tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        std::fs::create_dir_all(base.join("a b/img")).unwrap();
        std::fs::write(base.join("a b/img/x.png"), png(2, 2, false)).unwrap();
        let file = base.join("a b/img/x.png");
        let cwd = base.join("a b");
        assert_eq!(
            resolve_media_path("img/x.png", Some(&cwd), &base, &[]).unwrap(),
            file
        );
        assert_eq!(
            resolve_media_path("./img/../img/x.png", Some(&cwd), &base, &[]).unwrap(),
            file
        );
        assert_eq!(
            resolve_media_path(&file.to_string_lossy(), None, &base, &[]).unwrap(),
            file
        );
        assert_eq!(
            resolve_media_path("~/a b/img/x.png", None, &base, &[]).unwrap(),
            file
        );
        let url = format!("file://{}", file.to_string_lossy().replace(' ', "%20"));
        assert_eq!(resolve_media_path(&url, None, &base, &[]).unwrap(), file);
        assert_eq!(
            resolve_media_path("img/x.png", None, &base, &[]),
            Err(MediaError::BadPath)
        );
        assert_eq!(
            resolve_media_path("img/nope.png", Some(&cwd), &base, &[]),
            Err(MediaError::NotFound)
        );
        assert_eq!(
            resolve_media_path("img", Some(&cwd), &base, &[]),
            Err(MediaError::NotFound),
            "a folder"
        );
        assert_eq!(
            resolve_media_path("", Some(&cwd), &base, &[]),
            Err(MediaError::BadPath)
        );
        assert!(inside_roots(&file, std::slice::from_ref(&cwd)));
        assert!(
            !inside_roots(&file, &[base.join("a")]),
            "prefix of a name is not a parent"
        );
        assert_eq!(percent_decode("a%20b%zz%"), "a b%zz%");
    }

    /// A file that exists outside every root, given by its absolute path.
    fn system_file() -> String {
        #[cfg(windows)]
        let file = std::env::var("SystemRoot").unwrap() + r"\System32\drivers\etc\hosts";
        #[cfg(unix)]
        let file = "/etc/passwd".to_string();
        file
    }

    #[tokio::test]
    async fn refuses_paths_outside_the_roots() {
        let f = fixture();
        std::fs::write(f.base.join("secret.png"), png(2, 2, false)).unwrap();
        std::fs::write(f.root.join("notes.txt"), "x").unwrap();
        std::fs::write(f.root.join("design/ok.png"), png(2, 2, false)).unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(f.base.join("secret.png"), f.root.join("design/link.png"))
            .unwrap();
        // A file symlink needs the right to make one (an administrator or Developer Mode);
        // without it there is no link to refuse and the case is left out.
        #[cfg(windows)]
        let linked = std::os::windows::fs::symlink_file(
            f.base.join("secret.png"),
            f.root.join("design/link.png"),
        )
        .is_ok();
        #[cfg(unix)]
        let linked = true;
        // A CI runner is an administrator: there the link must have been made.
        assert!(
            linked || std::env::var_os("CI").is_none(),
            "no file symlink in CI"
        );
        let cases = [
            ("../secret.png".to_string(), StatusCode::FORBIDDEN),
            ("design/../../secret.png".to_string(), StatusCode::FORBIDDEN),
            (
                f.base.join("secret.png").to_string_lossy().into_owned(),
                StatusCode::FORBIDDEN,
            ),
            ("design/link.png".to_string(), StatusCode::FORBIDDEN),
            ("notes.txt".to_string(), StatusCode::UNSUPPORTED_MEDIA_TYPE),
            ("design/missing.png".to_string(), StatusCode::NOT_FOUND),
            (system_file(), StatusCode::FORBIDDEN),
            ("design/ok.png".to_string(), StatusCode::OK),
        ];
        for (path, want) in cases {
            if path == "design/link.png" && !linked {
                eprintln!("skipped: design/link.png (this account may not make a file symlink)");
                continue;
            }
            let (status, _, body) = get(
                &f.app,
                &format!("/api/media?thread=thr&path={}", enc(&path)),
            )
            .await;
            assert_eq!(status, want, "{path}");
            if want == StatusCode::FORBIDDEN {
                let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
                assert_eq!(v["reason"], "outside-workspace");
            }
            let (status, _, _) = get(
                &f.app,
                &format!("/api/media/meta?thread=thr&path={}", enc(&path)),
            )
            .await;
            assert_eq!(status, want, "meta {path}");
        }
        // A relative path needs a thread to anchor it.
        let (status, _, _) = get(&f.app, "/api/media?path=design/ok.png").await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        // The same file by absolute path works without a thread.
        let abs = f.root.join("design/ok.png");
        let (status, _, _) = get(
            &f.app,
            &format!("/api/media?path={}", enc(&abs.to_string_lossy())),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
    }

    #[tokio::test]
    async fn meta_reports_size_and_version() {
        let f = fixture();
        std::fs::write(f.root.join("design/a.png"), png(320, 240, false)).unwrap();
        let (status, headers, body) =
            get(&f.app, "/api/media/meta?thread=thr&path=design/a.png").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(headers[header::CACHE_CONTROL], "no-cache");
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(v["width"], 320);
        assert_eq!(v["height"], 240);
        assert_eq!(v["name"], "a.png");
        assert_eq!(v["mime"], "image/png");
        let version = v["version"].as_str().unwrap().to_string();

        // Original (small): immutable when versioned, revalidated otherwise; ETag gives 304.
        let (status, headers, body) = get(
            &f.app,
            &format!("/api/media?thread=thr&path=design/a.png&w=1170&v={version}"),
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(headers[header::CONTENT_TYPE], "image/png");
        assert!(
            headers[header::CACHE_CONTROL]
                .to_str()
                .unwrap()
                .contains("immutable")
        );
        assert_eq!(headers["x-media-width"], "320");
        assert_eq!(body, std::fs::read(f.root.join("design/a.png")).unwrap());
        let tag = headers[header::ETAG].clone();
        let res = f
            .app
            .clone()
            .oneshot(
                Request::get("/api/media?thread=thr&path=design/a.png&w=1170")
                    .header(header::IF_NONE_MATCH, tag)
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::NOT_MODIFIED);
        let (_, headers, _) = get(&f.app, "/api/media?thread=thr&path=design/a.png&v=old").await;
        assert_eq!(headers[header::CACHE_CONTROL], "private, max-age=60");

        // Rewriting the file changes its version.
        std::thread::sleep(std::time::Duration::from_millis(20));
        std::fs::write(f.root.join("design/a.png"), png(100, 50, false)).unwrap();
        let (_, _, body) = get(&f.app, "/api/media/meta?thread=thr&path=design/a.png").await;
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_ne!(v["version"].as_str().unwrap(), version);
        assert_eq!(v["width"], 100);
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn serves_cached_thumbnails() {
        let f = fixture();
        // 1600x1200 uncompressed RGB: about 5.8 MB, well over the "small original" size.
        std::fs::write(f.root.join("design/big.png"), png(1600, 1200, false)).unwrap();
        std::fs::write(f.root.join("design/alpha.png"), png(1400, 700, true)).unwrap();
        let (status, headers, body) =
            get(&f.app, "/api/media?thread=thr&path=design/big.png&w=600").await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(headers[header::CONTENT_TYPE], "image/jpeg");
        assert_eq!(headers["x-media-width"], "1600");
        assert_eq!(headers["x-media-height"], "1200");
        assert!(body.len() < 400_000, "thumbnail is small: {}", body.len());
        let thumb = parse_image_header(&body).unwrap();
        assert_eq!(
            (thumb.width, thumb.height),
            (640, 480),
            "bucketed width, aspect kept"
        );

        let cache = cache_dir(&f.rt);
        let cached: Vec<_> = std::fs::read_dir(&cache).unwrap().collect();
        assert_eq!(cached.len(), 1);
        let first = cached[0].as_ref().unwrap().path();
        let mtime = std::fs::metadata(&first).unwrap().modified().unwrap();
        // Same bucket again: served from the cache, not made again.
        let (_, _, body2) = get(&f.app, "/api/media?thread=thr&path=design/big.png&w=620").await;
        assert_eq!(body, body2);
        assert_eq!(
            std::fs::metadata(&first).unwrap().modified().unwrap(),
            mtime
        );
        assert_eq!(std::fs::read_dir(&cache).unwrap().count(), 1);

        // Concurrent identical requests make one copy.
        let futs = (0..6).map(|_| get(&f.app, "/api/media?thread=thr&path=design/big.png&w=1000"));
        let all = futures_util::future::join_all(futs).await;
        assert!(all.iter().all(|r| r.0 == StatusCode::OK && r.2 == all[0].2));
        assert_eq!(std::fs::read_dir(&cache).unwrap().count(), 2);

        // Transparency is kept: PNG copy.
        let (_, headers, body) =
            get(&f.app, "/api/media?thread=thr&path=design/alpha.png&w=500").await;
        assert_eq!(headers[header::CONTENT_TYPE], "image/png");
        assert_eq!(parse_image_header(&body).unwrap().width, 512);

        // A new version of the file gets a new copy.
        std::thread::sleep(std::time::Duration::from_millis(20));
        std::fs::write(f.root.join("design/big.png"), png(1600, 800, false)).unwrap();
        let (_, _, body) = get(&f.app, "/api/media?thread=thr&path=design/big.png&w=600").await;
        let thumb = parse_image_header(&body).unwrap();
        assert_eq!((thumb.width, thumb.height), (640, 320));
    }

    #[test]
    fn prunes_oldest_copies() {
        let dir = tempfile::tempdir().unwrap();
        for i in 0..5 {
            std::fs::write(dir.path().join(format!("{i}.jpg")), vec![0u8; 100]).unwrap();
            std::thread::sleep(std::time::Duration::from_millis(15));
        }
        prune_cache(dir.path(), 250);
        let mut left: Vec<String> = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        left.sort();
        assert_eq!(left, vec!["3.jpg", "4.jpg"]);
    }

    #[test]
    fn temp_folders_are_roots_in_the_daemon() {
        let f = fixture();
        let with = allowed_roots(&f.rt, true);
        let tmp = std::env::temp_dir().canonicalize().unwrap();
        assert!(with.contains(&tmp));
        let without = allowed_roots(&f.rt, false);
        assert_eq!(without, vec![f.root.clone()]);
    }
}
