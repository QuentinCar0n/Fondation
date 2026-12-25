//! Media an agent sends to a chat (#29): `media_send` puts images, a video or an audio file in
//! the timeline as a `media` item that says its size, so the apps reserve the space before a byte
//! arrives. Contract: docs/specs/2026-12-23-artifacts-and-media.md.
//!
//! - `GET /api/media/files/{hash}/{name}`: the file with its own type, by ranges. Works through
//!   the remote connection like every other route. `name` only gives players an extension.
//! - `GET`, `POST /api/media/transcripts/{hash}`: its text, made on request (`transcript.rs`).
//!
//! The file is copied in the asset store when it is sent: the message keeps showing what the
//! agent sent, whatever happens to the file.

mod probe;
mod serve;
#[cfg(test)]
mod tests;
mod transcript;

pub(crate) use serve::blob;

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use fondation_auth::{AuthError, is_blake3_hex, write_atomic};
use fondation_protocol::{MediaFile, TurnItem, TurnItemKind};
use parking_lot::Mutex;
use probe::Kind;
use serde_json::{Value, json};

use crate::media::{
    MediaError, TEMP_ROOTS, home_dir, inside_roots, resolve_media_path, temp_roots,
};
use crate::{FondationRuntime, now_ms, provider_item_envelope};

const MAX_FILES: usize = 20;
const MAX_IMAGE: u64 = 64 << 20;
const MAX_AUDIO: u64 = 256 << 20;
const MAX_VIDEO: u64 = 1 << 30;
const TEXT_MAX: usize = 500;

pub(crate) fn handles(tool: &str) -> bool {
    tool == "media_send"
}

fn limit(kind: &Kind) -> u64 {
    match kind.media_type {
        "image" => MAX_IMAGE,
        "audio" => MAX_AUDIO,
        _ => MAX_VIDEO,
    }
}

fn text_arg(v: &Value, key: &str) -> Option<String> {
    let s = v.get(key)?.as_str()?.split_whitespace();
    let s = s.collect::<Vec<_>>().join(" ");
    (!s.is_empty()).then(|| s.chars().take(TEXT_MAX).collect())
}

/// One file of the call, opened and checked.
struct Source {
    file: File,
    name: String,
    kind: Kind,
    caption: Option<String>,
    alt: Option<String>,
}

/// Folders a thread's agent may send files from: its folder, its project, the temporary folders.
fn thread_roots(rt: &FondationRuntime, thread_id: &str) -> Reach {
    let mut roots: Vec<PathBuf> = [
        rt.resolve_thread_cwd(thread_id),
        rt.thread_project_root(thread_id),
    ]
    .into_iter()
    .flatten()
    .collect();
    if TEMP_ROOTS {
        roots.extend(temp_roots());
    }
    let real = |all: Vec<PathBuf>| -> Vec<PathBuf> {
        all.into_iter()
            .filter_map(|p| p.canonicalize().ok())
            .filter(|p| p != Path::new("/"))
            .collect()
    };
    let secrets = std::env::temp_dir().join("fondation-secrets");
    Reach {
        roots: real(roots),
        private: real(vec![rt.store.data_dir().to_path_buf(), secrets]),
    }
}

/// Where a thread's agent may send files from.
struct Reach {
    roots: Vec<PathBuf>,
    /// The daemon's own folders: a project that holds them, or the temporary folder, does not open
    /// them. A chat whose own folder is inside one keeps that folder.
    private: Vec<PathBuf>,
}

impl Reach {
    fn holds(&self, path: &Path) -> bool {
        let own = |folder: &Path| {
            self.roots
                .iter()
                .any(|r| r != folder && r.starts_with(folder) && path.starts_with(r))
        };
        inside_roots(path, &self.roots)
            && self.private.iter().all(|p| !path.starts_with(p) || own(p))
    }
}

/// Opens a file the thread may read. Links are followed first, then the real place is checked,
/// and checked again once the file is open: a link swapped in between gets nothing out.
fn open_checked(raw: &str, cwd: Option<&Path>, reach: &Reach) -> Result<File, String> {
    let refused = |e: MediaError| match e {
        MediaError::BadPath => "this path cannot be read".to_string(),
        MediaError::NotFound => "file not found".to_string(),
        _ => "outside the project folder and the temporary folder".to_string(),
    };
    let resolve = || {
        let path = resolve_media_path(raw, cwd, &home_dir()).map_err(refused)?;
        if reach.holds(&path) {
            Ok(path)
        } else {
            Err(refused(MediaError::OutsideRoots))
        }
    };
    let file = File::options()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(resolve()?)
        .map_err(|e| format!("cannot be read: {e}"))?;
    let opened = file.metadata().map_err(|e| e.to_string())?;
    let now = resolve()?.metadata().map_err(|e| e.to_string())?;
    if !opened.is_file() || (opened.dev(), opened.ino()) != (now.dev(), now.ino()) {
        return Err("the file changed while it was read".into());
    }
    Ok(file)
}

fn source(entry: &Value, cwd: Option<&Path>, reach: &Reach) -> Result<Source, String> {
    let path = entry.as_str().or_else(|| entry["path"].as_str());
    let path = path.ok_or("each file needs a path")?;
    let name = path.rsplit('/').next().unwrap_or(path).to_string();
    let fail = |e: String| format!("{path}: {e}");
    let mut file = open_checked(path, cwd, reach).map_err(fail)?;
    let mut head = Vec::new();
    (&mut file)
        .take(64)
        .read_to_end(&mut head)
        .and_then(|_| file.seek(SeekFrom::Start(0)))
        .map_err(|e| fail(e.to_string()))?;
    let kind = probe::sniff(&head).map_err(|e| fail(e.into()))?;
    let size = file.metadata().map_err(|e| fail(e.to_string()))?.len();
    if size > limit(&kind) {
        return Err(fail(format!(
            "too large ({} MB), the limit for {} is {} MB",
            size >> 20,
            kind.media_type,
            limit(&kind) >> 20
        )));
    }
    Ok(Source {
        file,
        name,
        kind,
        caption: text_arg(entry, "caption"),
        alt: text_arg(entry, "alt"),
    })
}

/// Copies a file in the asset store and reads what the apps need before it loads.
async fn store(rt: &Arc<FondationRuntime>, src: Source) -> Result<MediaFile, String> {
    let Source {
        mut file,
        name,
        mut kind,
        caption,
        alt,
    } = src;
    let assets = Arc::clone(&rt.assets);
    let (hash, size) =
        tokio::task::spawn_blocking(move || assets.put_reader(&mut file, limit(&kind)))
            .await
            .map_err(|e| e.to_string())?
            .map_err(|e| match e {
                AuthError::Io(e) if e.kind() == std::io::ErrorKind::FileTooLarge => {
                    format!("{name}: too large")
                }
                e => format!("{name}: could not be stored: {e}"),
            })?;
    let work = tempfile::tempdir().map_err(|e| e.to_string())?;
    let blob = rt.assets.blob_path(&hash);
    let named = named_link(&blob, work.path()).unwrap_or(blob);
    let mut out = MediaFile {
        media_type: kind.media_type.into(),
        hash_blake3: hash,
        filename: name.clone(),
        mime: kind.mime.into(),
        size_bytes: size,
        width: None,
        height: None,
        duration_ms: None,
        caption,
        alt,
        poster: None,
        waveform: Vec::new(),
    };
    if kind.media_type == "image" {
        let path = named.clone();
        let info = tokio::task::spawn_blocking(move || crate::media::image_info(&path))
            .await
            .ok()
            .flatten()
            .filter(|i| i.width > 0 && i.height > 0)
            .ok_or_else(|| format!("{name}: this image is damaged"))?;
        (out.width, out.height) = (Some(info.width), Some(info.height));
        return Ok(out);
    }
    if kind.media_type == "video" {
        let movie = probe::movie(&named).ok_or_else(|| format!("{name}: this video is damaged"))?;
        out.duration_ms = movie.duration_ms;
        if movie.video {
            (out.width, out.height) = (movie.size.map(|s| s.0), movie.size.map(|s| s.1));
            if let Some(jpeg) = probe::poster(&named, work.path()).await {
                out.poster = rt.assets.put_bytes("poster.jpg", "image/jpeg", &jpeg).ok();
            }
            return Ok(out);
        }
        if !movie.audio {
            return Err(format!("{name}: no picture and no sound in this file"));
        }
        kind.media_type = "audio";
        out.media_type = "audio".into();
        if kind.ext == "mp4" {
            out.mime = "audio/mp4".into();
        }
    }
    out.duration_ms = match out.duration_ms {
        Some(d) => Some(d),
        None => probe::audio_duration(&named).await,
    };
    if out.duration_ms.is_none() {
        return Err(format!("{name}: this audio file is damaged"));
    }
    out.waveform = probe::waveform(&named, out.duration_ms, work.path()).await;
    Ok(out)
}

/// A second name of a blob, with the extension the system tools need.
fn named_link(blob: &Path, dir: &Path) -> Option<PathBuf> {
    let mut head = Vec::new();
    File::open(blob)
        .ok()?
        .take(64)
        .read_to_end(&mut head)
        .ok()?;
    let path = dir.join(format!("file.{}", probe::sniff(&head).ok()?.ext));
    std::fs::hard_link(blob, &path)
        .or_else(|_| std::os::unix::fs::symlink(blob, &path))
        .ok()?;
    Some(path)
}

/// `media_send`: every file is checked before anything is sent, so a call never half works.
pub(crate) async fn call_tool(rt: &Arc<FondationRuntime>, args: &Value) -> Result<Value, String> {
    let thread_id = args
        .get("thread_id")
        .and_then(Value::as_str)
        .ok_or("missing thread_id")?
        .to_string();
    let cwd = rt
        .resolve_thread_cwd(&thread_id)
        .ok_or("thread_not_found")?;
    let one = [args.clone()];
    let entries = match args.get("files").and_then(Value::as_array) {
        Some(list) => list.as_slice(),
        None if args.get("path").is_some() => &one,
        None => return Err("missing files".into()),
    };
    if entries.is_empty() || entries.len() > MAX_FILES {
        return Err(format!("send 1 to {MAX_FILES} files"));
    }
    let reach = thread_roots(rt, &thread_id);
    let sources = entries
        .iter()
        .map(|e| source(e, Some(&cwd), &reach))
        .collect::<Result<Vec<_>, _>>()?;
    let mut files = Vec::with_capacity(sources.len());
    for s in sources {
        files.push(store(rt, s).await?);
    }
    remember(rt.store.data_dir(), &thread_id, &files);

    // Images that follow each other make one group; a video or an audio file stands alone.
    let mut groups: Vec<Vec<MediaFile>> = Vec::new();
    for f in files {
        match groups.last_mut() {
            Some(g) if f.media_type == "image" && g[0].media_type == "image" => g.push(f),
            _ => groups.push(vec![f]),
        }
    }
    let group_caption = args.get("files").and_then(|_| text_arg(args, "caption"));
    let last = groups.len() - 1;
    let mut sent = Vec::new();
    for (n, media) in groups.into_iter().enumerate() {
        let now = now_ms();
        let item = TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: thread_id.clone(),
            run_id: "media_send".into(),
            ordinal: rt.next_ordinal(&thread_id),
            created_at_ms: now,
            updated_at_ms: now,
            kind: TurnItemKind::Media {
                media: media.clone(),
                caption: group_caption.clone().filter(|_| n == last),
            },
        };
        for m in &media {
            sent.push(json!({
                "item_id": item.id,
                "type": m.media_type,
                "filename": m.filename,
                "size_bytes": m.size_bytes,
                "width": m.width,
                "height": m.height,
                "duration_ms": m.duration_ms,
            }));
        }
        rt.dispatch(provider_item_envelope(item))?;
    }
    Ok(json!({ "sent": sent }))
}

// ── Retention ──

/// Hash of each sent blob (posters too), with the chats it was sent to.
type Sent = BTreeMap<String, Vec<String>>;
static SENT: Mutex<()> = Mutex::new(());

fn sent_file(data_dir: &Path) -> PathBuf {
    data_dir.join("media/sent.json")
}

fn read_sent(data_dir: &Path) -> Sent {
    std::fs::read(sent_file(data_dir))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

fn write_sent(data_dir: &Path, sent: &Sent) {
    let saved = serde_json::to_vec(sent)
        .map_err(|e| e.to_string())
        .and_then(|b| write_atomic(&sent_file(data_dir), &b).map_err(|e| e.to_string()));
    if let Err(e) = saved {
        // The files are kept for ever instead of being deleted with their chat.
        tracing::warn!(error = %e, "media_ledger_failed");
    }
}

fn remember(data_dir: &Path, thread_id: &str, files: &[MediaFile]) {
    let _one = SENT.lock();
    let mut sent = read_sent(data_dir);
    for f in files {
        let poster = f.poster.as_ref().map(|p| &p.hash_blake3);
        for hash in std::iter::once(&f.hash_blake3).chain(poster) {
            let threads = sent.entry(hash.clone()).or_default();
            if !threads.iter().any(|t| t == thread_id) {
                threads.push(thread_id.into());
            }
        }
    }
    write_sent(data_dir, &sent);
}

/// Deletes the sent files whose chats are all gone and that nothing else names (a fork, a
/// message, a bot). Called by the artifact sweep.
pub(crate) fn sweep(rt: &FondationRuntime) {
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return;
    };
    let data_dir = rt.store.data_dir();
    let db = data_dir.join("state.sqlite");
    let _one = SENT.lock();
    let mut sent = read_sent(data_dir);
    let before = sent.len();
    sent.retain(|hash, threads| {
        if !is_blake3_hex(hash) {
            return false;
        }
        if threads.iter().any(|t| state.threads.contains_key(t)) {
            return true;
        }
        match crate::mcp_tools_attachments::find_references(&db, hash) {
            Ok(refs) if refs.is_empty() => {
                let _ = std::fs::remove_file(rt.assets.blob_path(hash));
                let _ = std::fs::remove_file(transcript::file(data_dir, hash));
                false
            }
            _ => true,
        }
    });
    if sent.len() != before {
        write_sent(data_dir, &sent);
    }
}

// ── Routes ──

pub(crate) fn media_send_router(rt: Arc<FondationRuntime>) -> Router {
    Router::new()
        .route("/api/media/files/{hash}/{name}", get(api_file))
        .route(
            "/api/media/transcripts/{hash}",
            get(transcript::api_get).post(transcript::api_start),
        )
        .with_state(rt)
}

fn missing() -> Response {
    (
        StatusCode::NOT_FOUND,
        Json(json!({ "error": "This file is no longer kept.", "reason": "not-found" })),
    )
        .into_response()
}

/// A stored blob that is an image, a video or an audio file.
fn stored(rt: &FondationRuntime, hash: &str) -> Option<(PathBuf, Kind)> {
    if !is_blake3_hex(hash) {
        return None;
    }
    let path = rt.assets.blob_path(hash);
    let mut head = Vec::new();
    File::open(&path)
        .ok()?
        .take(64)
        .read_to_end(&mut head)
        .ok()?;
    Some((path, probe::sniff(&head).ok()?))
}

/// The type comes from the bytes and is always a media type: whatever was uploaded, this route
/// never answers a page or a script.
async fn api_file(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((hash, _name)): AxumPath<(String, String)>,
    headers: HeaderMap,
) -> Response {
    match stored(&rt, &hash) {
        Some((path, kind)) => serve::blob(&path, &hash, kind.mime, &headers).await,
        None => missing(),
    }
}
