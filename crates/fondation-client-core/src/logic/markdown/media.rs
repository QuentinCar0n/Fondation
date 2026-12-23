//! Images of a reply (`MarkdownMediaLoader.swift`, `MarkdownImageTile.swift`): where they are read,
//! which copy to ask for, what a failure says.

use serde::Deserialize;

use crate::logic::percent::{decode_or_raw, encode};
use crate::logic::swift_text::{last_path_component, trim};

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MarkdownMediaSource {
    /// http(s) or `data:` address, loaded as it is.
    Web { url: String },
    /// A file this device can read.
    Local { path: String },
    /// A file of the host, read through the daemon, which resolves `~` and relative paths.
    Host { path: String },
}

/// What a target could be before the app says whether a file exists on this device.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownMediaCandidate {
    /// The source when `local_path` does not exist here (or is none).
    pub source: MarkdownMediaSource,
    /// If this file exists on this device, read it instead of asking the host. `~` is not expanded:
    /// the app replaces it by the home folder.
    pub local_path: Option<String>,
    /// Name for a saved or shared file.
    pub file_name: String,
}

/// `MarkdownMediaSource.of`; none for a target that is no image file (another scheme, an anchor).
#[uniffi::export]
pub fn markdown_media_source(target: String) -> Option<MarkdownMediaCandidate> {
    let mut target = trim(&target);
    if let Some(inner) = target.strip_prefix('<').and_then(|t| t.strip_suffix('>')) {
        target = inner;
    }
    if target.is_empty() {
        return None;
    }
    let lower = target.to_lowercase();
    if ["http://", "https://", "data:"]
        .iter()
        .any(|s| lower.starts_with(s))
    {
        let name = target.split(['?', '#']).next().unwrap_or(target);
        let path = name.split_once("://").and_then(|(_, r)| r.split_once('/'));
        let name = path.map_or("", |(_, p)| last_path_component(p));
        return Some(MarkdownMediaCandidate {
            source: MarkdownMediaSource::Web { url: target.into() },
            local_path: None,
            file_name: if name.is_empty() {
                "image".into()
            } else {
                decode_or_raw(name)
            },
        });
    }
    let path = if lower.starts_with("file://") {
        let rest = &target["file://".len()..];
        // The host of the address (`file://localhost/tmp`) is not part of the path.
        let path = &rest[rest.find('/').unwrap_or(rest.len())..];
        decode_or_raw(path.split(['?', '#']).next().unwrap_or(path))
    } else {
        // A scheme has more than one letter: `C:` is a drive.
        let scheme = target.split_once(':').map(|(s, _)| s);
        if scheme.is_some_and(|s| !s.contains('/') && s.chars().nth(1).is_some()) {
            return None;
        }
        decode_or_raw(target)
    };
    if path.starts_with('#') {
        return None;
    }
    let absolute = path.starts_with('/') || path.starts_with("~/");
    Some(MarkdownMediaCandidate {
        file_name: last_path_component(&path).to_string(),
        local_path: absolute.then(|| path.clone()),
        source: MarkdownMediaSource::Host { path },
    })
}

/// A daemon route with its query, in order.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownMediaRequest {
    pub path: String,
    pub query: Vec<MarkdownMediaQuery>,
    /// `path` and the encoded query, to put after the address of the daemon.
    pub path_and_query: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownMediaQuery {
    pub name: String,
    pub value: String,
}

fn request(route: &str, query: Vec<(&str, Option<String>)>) -> MarkdownMediaRequest {
    let query: Vec<MarkdownMediaQuery> = query
        .into_iter()
        .filter_map(|(name, value)| {
            value.map(|value| MarkdownMediaQuery {
                name: name.into(),
                value,
            })
        })
        .collect();
    // A plus is written %2B: the daemon would read it as a space.
    let items: Vec<String> = query
        .iter()
        .map(|q| format!("{}={}", q.name, encode(&q.value, "-._~/:")))
        .collect();
    MarkdownMediaRequest {
        path: route.into(),
        path_and_query: format!("{route}?{}", items.join("&")),
        query,
    }
}

/// Size and version of an image of the host.
#[uniffi::export]
pub fn markdown_media_meta_request(
    path: String,
    thread_id: Option<String>,
) -> MarkdownMediaRequest {
    let query = vec![("path", Some(path)), ("thread", thread_id)];
    request("/api/media/meta", query)
}

/// An image of the host, at most `width` pixels wide (rounded up to a shared step; none: the
/// original). With its version the address never changes content and can be cached for good.
#[uniffi::export]
pub fn markdown_media_image_request(
    path: String,
    thread_id: Option<String>,
    width: Option<u32>,
    version: Option<String>,
) -> MarkdownMediaRequest {
    let width = width.map(|w| markdown_media_width(w).to_string());
    let query = vec![
        ("path", Some(path)),
        ("w", width),
        ("v", version),
        ("thread", thread_id),
    ];
    request("/api/media", query)
}

/// `bucket`: the width asked for, so that near screen sizes share a copy.
#[uniffi::export]
pub fn markdown_media_width(pixels: u32) -> u32 {
    const STEPS: [u32; 10] = [256, 384, 512, 640, 828, 1024, 1280, 1600, 2048, 2560];
    STEPS.into_iter().find(|s| *s >= pixels).unwrap_or(2560)
}

/// Why an image did not load.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MarkdownMediaError {
    pub reason: String,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum MarkdownMediaFailure {
    /// The host did not answer.
    Offline,
    TimedOut,
    Undecodable,
    NoHost,
    /// A file of this device that cannot be read.
    LocalFile,
    /// The daemon answered with an error.
    Status {
        status: u16,
        body: String,
    },
}

#[uniffi::export]
pub fn markdown_media_error(failure: MarkdownMediaFailure) -> MarkdownMediaError {
    #[derive(Deserialize)]
    struct Body {
        error: Option<String>,
        reason: Option<String>,
    }
    let error = |reason: &str, message: &str| MarkdownMediaError {
        reason: reason.into(),
        message: message.into(),
    };
    match failure {
        MarkdownMediaFailure::Offline => error("offline", "The host did not answer."),
        MarkdownMediaFailure::TimedOut => error("timed-out", "The image took too long to arrive."),
        MarkdownMediaFailure::Undecodable => {
            error("undecodable", "This image format cannot be shown.")
        }
        MarkdownMediaFailure::NoHost => error(
            "no-host",
            "The image is on the host and no host is connected.",
        ),
        MarkdownMediaFailure::LocalFile => error("not-found", "The image file cannot be read."),
        MarkdownMediaFailure::Status { status, body } => {
            let http = format!("http-{status}");
            if let Ok(Body {
                error: Some(message),
                reason,
            }) = serde_json::from_str(&body)
            {
                return error(&reason.unwrap_or(http), &message);
            }
            match status {
                403 => error("forbidden", "This connection cannot read host files."),
                404 => error("not-found", "The image file is not on the host."),
                _ => error(&http, "The host could not send the image."),
            }
        }
    }
}

/// What an image tile shows, and what happens to it.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum MarkdownImageState {
    /// The placeholder, in the proportions of the image when its size is known.
    Loading,
    Shown,
    Failed {
        error: MarkdownMediaError,
    },
}

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum MarkdownImageEvent {
    /// The tile came on screen. `cached`: the decoded image is in memory.
    Appeared {
        cached: bool,
    },
    Loaded,
    /// The tile left the screen before the end: silent, it loads again when it comes back.
    Cancelled,
    Failed {
        error: MarkdownMediaError,
    },
    Retry,
}

/// State of the tile after an event, and what the app does then.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MarkdownImageStep {
    pub state: MarkdownImageState,
    /// Ask for the size and version first (host and local files; the web has none), then for the
    /// pixels.
    pub load: bool,
    /// Forget the size and version kept for this image before loading.
    pub forget_meta: bool,
    /// Fade the image in: it was not there at once.
    pub fade: bool,
}

/// The loading sequence of `MarkdownImageTile`.
#[uniffi::export]
pub fn markdown_image_step(
    state: MarkdownImageState,
    event: MarkdownImageEvent,
) -> MarkdownImageStep {
    let step = |state, load, forget_meta, fade| MarkdownImageStep {
        state,
        load,
        forget_meta,
        fade,
    };
    match (state, event) {
        (_, MarkdownImageEvent::Appeared { cached: true }) => {
            step(MarkdownImageState::Shown, false, false, false)
        }
        (MarkdownImageState::Loading, MarkdownImageEvent::Appeared { .. }) => {
            step(MarkdownImageState::Loading, true, false, false)
        }
        (_, MarkdownImageEvent::Loaded) => step(MarkdownImageState::Shown, false, false, true),
        (MarkdownImageState::Loading, MarkdownImageEvent::Failed { error }) => {
            step(MarkdownImageState::Failed { error }, false, false, true)
        }
        (MarkdownImageState::Failed { .. }, MarkdownImageEvent::Retry) => {
            step(MarkdownImageState::Loading, true, true, false)
        }
        (state, _) => step(state, false, false, false),
    }
}

/// Key of a save or share of an image in the viewer, which has no address of its own.
#[uniffi::export]
pub fn markdown_gallery_job_key(page: u32, file_name: String) -> String {
    format!("fondation-media://{page}/{}", encode(&file_name, "-._~"))
}
