//! Images, videos and other media of a reply on a phone: their kind, and the jobs that save or
//! share one (`MarkdownThreadB2Media.swift`, `MediaBusyIOS.swift`, `MediaLibrarySaveIOS.swift`).
//! What a target of a Markdown image is, and the menus, are in [`crate::logic::markdown`].

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};

use crate::logic::percent::decode_or_raw;
use crate::logic::swift_text::{last_path_component, path_extension};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum InlineMediaKind {
    Image,
    Video,
    Audio,
    /// A link with the name of the file.
    File,
}

fn url_path(url: &str) -> &str {
    let end = url.find(['?', '#']).unwrap_or(url.len());
    &url[..end]
}

/// How an image block of a reply shows, from the extension of its address.
#[uniffi::export]
pub fn inline_media_kind(url: String) -> InlineMediaKind {
    let ext = path_extension(url_path(&url)).to_lowercase();
    match ext.as_str() {
        "mp4" | "mov" | "m4v" | "webm" => InlineMediaKind::Video,
        "mp3" | "m4a" | "wav" | "aac" | "aif" | "aiff" | "caf" | "flac" | "ogg" | "opus" => {
            InlineMediaKind::Audio
        }
        "pdf" | "doc" | "docx" | "xls" | "xlsx" | "ppt" | "pptx" | "key" | "pages" | "numbers"
        | "zip" | "gz" | "tar" | "txt" | "rtf" | "csv" | "json" | "md" | "log" | "html" | "xml"
        | "yaml" | "yml" => InlineMediaKind::File,
        _ => InlineMediaKind::Image,
    }
}

/// Text of the link to a file; "Open <name>" is what a screen reader says.
#[uniffi::export]
pub fn inline_file_name(url: String, alt: String) -> String {
    let path = url_path(&url);
    // An address with a host alone has no file name.
    let path = match path.split_once("://") {
        Some((_, rest)) => rest.split_once('/').map_or("", |(_, p)| p),
        None => path,
    };
    let name = decode_or_raw(last_path_component(path));
    if !name.is_empty() && name != "/" {
        name
    } else if !alt.is_empty() {
        alt
    } else {
        "Open file".into()
    }
}

/// Place of a media among those of the same message, for "Previous" and "Next".
#[uniffi::export]
pub fn media_gallery_index(gallery: Vec<String>, url: String) -> u32 {
    gallery.iter().position(|u| *u == url).unwrap_or(0) as u32
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum MediaJob {
    SaveToLibrary,
    Share,
}

/// The button "Save" under a video.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MediaSaveButton {
    pub title: String,
    pub spoken: String,
    pub saving: bool,
    pub saved: bool,
    /// Nothing runs for this media.
    pub enabled: bool,
}

#[derive(Default)]
struct Jobs {
    running: HashMap<String, MediaJob>,
    saved: HashSet<String>,
}

/// One job at a time per media, for the life of the app.
#[derive(Default, uniffi::Object)]
pub struct MediaJobs {
    inner: Mutex<Jobs>,
}

impl MediaJobs {
    fn lock(&self) -> MutexGuard<'_, Jobs> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl MediaJobs {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    /// False when a job already runs for this media: do nothing then.
    pub fn start(&self, url: String, job: MediaJob) -> bool {
        let mut j = self.lock();
        if j.running.contains_key(&url) {
            return false;
        }
        j.running.insert(url, job);
        true
    }

    /// `ok`: the media is in the gallery. A share ends before the sheet of the system shows.
    pub fn finish(&self, url: String, ok: bool) {
        let mut j = self.lock();
        if j.running.remove(&url) == Some(MediaJob::SaveToLibrary) && ok {
            j.saved.insert(url);
        }
    }

    pub fn running(&self, url: String) -> Option<MediaJob> {
        self.lock().running.get(&url).copied()
    }

    /// `gallery`: how the system calls it ("Photos").
    pub fn save_button(&self, url: String, gallery: String) -> MediaSaveButton {
        let j = self.lock();
        let running = j.running.get(&url);
        let saving = running == Some(&MediaJob::SaveToLibrary);
        let saved = j.saved.contains(&url);
        let (title, spoken) = match (saving, saved) {
            // Swift reads "saved" first for the screen reader.
            (true, true) => ("Saving…", format!("Saved to {gallery}")),
            (true, false) => ("Saving…", "Saving video…".into()),
            (false, true) => ("Saved", format!("Saved to {gallery}")),
            (false, false) => ("Save", "Save video".into()),
        };
        MediaSaveButton {
            title: title.into(),
            spoken,
            saving,
            saved,
            enabled: running.is_none(),
        }
    }
}

/// The texts around a media saved to the gallery.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct MediaSaveTexts {
    /// Shown for 2 s, and said by the screen reader.
    pub done: String,
    pub toast_ms: u32,
    /// Title of the alert; its text is the reason, else `retry`.
    pub failed_title: String,
    pub retry: String,
    /// When the access was refused.
    pub no_access: String,
    /// Name of the file when the address gives none.
    pub fallback_name: String,
}

#[uniffi::export]
pub fn media_save_texts(is_video: bool, gallery: String) -> MediaSaveTexts {
    let (what, ext) = if is_video {
        ("video", "mp4")
    } else {
        ("image", "png")
    };
    MediaSaveTexts {
        done: format!("Saved to {gallery}"),
        toast_ms: 2_000,
        failed_title: format!("Could not save {what}"),
        retry: "Try again.".into(),
        no_access: format!("Allow {gallery} access in Settings to save media."),
        fallback_name: format!("media.{ext}"),
    }
}
