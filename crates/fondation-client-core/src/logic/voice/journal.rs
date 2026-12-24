//! The dictations on disk: no word is lost (`DictationJournal.swift`).
//!
//! Each take has a folder with `manifest.json` and `part-0000.pcm`, `part-0001.pcm`...: mono, 16
//! kHz, 16 bits little endian, no header, so that what was written is there after a kill. The
//! audio goes only once the text is in a draft, or when the user asks.

use std::fs::File;
use std::io::Write;
use std::path::PathBuf;

use chrono::{DateTime, SecondsFormat, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use super::audio::{RATE, to_i16};
use super::settings::DictationLanguage;
use crate::logic::dates::iso_ms;
use crate::logic::private_file;

const PART: usize = 10 * RATE;
/// The current part is forced to disk no more often than this.
const SYNC_MS: i64 = 2_000;
const MAX_ATTEMPTS: u32 = 6;
const MIN_SECONDS: f64 = 0.3;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum DictationTakeState {
    /// The microphone is open, or the app was killed.
    Recording,
    /// To transcribe.
    Stopped,
    /// Tried, without the whole text.
    Failed,
    /// The text is ready, no draft has it yet.
    Transcribed,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Manifest {
    pub id: String,
    pub created_at: String,
    pub updated_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub origin_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub origin_label: Option<String>,
    pub language: String,
    pub state: DictationTakeState,
    pub attempts: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    pub seconds: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub transcribed_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub delivered_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paused_at: Option<Vec<String>>,
}

/// A dictation kept on this device.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DictationTake {
    pub id: String,
    pub created_at_ms: i64,
    /// The draft that gets the text: a thread, or `draft:<project>`.
    pub origin_key: Option<String>,
    pub origin_label: Option<String>,
    pub language: DictationLanguage,
    pub state: DictationTakeState,
    /// `interrupted`, `partial`, `no-speech`, `transcription-failed`...
    pub last_error: Option<String>,
    pub seconds: f64,
    pub text: Option<String>,
}

/// What to do with the takes when the app starts, or when the machine is back.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct DictationRecoveryPlan {
    /// `Dictation::transcribe_take`, in this order.
    pub transcribe: Vec<String>,
    /// Show "text ready". Never put it in a draft on its own: the draft may have it already.
    pub ready: Vec<String>,
}

fn now_text() -> String {
    Utc::now().to_rfc3339_opts(SecondsFormat::Secs, true)
}

#[derive(Debug, Clone)]
pub(super) struct Journal {
    root: PathBuf,
}

impl Journal {
    pub fn new(root: PathBuf) -> Self {
        Journal { root }
    }

    /// `None`: not an id of ours, so not a folder of ours either.
    fn folder(&self, id: &str) -> Option<PathBuf> {
        Uuid::try_parse(id).ok()?;
        Some(self.root.join(id))
    }

    fn read(&self, id: &str) -> Option<Manifest> {
        let text = std::fs::read_to_string(self.folder(id)?.join("manifest.json")).ok()?;
        serde_json::from_str(&text).ok()
    }

    fn write(&self, m: &Manifest) -> bool {
        let Some(file) = self.folder(&m.id).map(|f| f.join("manifest.json")) else {
            return false;
        };
        serde_json::to_string(m).is_ok_and(|text| private_file::write(&file, &text))
    }

    pub fn update(&self, id: &str, change: impl FnOnce(&mut Manifest)) {
        if let Some(mut m) = self.read(id) {
            change(&mut m);
            m.updated_at = now_text();
            self.write(&m);
        }
    }

    fn parts(&self, id: &str) -> Vec<PathBuf> {
        let Some(Ok(dir)) = self.folder(id).map(std::fs::read_dir) else {
            return vec![];
        };
        let mut out: Vec<_> = dir
            .flatten()
            .filter(|e| {
                let name = e.file_name();
                let name = name.to_string_lossy();
                name.starts_with("part-") && name.ends_with(".pcm")
            })
            .map(|e| e.path())
            .collect();
        out.sort_unstable();
        out
    }

    /// Every take, the oldest first. Its length is the one of its files: the app may have been
    /// killed before the manifest knew.
    pub fn takes(&self) -> Vec<Manifest> {
        let Ok(dir) = std::fs::read_dir(&self.root) else {
            return vec![];
        };
        let mut out: Vec<_> = dir
            .flatten()
            .filter_map(|e| {
                let mut m = self.read(e.file_name().to_str()?)?;
                let size = |p: &PathBuf| std::fs::metadata(p).map_or(0, |m| m.len());
                let bytes: u64 = self.parts(&m.id).iter().map(size).sum();
                m.seconds = bytes as f64 / 2.0 / RATE as f64;
                Some(m)
            })
            .collect();
        out.sort_by_key(|m| iso_ms(&m.created_at));
        out
    }

    pub fn take(&self, id: &str) -> Option<Manifest> {
        self.takes().into_iter().find(|m| m.id == id)
    }

    /// When the app starts, a take that still records was cut by a kill.
    pub fn seal(&self, but: Option<&str>) -> Vec<String> {
        let cut =
            |m: &Manifest| m.state == DictationTakeState::Recording && Some(m.id.as_str()) != but;
        self.takes()
            .into_iter()
            .filter(cut)
            .map(|m| {
                self.update(&m.id, |x| {
                    x.state = DictationTakeState::Stopped;
                    x.seconds = m.seconds;
                    x.last_error.get_or_insert("interrupted".into());
                });
                m.id
            })
            .collect()
    }

    pub fn mark_transcribed(&self, id: &str, text: &str) {
        self.update(id, |m| {
            m.state = DictationTakeState::Transcribed;
            m.text = Some(text.into());
            m.transcribed_at = Some(now_text());
            m.last_error = None;
        });
    }

    pub fn mark_failed(&self, id: &str, error: &str, text: Option<&str>) {
        self.update(id, |m| {
            m.state = DictationTakeState::Failed;
            m.attempts += 1;
            m.last_error = Some(error.into());
            if let Some(text) = text {
                m.text = Some(text.into());
            }
        });
    }

    /// A take with a part of its text gave it to the draft already: only the user tries it again.
    pub fn plan(&self, busy: &[String]) -> DictationRecoveryPlan {
        let mut plan = DictationRecoveryPlan::default();
        for m in self.takes() {
            if busy.contains(&m.id) || m.seconds <= MIN_SECONDS {
                continue;
            }
            let over = matches!(m.last_error.as_deref(), Some("partial" | "no-speech"));
            match m.state {
                DictationTakeState::Recording | DictationTakeState::Stopped => {
                    plan.transcribe.push(m.id);
                }
                DictationTakeState::Failed if !over && m.attempts < MAX_ATTEMPTS => {
                    plan.transcribe.push(m.id);
                }
                DictationTakeState::Transcribed if m.text.is_some_and(|t| !t.is_empty()) => {
                    plan.ready.push(m.id);
                }
                _ => {}
            }
        }
        plan
    }

    /// The whole audio.
    pub fn samples(&self, id: &str) -> Vec<f32> {
        let mut out = vec![];
        for part in self.parts(id) {
            let bytes = std::fs::read(part).unwrap_or_default();
            let sample = |b: &[u8; 2]| f32::from(i16::from_le_bytes(*b)) / 32767.0;
            out.extend(bytes.as_chunks().0.iter().map(sample));
        }
        out
    }

    pub fn remove(&self, id: &str) {
        if let Some(folder) = self.folder(id) {
            let _ = std::fs::remove_dir_all(folder);
        }
    }
}

impl Manifest {
    pub fn view(self) -> DictationTake {
        DictationTake {
            created_at_ms: iso_ms(&self.created_at).unwrap_or(0),
            language: DictationLanguage::from_wire(&self.language)
                .unwrap_or(DictationLanguage::Auto),
            id: self.id,
            origin_key: self.origin_key,
            origin_label: self.origin_label,
            state: self.state,
            last_error: self.last_error,
            seconds: self.seconds,
            text: self.text,
        }
    }
}

/// Writes the audio of a take as it comes.
pub(super) struct Writer {
    pub journal: Journal,
    pub id: String,
    folder: PathBuf,
    file: File,
    part: usize,
    in_part: usize,
    pub samples: usize,
    synced_at: DateTime<Utc>,
    closed: bool,
}

impl Writer {
    /// `None`: the disk refuses.
    pub fn open(
        journal: Journal,
        origin_key: Option<String>,
        origin_label: Option<String>,
        language: DictationLanguage,
    ) -> Option<Self> {
        let id = Uuid::new_v4().to_string().to_uppercase();
        let folder = journal.root.join(&id);
        std::fs::create_dir_all(&folder).ok()?;
        let now = now_text();
        let written = journal.write(&Manifest {
            id: id.clone(),
            created_at: now.clone(),
            updated_at: now,
            origin_key,
            origin_label,
            language: language.wire().into(),
            state: DictationTakeState::Recording,
            attempts: 0,
            last_error: None,
            seconds: 0.0,
            text: None,
            transcribed_at: None,
            delivered_at: None,
            paused_at: None,
        });
        let file = written.then(|| part_file(&folder, 0)).flatten()?;
        Some(Writer {
            journal,
            id,
            folder,
            file,
            part: 0,
            in_part: 0,
            samples: 0,
            synced_at: Utc::now(),
            closed: false,
        })
    }

    fn seconds(&self) -> f64 {
        self.samples as f64 / RATE as f64
    }

    fn next_part(&mut self) {
        let _ = self.file.sync_data();
        if let Some(file) = part_file(&self.folder, self.part + 1) {
            self.file = file;
            self.part += 1;
        }
        self.in_part = 0;
        self.synced_at = Utc::now();
    }

    /// `false`, once: the disk refused the sound. What came before is kept, and the take is
    /// closed at that length.
    pub fn append(&mut self, samples: &[f32]) -> bool {
        let mut rest = samples;
        while !self.closed && !rest.is_empty() {
            if self.in_part >= PART {
                self.next_part();
                let seconds = self.seconds();
                self.journal.update(&self.id, |m| m.seconds = seconds);
            }
            let (now, later) = rest.split_at(rest.len().min(PART - self.in_part));
            let bytes: Vec<u8> = now.iter().flat_map(|s| to_i16(*s).to_le_bytes()).collect();
            if let Err(e) = self.file.write_all(&bytes) {
                tracing::error!("dictation not written: {}", e.kind());
                self.close(DictationTakeState::Stopped);
                return false;
            }
            self.in_part += now.len();
            self.samples += now.len();
            rest = later;
        }
        let now = Utc::now();
        if (now - self.synced_at).num_milliseconds() >= SYNC_MS {
            let _ = self.file.sync_data();
            self.synced_at = now;
        }
        true
    }

    /// The audio after a pause goes to a new part, and the pause is written down.
    pub fn mark_pause(&mut self) {
        if self.closed {
            return;
        }
        if self.in_part > 0 {
            self.next_part();
        }
        let seconds = self.seconds();
        self.journal.update(&self.id, |m| {
            m.paused_at.get_or_insert_default().push(now_text());
            m.seconds = seconds;
        });
    }

    pub fn close(&mut self, state: DictationTakeState) {
        if std::mem::replace(&mut self.closed, true) {
            return;
        }
        let _ = self.file.sync_all();
        let seconds = self.seconds();
        self.journal.update(&self.id, |m| {
            m.state = state;
            m.seconds = seconds;
        });
    }
}

fn part_file(folder: &std::path::Path, part: usize) -> Option<File> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options
        .open(folder.join(format!("part-{part:04}.pcm")))
        .ok()
}
