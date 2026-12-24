//! The segments one by one, in order: the chosen engine, then the others, then the words of the
//! device (`DictationSession.transcribe`, `DictationRecovery`).

use std::pin::Pin;
use std::sync::{Arc, Mutex};

use super::audio::{Chunk, Chunker, wav};
use super::cloud::Speech;
use super::engine::Engines;
use super::journal::Journal;
use super::settings::{DictationEngine, DictationLanguage, Settings};
use super::text::{DictationWord, Finish, detect, join, words};
use crate::client::lock;

/// Shorter than this, a segment does not tell the language: an English word must not turn a
/// French dictation.
const LANGUAGE_SECONDS: f64 = 2.5;

pub(super) type Preview = Arc<Mutex<Vec<DictationWord>>>;
pub(super) type Recognized = Option<(String, Option<DictationLanguage>)>;

/// The recognition of the system, on a file.
pub(super) trait Recognizer: Send + Sync {
    fn recognize(
        &self,
        wav: Vec<u8>,
        language: DictationLanguage,
        vocabulary: Vec<String>,
    ) -> Pin<Box<dyn Future<Output = Recognized> + Send + '_>>;
}

#[derive(Debug, Clone, Default, PartialEq)]
pub(super) struct Segment {
    pub index: usize,
    pub text: String,
    pub notice: Option<String>,
    /// The language of the dictation from now on.
    pub language: Option<DictationLanguage>,
    /// There was speech, and no engine gave its text.
    pub missed: bool,
}

pub(super) struct Segments {
    pub settings: Settings,
    pub engines: Engines,
    pub chosen: DictationEngine,
    /// Words heard live.
    pub preview: Preview,
    pub device: Arc<dyn Recognizer>,
    /// Found in the first long segment.
    language: Option<DictationLanguage>,
    said: Vec<String>,
}

impl Segments {
    pub fn new(
        settings: Settings,
        engines: Engines,
        chosen: DictationEngine,
        preview: Preview,
        device: Arc<dyn Recognizer>,
    ) -> Self {
        Segments {
            settings,
            engines,
            chosen,
            preview,
            device,
            language: None,
            said: vec![],
        }
    }

    pub fn set_language(&mut self, language: DictationLanguage) {
        self.settings.language = language;
        self.language = None;
    }

    fn finish(&self, text: &str, language: DictationLanguage) -> String {
        finish(&self.settings, language).text(text)
    }

    pub async fn transcribe(&mut self, chunk: Chunk) -> Segment {
        let mut out = Segment {
            index: chunk.index,
            ..Default::default()
        };
        if self.settings.sends(&chunk) {
            self.fill(&chunk, &mut out).await;
            out.missed = out.text.is_empty();
        }
        self.said.push(out.text.clone());
        out
    }

    async fn fill(&mut self, chunk: &Chunk, out: &mut Segment) {
        let audio = wav(&chunk.samples);
        let language = self.language.unwrap_or(self.settings.language);
        let prompt = join(&self.said);
        let speech = Speech {
            wav: &audio,
            language,
            vocabulary: &self.settings.vocabulary,
            prompt: &prompt,
        };
        let mut heard = None;
        for (kind, engine) in &self.engines {
            if let Ok((text, found)) = engine.transcribe(speech).await {
                heard = Some((*kind, text, found));
                break;
            }
        }
        let chosen = self.chosen.label();
        if let Some((kind, text, found)) = heard {
            if kind != self.chosen {
                out.notice = Some(format!("{chosen} failed, used {}", kind.label()));
            }
            if language == DictationLanguage::Auto && chunk.end - chunk.start >= LANGUAGE_SECONDS {
                self.language = found.or_else(|| detect(&text));
                out.language = self.language;
            }
            out.text = self.finish(&text, self.language.unwrap_or(language));
            return;
        }
        let device = DictationEngine::Device.label();
        out.notice = Some(format!("{chosen} unreachable, used {device}"));
        let live = words(&lock(&self.preview), chunk.start, chunk.end + 0.3);
        out.text = if live.is_empty() {
            let vocabulary = self.settings.vocabulary.clone();
            let text = self.device.recognize(audio, language, vocabulary).await;
            text.map_or(String::new(), |(t, _)| self.finish(&t, language))
        } else {
            self.finish(&live, language)
        };
    }
}

pub(super) fn finish(s: &Settings, language: DictationLanguage) -> Finish {
    Finish {
        language,
        vocabulary: s.vocabulary.clone(),
        remove_fillers: s.remove_fillers,
    }
}

/// Why a take has no text now; it stays on the device, but without audio.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DictationRecoveryFailure {
    NoAudio,
    NoSpeech,
    AllEnginesFailed,
}

/// The text of a take of the journal, written there before anyone delivers it.
pub(super) async fn recover(
    id: &str,
    journal: &Journal,
    s: &Settings,
    engines: &Engines,
    device: &dyn Recognizer,
) -> Result<String, DictationRecoveryFailure> {
    let samples = journal.samples(id);
    if samples.is_empty() {
        return Err(DictationRecoveryFailure::NoAudio);
    }
    let mut chunker = Chunker::default();
    let mut chunks = chunker.append(&samples);
    chunks.extend(chunker.flush());
    chunks.retain(|c| s.sends(c));
    let language = journal
        .take(id)
        .and_then(|m| DictationLanguage::from_wire(&m.language))
        .unwrap_or(s.language);
    let mut parts: Vec<String> = vec![];
    for c in chunks {
        let audio = wav(&c.samples);
        let prompt = parts.join(" ");
        let speech = Speech {
            wav: &audio,
            language,
            vocabulary: &s.vocabulary,
            prompt: &prompt,
        };
        let mut heard = None;
        for (_, engine) in engines {
            if let Ok(text) = engine.transcribe(speech).await {
                heard = Some(text);
                break;
            }
        }
        if heard.is_none() {
            heard = device
                .recognize(audio, language, s.vocabulary.clone())
                .await;
        }
        let Some((text, found)) = heard else {
            journal.mark_failed(id, "transcription-failed", None);
            return Err(DictationRecoveryFailure::AllEnginesFailed);
        };
        parts.push(finish(s, found.unwrap_or(language)).text(&text));
    }
    let text = join(parts);
    if text.is_empty() {
        journal.mark_failed(id, "no-speech", None);
        return Err(DictationRecoveryFailure::NoSpeech);
    }
    journal.mark_transcribed(id, &text);
    Ok(text)
}
