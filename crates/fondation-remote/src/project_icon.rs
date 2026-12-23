//! Project icons detected from the project directory.
//!
//! `GET /api/projects/{project_id}/icon` returns the best image the project already ships: an Xcode
//! app icon (largest PNG of an `*.appiconset`), an `apple-touch-icon`, a favicon, a `logo`/`icon`
//! file under the usual web folders, or a logo kept in `.github`/`docs`. The search is bounded: a few
//! levels deep, a capped number of directory entries, a size cap per file, and dependency or build
//! folders (`node_modules`, `.git`, `target`, `build`, ...) are never entered.
//!
//! Responses carry a strong `ETag` (a hash of the bytes) and honour `If-None-Match` with a 304, so
//! clients can keep the image on disk and revalidate cheaply. 404 when the project has no icon: the
//! client then draws its own generated icon from the project name.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

use axum::Router;
use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use parking_lot::Mutex;
use sha2::{Digest, Sha256};

use crate::FondationRuntime;

/// Largest file served as an icon.
pub const MAX_ICON_BYTES: u64 = 2 * 1024 * 1024;
/// Deepest directory level searched for `*.appiconset` (root is level 0).
const MAX_APPICON_DEPTH: usize = 6;
/// Directory entries read in total while looking for app icons.
const MAX_SCANNED_ENTRIES: usize = 6_000;
/// How long a detection result is reused before the directory is searched again.
const DETECTION_TTL: Duration = Duration::from_secs(60);

/// Directories never entered: dependencies, VCS data, build output.
const SKIPPED_DIRS: &[&str] = &[
    "node_modules",
    ".git",
    ".hg",
    ".svn",
    "target",
    "build",
    "Build",
    "dist",
    "out",
    ".build",
    "DerivedData",
    "Pods",
    "Carthage",
    "vendor",
    ".next",
    ".nuxt",
    ".turbo",
    ".cache",
    ".venv",
    "venv",
    "__pycache__",
    ".gradle",
    "coverage",
];

/// Well-known single files, best first (after app icons).
const FIXED_CANDIDATES: &[&str] = &[
    "apple-touch-icon.png",
    "public/apple-touch-icon.png",
    "static/apple-touch-icon.png",
    "app/apple-icon.png",
    "src/app/apple-icon.png",
    "icon.png",
    "app/icon.png",
    "src/app/icon.png",
    "assets/icon.png",
    "public/icon.png",
    "favicon.png",
    "public/favicon.png",
    "static/favicon.png",
    "assets/favicon.png",
    "logo.png",
    "favicon.ico",
    "public/favicon.ico",
    "app/favicon.ico",
    "src/app/favicon.ico",
    "static/favicon.ico",
    "assets/favicon.ico",
    "favicon.svg",
    "public/favicon.svg",
    "app/icon.svg",
    "src/app/icon.svg",
    "static/favicon.svg",
    "assets/favicon.svg",
    "logo.svg",
];

/// Folders whose top level is scanned for files named like `logo*` or `icon*`.
const LOGO_DIRS: &[&str] = &[
    "public",
    "static",
    "assets",
    ".github",
    ".github/assets",
    ".github/images",
    "docs",
    "docs/assets",
    "docs/images",
    "images",
    "media",
];

pub fn project_icon_router() -> Router<Arc<FondationRuntime>> {
    Router::new().route("/api/projects/{project_id}/icon", get(api_project_icon))
}

/// Icon found for a project directory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DetectedIcon {
    pub path: PathBuf,
    /// Pixel width when known (PNG header), used to prefer the sharpest file.
    pub width: Option<u32>,
}

/// Best icon shipped by the project at `root`, if any.
pub fn find_project_icon(root: &Path) -> Option<DetectedIcon> {
    if let Some(found) = find_app_icon(root) {
        return Some(found);
    }
    if let Some(found) = find_fixed(root) {
        return Some(found);
    }
    // Monorepos: the web app often lives in `apps/web`, `packages/site`, `frontend`...
    for sub in subproject_roots(root) {
        if let Some(found) = find_fixed(&sub) {
            return Some(found);
        }
    }
    find_logo_file(root)
}

/// Windows: false when a link on the way to `p` leaves the drives (a share): this route takes no
/// token, and following the link would make Windows sign in there. Always true elsewhere.
fn reachable(root: &Path, p: &Path) -> bool {
    fondation_platform::drive_path::check(p, &[root.to_path_buf()]).is_ok()
}

fn find_fixed(root: &Path) -> Option<DetectedIcon> {
    FIXED_CANDIDATES
        .iter()
        .map(|rel| root.join(rel))
        .find_map(|p| {
            (reachable(root, &p) && usable_file(&p) && !is_tiny_png(&p)).then(|| DetectedIcon {
                width: png_width(&p),
                path: p,
            })
        })
}

/// Folders of a monorepo that can hold their own web app, checked one level deep.
const SUBPROJECT_PARENTS: &[&str] = &["apps", "packages"];
const SUBPROJECT_DIRS: &[&str] = &["web", "frontend", "client", "site", "www", "app"];
/// Children of `apps/` or `packages/` looked at, per folder.
const MAX_SUBPROJECTS: usize = 24;

fn subproject_roots(root: &Path) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = SUBPROJECT_DIRS
        .iter()
        .map(|d| root.join(d))
        .filter(|p| reachable(root, p) && p.is_dir())
        .collect();
    for parent in SUBPROJECT_PARENTS {
        let parent = root.join(parent);
        if !reachable(root, &parent) {
            continue;
        }
        let Ok(rd) = std::fs::read_dir(parent) else {
            continue;
        };
        let mut kids: Vec<PathBuf> = rd
            .flatten()
            .filter(|e| e.file_type().is_ok_and(|t| t.is_dir()))
            .filter(|e| {
                let n = e.file_name();
                let n = n.to_string_lossy();
                !n.starts_with('.') && !SKIPPED_DIRS.contains(&n.as_ref())
            })
            .map(|e| e.path())
            .collect();
        kids.sort();
        // Web-looking names first, so `apps/web` beats `apps/admin-tools`.
        kids.sort_by_key(|p| {
            let n = p
                .file_name()
                .map(|n| n.to_string_lossy().to_ascii_lowercase())
                .unwrap_or_default();
            !SUBPROJECT_DIRS.iter().any(|d| n == *d || n.starts_with(d))
        });
        out.extend(kids.into_iter().take(MAX_SUBPROJECTS));
    }
    out
}

/// Largest PNG of the best `*.appiconset` found within a few levels of `root`.
fn find_app_icon(root: &Path) -> Option<DetectedIcon> {
    let mut best: Option<DetectedIcon> = None;
    let mut budget = MAX_SCANNED_ENTRIES;
    let mut stack: Vec<(PathBuf, usize)> = vec![(root.to_path_buf(), 0)];
    while let Some((dir, depth)) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&dir) else {
            continue;
        };
        let mut children = Vec::new();
        for entry in rd.flatten() {
            if budget == 0 {
                return best;
            }
            budget -= 1;
            let Ok(ft) = entry.file_type() else { continue };
            // Never follow symlinks: they can point out of the project or loop.
            if !ft.is_dir() {
                continue;
            }
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.ends_with(".appiconset") {
                if let Some(c) = largest_png_in(&entry.path()) {
                    let better = match &best {
                        None => true,
                        Some(b) => {
                            let (cw, bw) = (c.width.unwrap_or(0), b.width.unwrap_or(0));
                            cw > bw
                                || (cw == bw
                                    && c.path.components().count() < b.path.components().count())
                        }
                    };
                    if better {
                        best = Some(c);
                    }
                }
                continue;
            }
            if depth + 1 > MAX_APPICON_DEPTH || SKIPPED_DIRS.contains(&name.as_ref()) {
                continue;
            }
            // Hidden folders hold tooling, not app sources (`.github` is handled separately).
            if name.starts_with('.') {
                continue;
            }
            children.push(entry.path());
        }
        // Sorted so the result does not depend on directory order.
        children.sort();
        for c in children.into_iter().rev() {
            stack.push((c, depth + 1));
        }
    }
    best
}

/// Tinted, dark or monochrome variants (iOS 18 icon appearances) make poor project icons.
fn is_variant_name(p: &Path) -> bool {
    let n = p
        .file_name()
        .map(|n| n.to_string_lossy().to_ascii_lowercase())
        .unwrap_or_default();
    ["tinted", "dark", "mono"].iter().any(|k| n.contains(k))
}

fn largest_png_in(dir: &Path) -> Option<DetectedIcon> {
    let mut best: Option<DetectedIcon> = None;
    for entry in std::fs::read_dir(dir).ok()?.flatten() {
        let p = entry.path();
        let is_png = p
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("png"));
        if !is_png || !usable_file(&p) {
            continue;
        }
        let w = png_width(&p);
        let rank = |path: &Path, width: Option<u32>| (!is_variant_name(path), width.unwrap_or(0));
        if best
            .as_ref()
            .is_none_or(|b| rank(&p, w) > rank(&b.path, b.width))
        {
            best = Some(DetectedIcon { path: p, width: w });
        }
    }
    best
}

/// A file named `logo*` or `icon*` (png, svg, ico) at the top of the usual asset folders.
fn find_logo_file(root: &Path) -> Option<DetectedIcon> {
    for dir in LOGO_DIRS {
        let dir = root.join(dir);
        if !reachable(root, &dir) {
            continue;
        }
        let Ok(rd) = std::fs::read_dir(dir) else {
            continue;
        };
        let mut found: Vec<(u8, PathBuf)> = rd
            .flatten()
            .filter_map(|e| {
                let p = e.path();
                let stem = p.file_stem()?.to_str()?.to_ascii_lowercase();
                let ext = p.extension()?.to_str()?.to_ascii_lowercase();
                let rank = match ext.as_str() {
                    "png" => 0,
                    "ico" => 1,
                    "svg" => 2,
                    _ => return None,
                };
                let named = stem.starts_with("logo")
                    || stem.starts_with("icon")
                    || stem.ends_with("-logo")
                    || stem.ends_with("_logo");
                (named && usable_file(&p)).then_some((rank, p))
            })
            .collect();
        found.sort();
        if let Some((_, p)) = found.into_iter().next() {
            return Some(DetectedIcon {
                width: png_width(&p),
                path: p,
            });
        }
    }
    None
}

fn usable_file(p: &Path) -> bool {
    std::fs::symlink_metadata(p)
        .map(|m| m.is_file() && m.len() > 0 && m.len() <= MAX_ICON_BYTES)
        .unwrap_or(false)
}

/// PNGs below 32 px wide make blurry icons; a bigger file further down the list is better.
fn is_tiny_png(p: &Path) -> bool {
    png_width(p).is_some_and(|w| w < 32)
}

/// Width from the PNG `IHDR` chunk, read from the first 24 bytes only.
pub fn png_width(p: &Path) -> Option<u32> {
    use std::io::Read;
    let mut head = [0u8; 24];
    std::fs::File::open(p).ok()?.read_exact(&mut head).ok()?;
    if &head[..8] != b"\x89PNG\r\n\x1a\n" || &head[12..16] != b"IHDR" {
        return None;
    }
    Some(u32::from_be_bytes([head[16], head[17], head[18], head[19]]))
}

pub fn icon_mime(path: &Path) -> &'static str {
    match path
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        Some("svg") => "image/svg+xml",
        Some("png") => "image/png",
        Some("jpg") | Some("jpeg") => "image/jpeg",
        _ => "image/x-icon",
    }
}

/// Strong entity tag for the icon bytes.
pub fn icon_etag(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let hex: String = digest[..12].iter().map(|b| format!("{b:02x}")).collect();
    format!("\"{hex}\"")
}

/// True when `If-None-Match` lists `etag` (or `*`).
pub fn etag_matches(if_none_match: &str, etag: &str) -> bool {
    if_none_match
        .split(',')
        .map(|t| t.trim().trim_start_matches("W/"))
        .any(|t| t == "*" || t == etag)
}

/// Detection results per project root, with the file's modification time so an edit shows up.
#[derive(Clone)]
struct CachedDetection {
    at: Instant,
    found: Option<(DetectedIcon, Option<SystemTime>)>,
}

fn detection_cache() -> &'static Mutex<HashMap<PathBuf, CachedDetection>> {
    static CACHE: std::sync::OnceLock<Mutex<HashMap<PathBuf, CachedDetection>>> =
        std::sync::OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn mtime(p: &Path) -> Option<SystemTime> {
    std::fs::metadata(p).and_then(|m| m.modified()).ok()
}

/// Cached `find_project_icon`: reuses a result younger than the TTL whose file did not change.
fn detect_cached(root: &Path) -> Option<DetectedIcon> {
    if let Some(c) = detection_cache().lock().get(root).cloned() {
        let fresh = c.at.elapsed() < DETECTION_TTL;
        let unchanged = match &c.found {
            Some((icon, m)) => mtime(&icon.path) == *m && usable_file(&icon.path),
            None => true,
        };
        if fresh && unchanged {
            return c.found.map(|(i, _)| i);
        }
    }
    let found = find_project_icon(root).map(|i| {
        let m = mtime(&i.path);
        (i, m)
    });
    detection_cache().lock().insert(
        root.to_path_buf(),
        CachedDetection {
            at: Instant::now(),
            found: found.clone(),
        },
    );
    found.map(|(i, _)| i)
}

/// The icon's path inside the project, `/` between folders on every system (the documented
/// form of a path relative to a repository).
fn icon_source(root: &Path, icon: &Path) -> String {
    let rel = icon
        .strip_prefix(root)
        .map(|r| r.to_string_lossy().into_owned())
        .unwrap_or_default();
    #[cfg(windows)]
    let rel = rel.replace('\\', "/");
    rel
}

async fn api_project_icon(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(project_id): AxumPath<String>,
    headers: HeaderMap,
) -> Response {
    let Some(root) = rt.resolve_project_root(&project_id) else {
        return (StatusCode::NOT_FOUND, "project not found").into_response();
    };
    let found = tokio::task::spawn_blocking(move || {
        let icon = detect_cached(&root)?;
        let bytes = std::fs::read(&icon.path).ok()?;
        let rel = icon_source(&root, &icon.path);
        Some((icon_mime(&icon.path), bytes, rel))
    })
    .await
    .ok()
    .flatten();
    let Some((mime, bytes, rel)) = found else {
        return (StatusCode::NOT_FOUND, "no icon").into_response();
    };
    let etag = icon_etag(&bytes);
    let mut out_headers = HeaderMap::new();
    if let Ok(v) = HeaderValue::from_str(&etag) {
        out_headers.insert(header::ETAG, v);
    }
    out_headers.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, max-age=300"),
    );
    if let Ok(v) = HeaderValue::from_str(&rel) {
        out_headers.insert("x-fondation-icon-source", v);
    }
    let revalidated = headers
        .get(header::IF_NONE_MATCH)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| etag_matches(v, &etag));
    if revalidated {
        return (StatusCode::NOT_MODIFIED, out_headers).into_response();
    }
    out_headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(mime));
    (StatusCode::OK, out_headers, bytes).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn icon_source_uses_slashes() {
        let root = std::env::temp_dir().join("proj");
        let icon = root.join("public").join("favicon.ico");
        assert_eq!(icon_source(&root, &icon), "public/favicon.ico");
        assert_eq!(icon_source(&root, &std::env::temp_dir()), "");
    }

    /// Minimal PNG header announcing `w`×`w` pixels (enough for `png_width`).
    fn png(w: u32) -> Vec<u8> {
        let mut v = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
        v.extend_from_slice(&w.to_be_bytes());
        v.extend_from_slice(&w.to_be_bytes());
        v.extend_from_slice(&[8, 6, 0, 0, 0]);
        v
    }

    fn write(root: &Path, rel: &str, bytes: &[u8]) -> PathBuf {
        let p = root.join(rel);
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(&p, bytes).unwrap();
        p
    }

    #[test]
    fn empty_project_has_no_icon() {
        let dir = tempfile::tempdir().unwrap();
        write(dir.path(), "README.md", b"# hi");
        assert_eq!(find_project_icon(dir.path()), None);
    }

    #[test]
    fn app_icon_set_wins_with_its_largest_png() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        write(root, "public/favicon.ico", b"ico");
        let set = "apple/Apps/Mac/Assets.xcassets/AppIcon.appiconset";
        write(root, &format!("{set}/icon_16.png"), &png(16));
        let big = write(root, &format!("{set}/icon_1024.png"), &png(1024));
        write(root, &format!("{set}/icon_512.png"), &png(512));
        write(root, &format!("{set}/Contents.json"), b"{}");
        let found = find_project_icon(root).unwrap();
        assert_eq!(found.path, big);
        assert_eq!(found.width, Some(1024));
    }

    #[test]
    fn plain_app_icon_beats_tinted_and_dark_variants() {
        let dir = tempfile::tempdir().unwrap();
        let set = dir.path().join("App/Assets.xcassets/AppIcon.appiconset");
        write(&set, "icon-dark-1024.png", &png(1024));
        write(&set, "icon-tinted-1024.png", &png(1024));
        let light = write(&set, "icon-light-1024.png", &png(1024));
        write(&set, "icon-512.png", &png(512));
        assert_eq!(find_project_icon(dir.path()).unwrap().path, light);
    }

    #[test]
    fn finds_the_favicon_of_a_monorepo_web_app() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        write(root, "apps/admin/README.md", b"admin");
        write(root, "apps/web/dist/favicon.ico", b"built");
        let fav = write(root, "apps/web/public/favicon.svg", b"<svg/>");
        write(root, "node_modules/x/public/favicon.ico", b"dep");
        assert_eq!(find_project_icon(root).unwrap().path, fav);
    }

    #[test]
    fn prefers_the_sharpest_of_several_app_icon_sets() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        write(
            root,
            "MobileApp/Assets.xcassets/AppIcon.appiconset/a.png",
            &png(180),
        );
        let mac = write(
            root,
            "MacApp/Assets.xcassets/AppIcon.appiconset/b.png",
            &png(1024),
        );
        assert_eq!(find_project_icon(root).unwrap().path, mac);
    }

    #[test]
    fn skips_dependency_and_build_folders() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        for skipped in [
            "node_modules/pkg",
            ".git/x",
            "target/debug",
            "build/out",
            "DerivedData/y",
        ] {
            write(
                root,
                &format!("{skipped}/Assets.xcassets/AppIcon.appiconset/i.png"),
                &png(1024),
            );
        }
        assert_eq!(find_project_icon(root), None);
    }

    #[test]
    fn respects_the_depth_limit() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        write(
            root,
            "a/b/c/d/e/f/g/h/Assets.xcassets/AppIcon.appiconset/i.png",
            &png(1024),
        );
        assert_eq!(find_project_icon(root), None);
    }

    #[test]
    fn falls_back_to_touch_icon_then_favicon() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let fav = write(root, "public/favicon.ico", b"ico-bytes");
        assert_eq!(find_project_icon(root).unwrap().path, fav);
        let touch = write(root, "public/apple-touch-icon.png", &png(180));
        assert_eq!(find_project_icon(root).unwrap().path, touch);
    }

    #[test]
    fn tiny_png_favicon_loses_to_a_larger_icon() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        write(root, "favicon.png", &png(16));
        let ico = write(root, "favicon.ico", b"ico-bytes");
        assert_eq!(find_project_icon(root).unwrap().path, ico);
    }

    #[test]
    fn finds_a_logo_in_github_or_public() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        write(root, ".github/workflows/ci.yml", b"on: push");
        let logo = write(root, ".github/logo-dark.svg", b"<svg/>");
        assert_eq!(find_project_icon(root).unwrap().path, logo);
        let png_logo = write(root, "public/logo192.png", &png(192));
        assert_eq!(find_project_icon(root).unwrap().path, png_logo);
    }

    #[test]
    fn oversized_files_are_ignored() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let big = vec![0u8; (MAX_ICON_BYTES + 1) as usize];
        write(root, "favicon.ico", &big);
        assert_eq!(find_project_icon(root), None);
    }

    #[cfg(unix)]
    #[test]
    fn symlinked_files_and_folders_are_not_followed() {
        let outside = tempfile::tempdir().unwrap();
        let secret = write(outside.path(), "favicon.ico", b"ico");
        write(
            outside.path(),
            "App/Assets.xcassets/AppIcon.appiconset/i.png",
            &png(1024),
        );
        let dir = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(&secret, dir.path().join("favicon.ico")).unwrap();
        std::os::unix::fs::symlink(outside.path().join("App"), dir.path().join("App")).unwrap();
        assert_eq!(find_project_icon(dir.path()), None);
    }

    #[test]
    fn etag_is_stable_and_matches_if_none_match() {
        let a = icon_etag(b"abc");
        assert_eq!(a, icon_etag(b"abc"));
        assert_ne!(a, icon_etag(b"abd"));
        assert!(a.starts_with('"') && a.ends_with('"'));
        assert!(etag_matches(&a, &a));
        assert!(etag_matches(&format!("\"x\", W/{a}"), &a));
        assert!(etag_matches("*", &a));
        assert!(!etag_matches("\"other\"", &a));
    }

    #[test]
    fn cached_detection_sees_a_new_icon_after_removal() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let fav = write(root, "favicon.ico", b"ico");
        assert_eq!(detect_cached(root).unwrap().path, fav);
        std::fs::remove_file(&fav).unwrap();
        assert_eq!(detect_cached(root), None);
    }

    #[test]
    fn mime_types() {
        assert_eq!(icon_mime(Path::new("a.PNG")), "image/png");
        assert_eq!(icon_mime(Path::new("a.svg")), "image/svg+xml");
        assert_eq!(icon_mime(Path::new("a.ico")), "image/x-icon");
    }
}
