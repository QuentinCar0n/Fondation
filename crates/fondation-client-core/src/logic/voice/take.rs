//! One dictation, from the opening of the microphone to the final text (`DictationSession.swift`).
//! No clock, no thread: [`Take::on`] gets what happened and says what to do.

use std::collections::BTreeMap;

use super::audio::{Chunk, Chunker, Resampler, rms};
use super::journal::{DictationTakeState, Writer};
use super::microphone::{Look, Watchdog};
use super::segments::{Preview, Segment, finish};
use super::settings::{DictationEngine, DictationLanguage, Settings};
use super::text::{DictationWord, annotate, join, windows, words};
use crate::client::lock;

/// The words of the system are waited for this long after the microphone closed.
const LIVE_MS: i64 = 3_000;
/// Then the segments.
const SEGMENTS_MS: i64 = 20_000;
const MAX_PAUSE_MS: i64 = 600_000;
/// No sound since the start, then since the last sound.
const FIRST_SOUND_MS: i64 = 1_500;
const SILENT_MS: i64 = 2_500;
const LEVELS: usize = 32;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Enum)]
pub enum DictationPhase {
    #[default]
    Idle,
    Preparing,
    Recording,
    /// The last segments.
    Finishing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum DictationError {
    MicrophoneBlocked,
    StartFailed,
    TranscriptionFailed,
    NoSpeech,
    Unavailable,
}

impl DictationError {
    pub(super) fn wire(self) -> &'static str {
        match self {
            Self::MicrophoneBlocked => "microphone-blocked",
            Self::StartFailed => "start-failed",
            Self::TranscriptionFailed => "transcription-failed",
            Self::NoSpeech => "no-speech",
            Self::Unavailable => "unavailable",
        }
    }
}

/// What the composer and the live notification show.
#[derive(Debug, Clone, Default, PartialEq, uniffi::Record)]
pub struct DictationView {
    pub phase: DictationPhase,
    /// Of this dictation only: put it after what the draft had.
    pub text: String,
    /// 32 levels of the microphone, the newest last (`dictation_bars`).
    pub levels: Vec<f32>,
    pub error: Option<DictationError>,
    pub engine: Option<DictationEngine>,
    /// One line: a fallback, a pause, why it stopped.
    pub notice: Option<String>,
    pub language: Option<DictationLanguage>,
    pub is_paused: bool,
    pub started_at_ms: Option<i64>,
    /// The clock stops here during a pause.
    pub paused_at_ms: Option<i64>,
    /// Of the pauses before; the clock leaves them out.
    pub paused_total_ms: i64,
    /// A sound came: the microphone works.
    pub microphone_confirmed: bool,
    /// "Microphone isn't picking up anything".
    pub microphone_warning: Option<String>,
    /// Segments to transcribe.
    pub pending_segments: u32,
    /// The take in the journal.
    pub take_id: Option<String>,
    /// The whole text is ready and kept with its audio: once the draft has it, call
    /// `Dictation::remove_take`.
    pub ready_take_id: Option<String>,
    /// The final text with "[mm:ss]", for `make_issues_prompt` only.
    pub marked_text: Option<String>,
    pub latency_ms: Option<i64>,
    /// One line about the last take, without its text.
    pub diagnostics: Option<String>,
}

#[derive(Debug)]
pub(super) enum Event {
    Audio {
        pcm: Vec<u8>,
        rate: usize,
    },
    Live(Vec<DictationWord>, DictationLanguage),
    LiveDone,
    Segment(Segment),
    Pause,
    Resume,
    /// Another app, or a call, took the microphone.
    Interrupted,
    InterruptionEnded {
        resume: bool,
    },
    /// Another device or format.
    MicrophoneChanged,
    Reopened(bool),
    Resumed(bool),
    Language(DictationLanguage),
    Stop,
    Tick,
}

#[derive(Debug, PartialEq)]
pub(super) enum Effect {
    Reopen,
    PauseMicrophone,
    ResumeMicrophone,
    StopMicrophone,
    FinishLive,
    Transcribe(Chunk),
    Language(DictationLanguage),
    Done,
}

#[derive(Default)]
struct Stats {
    buffers: u64,
    max_level: f32,
    last_buffer: Option<i64>,
    last_sound: Option<i64>,
    interruptions: Vec<String>,
}

pub(super) struct Take {
    pub view: DictationView,
    settings: Settings,
    engine: DictationEngine,
    preview: Preview,
    pub writer: Option<Writer>,
    /// The system hears too.
    live: bool,
    chunker: Chunker,
    resampler: Resampler,
    watchdog: Watchdog,
    /// The user asked for the resume that is under way.
    resume_by_user: bool,
    confirmed: BTreeMap<usize, String>,
    spans: BTreeMap<usize, (f64, f64)>,
    heard: bool,
    missed: bool,
    started: i64,
    stopped: Option<i64>,
    live_done: Option<i64>,
    stats: Stats,
    number: u32,
}

impl Take {
    /// The microphone is open.
    pub fn new(
        settings: Settings,
        engine: DictationEngine,
        preview: Preview,
        writer: Option<Writer>,
        live: bool,
        number: u32,
        now: i64,
    ) -> Self {
        Take {
            view: DictationView {
                phase: DictationPhase::Recording,
                engine: Some(engine),
                levels: vec![0.0; LEVELS],
                started_at_ms: Some(now),
                take_id: writer.as_ref().map(|w| w.id.clone()),
                ..Default::default()
            },
            settings,
            engine,
            preview,
            writer,
            live,
            chunker: Chunker::default(),
            resampler: Resampler::default(),
            watchdog: Watchdog::new(now),
            resume_by_user: false,
            confirmed: BTreeMap::new(),
            spans: BTreeMap::new(),
            heard: false,
            missed: false,
            started: now,
            stopped: None,
            live_done: None,
            stats: Stats::default(),
            number,
        }
    }

    pub fn on(&mut self, event: Event, now: i64) -> Vec<Effect> {
        let recording = self.view.phase == DictationPhase::Recording;
        let mut out = vec![];
        match event {
            Event::Audio { pcm, rate } if recording => self.audio(&pcm, rate, now, &mut out),
            Event::Live(words, language) => {
                self.heard |= !words.is_empty();
                *lock(&self.preview) = words;
                if self.engine == DictationEngine::Device {
                    self.view.language = Some(language);
                }
                self.publish();
            }
            Event::LiveDone if !recording => {
                self.live_done.get_or_insert(now);
            }
            Event::Segment(s) => {
                self.missed |= s.missed;
                self.view.language = s.language.or(self.view.language);
                self.view.notice = s.notice.or(self.view.notice.take());
                self.confirmed.insert(s.index, s.text);
                self.publish();
            }
            Event::Pause if recording && !self.watchdog.paused => {
                self.watchdog.by_user = true;
                out.push(Effect::PauseMicrophone);
                self.pause("Paused", now);
            }
            Event::Interrupted if recording && !self.watchdog.paused => {
                self.pause("Paused by a call or another app", now);
            }
            Event::InterruptionEnded { resume }
                if recording && self.watchdog.paused && !self.watchdog.by_user =>
            {
                if resume {
                    self.resume_by_user = false;
                    out.push(Effect::ResumeMicrophone);
                } else {
                    self.view.notice = Some("Paused. Tap Resume".into());
                }
            }
            Event::Resume if recording && self.watchdog.paused => {
                self.resume_by_user = true;
                out.push(Effect::ResumeMicrophone);
            }
            Event::Resumed(ok) if recording && self.watchdog.paused => self.resumed(ok, now),
            Event::MicrophoneChanged if recording && !self.watchdog.paused => {
                out.push(Effect::Reopen);
            }
            Event::Reopened(true) => self.watchdog.opened(now),
            Event::Reopened(false) if recording => {
                self.lost("Microphone unavailable", now, &mut out)
            }
            Event::Language(l) => {
                self.settings.language = l;
                self.view.language = None;
                out.push(Effect::Language(l));
            }
            Event::Stop if recording => self.stop(now, &mut out),
            Event::Tick if recording => self.tick(now, &mut out),
            _ => {}
        }
        if self.view.phase == DictationPhase::Finishing && self.is_over(now) {
            out.push(Effect::Done);
        }
        self.view.pending_segments = (self.spans.len() - self.confirmed.len()) as u32;
        out
    }

    fn audio(&mut self, pcm: &[u8], rate: usize, now: i64, out: &mut Vec<Effect>) {
        self.watchdog.heard(now);
        if self.watchdog.paused {
            return;
        }
        let samples = self.resampler.read(pcm, rate);
        let level = rms(&samples);
        self.stats.buffers += 1;
        self.stats.last_buffer = Some(now);
        self.stats.max_level = self.stats.max_level.max(level);
        if level > 0.0 {
            self.stats.last_sound = Some(now);
        }
        if let Some(w) = &mut self.writer {
            // The words go on; only the copy of the sound ends here.
            if !w.append(&samples) {
                self.view.notice = Some("Couldn’t save audio to disk".into());
            }
        }
        self.view.levels.remove(0);
        self.view.levels.push((level * 12.0).min(1.0));
        self.heard |= level > 0.015;
        if self.engine != DictationEngine::Device {
            for c in self.chunker.append(&samples) {
                self.send(c, out);
            }
        }
    }

    fn send(&mut self, c: Chunk, out: &mut Vec<Effect>) {
        self.spans.insert(c.index, (c.start, c.end));
        out.push(Effect::Transcribe(c));
    }

    fn pause(&mut self, reason: &str, now: i64) {
        self.watchdog.paused = true;
        self.view.is_paused = true;
        self.view.paused_at_ms = Some(now);
        self.view.notice = Some(reason.into());
        if let Some(w) = &mut self.writer {
            w.mark_pause();
        }
    }

    fn resumed(&mut self, ok: bool, now: i64) {
        self.view.notice = Some(
            match (ok, self.resume_by_user) {
                (true, _) => "Resumed",
                (false, true) => "Tap to resume recording",
                (false, false) => "Paused. Tap Resume",
            }
            .into(),
        );
        if ok {
            self.watchdog.paused = false;
            self.watchdog.by_user = false;
            self.watchdog.opened(now);
            self.view.is_paused = false;
            let paused = self.view.paused_at_ms.take().map_or(0, |at| now - at);
            self.view.paused_total_ms += paused;
            // The silence of the pause is not one of the microphone.
            self.stats.last_sound = self.stats.last_sound.map(|_| now);
        }
    }

    fn lost(&mut self, reason: &str, now: i64, out: &mut Vec<Effect>) {
        let at = now - self.started;
        self.stats.interruptions.push(format!("{reason}@{at}ms"));
        self.view.notice = Some(reason.into());
        self.stop(now, out);
    }

    /// Every 250 ms: a microphone that hears nothing is told at once, never at the end.
    fn tick(&mut self, now: i64, out: &mut Vec<Effect>) {
        if let Some(at) = self.view.paused_at_ms {
            self.view.microphone_warning = None;
            if now - at >= MAX_PAUSE_MS {
                let minutes = MAX_PAUSE_MS / 60_000;
                self.view.notice = Some(format!("Paused for {minutes} minutes, dictation saved"));
                self.stop(now, out);
            }
            return;
        }
        match self.watchdog.look(now) {
            Look::Fine => {}
            Look::OpenAgain => out.push(Effect::Reopen),
            Look::Lost => return self.lost("Microphone stopped sending audio", now, out),
        }
        let sound = self.stats.last_sound;
        self.view.microphone_confirmed |= sound.is_some();
        let limit = if sound.is_some() {
            SILENT_MS
        } else {
            FIRST_SOUND_MS
        };
        let silent = now - sound.unwrap_or(self.started) > limit;
        self.view.microphone_warning = silent.then(|| {
            if self.stats.buffers == 0 {
                "Microphone isn’t sending audio".into()
            } else {
                "Microphone isn’t picking up anything".into()
            }
        });
    }

    fn stop(&mut self, now: i64, out: &mut Vec<Effect>) {
        self.view.phase = DictationPhase::Finishing;
        self.stopped = Some(now);
        self.view.is_paused = false;
        self.view.paused_at_ms = None;
        self.view.microphone_warning = None;
        out.push(Effect::StopMicrophone);
        // The whole audio is on disk before a transcription that may be slow.
        if let Some(w) = &mut self.writer {
            w.close(DictationTakeState::Stopped);
        }
        if self.engine != DictationEngine::Device
            && let Some(last) = self.chunker.flush()
        {
            self.send(last, out);
        }
        if self.live {
            out.push(Effect::FinishLive);
        } else {
            self.live_done = Some(now);
        }
    }

    fn is_over(&mut self, now: i64) -> bool {
        let stopped = self.stopped.unwrap_or(now);
        if self.live_done.is_none() {
            if now - stopped < LIVE_MS {
                return false;
            }
            self.live_done = Some(now);
        }
        let waited = now - self.live_done.unwrap_or(now);
        let late = self.confirmed.len() < self.spans.len();
        if late && waited < SEGMENTS_MS {
            return false;
        }
        if late {
            self.view.notice = Some("Transcription took too long, kept the live text".into());
        }
        self.finish_up(late, now);
        true
    }

    /// The confirmed segments from the first one, and where they end.
    fn confirmed_run(&self) -> (Vec<&String>, f64) {
        let run: Vec<_> = (0..).map_while(|i| self.confirmed.get(&i)).collect();
        let last = run.len().checked_sub(1);
        let until = last.and_then(|i| self.spans.get(&i)).map_or(0.0, |s| s.1);
        (run, until)
    }

    /// The segments, then what is heard live and not transcribed yet.
    fn live_text(&self) -> String {
        let preview = lock(&self.preview);
        if self.engine == DictationEngine::Device {
            return join(preview.iter().map(|w| &w.text));
        }
        let (run, until) = self.confirmed_run();
        let rest = words(&preview, until, f64::INFINITY);
        join(run.into_iter().chain([&rest]))
    }

    fn publish(&mut self) {
        if self.view.phase != DictationPhase::Idle {
            self.view.text = self.live_text();
        }
    }

    fn finish_up(&mut self, late: bool, now: i64) {
        let device = self.engine == DictationEngine::Device;
        let language = self.view.language.unwrap_or(self.settings.language);
        let clean = finish(&self.settings, language);
        let preview = lock(&self.preview).clone();
        let heard_live = || clean.text(&join(preview.iter().map(|w| &w.text)));
        let mut text = match (device, late) {
            (true, _) => heard_live(),
            (false, true) => self.live_text(),
            (false, false) => join(self.confirmed.values()),
        };
        // No engine gave a text, but words were heard live: keep what the user saw. The audio stays
        // for a better try.
        let from_live = text.is_empty() && !preview.is_empty();
        if from_live {
            text = heard_live();
        }
        self.view.latency_ms = self.stopped.map(|at| now - at);
        self.view.marked_text = (!text.is_empty()).then(|| {
            if device || late || from_live {
                annotate(&windows(&preview, |t| clean.text(t)))
            } else {
                let piece = |(i, text): (&usize, &String)| {
                    let (start, end) = self.spans.get(i).copied().unwrap_or_default();
                    DictationWord {
                        text: text.clone(),
                        start,
                        end,
                    }
                };
                annotate(&self.confirmed.iter().map(piece).collect::<Vec<_>>())
            }
        });
        if text.is_empty() {
            self.view.error = Some(if self.heard && !device {
                DictationError::TranscriptionFailed
            } else {
                DictationError::NoSpeech
            });
        }
        if let Some(w) = self.writer.take() {
            let error = self.view.error.map_or("partial", DictationError::wire);
            if text.is_empty() {
                w.journal.mark_failed(&w.id, error, None);
            } else if self.missed || from_live || late {
                w.journal.mark_failed(&w.id, "partial", Some(&text));
            } else {
                w.journal.mark_transcribed(&w.id, &text);
                self.view.ready_take_id = Some(w.id.clone());
            }
        }
        self.view.diagnostics = Some(self.diagnostics(preview.len(), &text));
        self.view.text = text;
        self.view.phase = DictationPhase::Idle;
    }

    fn diagnostics(&self, words: usize, text: &str) -> String {
        let s = &self.stats;
        let interruptions = match &s.interruptions[..] {
            [] => "none".into(),
            all => all.join(","),
        };
        format!(
            "dictation take={} engine={} buffers={} lastBufferMs={} interruptions={interruptions} maxLevel={:.4} heard={} words={words} chars={} latencyMs={} error={}",
            self.number,
            self.engine.wire(),
            s.buffers,
            s.last_buffer.map_or(-1, |at| at - self.started),
            s.max_level,
            self.heard,
            text.chars().count(),
            self.view.latency_ms.unwrap_or(-1),
            self.view.error.map_or("none", DictationError::wire),
        )
    }

    /// The user throws it away, audio included.
    pub fn cancel(mut self) {
        if let Some(mut w) = self.writer.take() {
            w.close(DictationTakeState::Stopped);
            w.journal.remove(&w.id);
        }
    }
}
