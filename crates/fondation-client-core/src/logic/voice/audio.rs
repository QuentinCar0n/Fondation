//! Mono audio at 16 kHz (`AudioChunker.swift`): segments cut on silences, WAV, resampling.

pub(super) const RATE: usize = 16_000;
/// 30 ms.
const FRAME: usize = RATE * 30 / 1000;
/// Whisper makes text up on silence: under 0.25 s of speech a segment is silent.
const MIN_SPEECH_FRAMES: usize = RATE / 4 / FRAME;

pub(super) fn rms(s: &[f32]) -> f32 {
    if s.is_empty() {
        return 0.0;
    }
    (s.iter().map(|v| v * v).sum::<f32>() / s.len() as f32).sqrt()
}

/// A part of a dictation; `start` and `end` in seconds.
#[derive(Debug, Clone, PartialEq)]
pub(super) struct Chunk {
    pub index: usize,
    pub start: f64,
    pub end: f64,
    pub samples: Vec<f32>,
    pub has_speech: bool,
}

/// Closes a segment on a silence after `min_seconds`, or at the quietest point before
/// `max_seconds`: under the 30 s window of Whisper and the 25 MB of the providers, and the text
/// comes while one speaks.
pub(super) struct Chunker {
    min_seconds: f64,
    max_seconds: f64,
    silence_seconds: f64,
    silence_rms: f32,
    pending: Vec<f32>,
    /// Samples before `pending`.
    before: usize,
    next: usize,
    silent_frames: usize,
    speech_frames: usize,
    /// Samples of `pending` already looked at.
    scanned: usize,
}

impl Default for Chunker {
    fn default() -> Self {
        Self::new(6.0, 24.0)
    }
}

fn seconds(samples: usize) -> f64 {
    samples as f64 / RATE as f64
}

impl Chunker {
    pub fn new(min_seconds: f64, max_seconds: f64) -> Self {
        Chunker {
            min_seconds,
            max_seconds,
            silence_seconds: 0.6,
            silence_rms: 0.012,
            pending: vec![],
            before: 0,
            next: 0,
            silent_frames: 0,
            speech_frames: 0,
            scanned: 0,
        }
    }

    fn count(&mut self, frame: std::ops::Range<usize>) {
        if rms(&self.pending[frame]) < self.silence_rms {
            self.silent_frames += 1;
        } else {
            self.silent_frames = 0;
            self.speech_frames += 1;
        }
    }

    /// The segments that closed.
    pub fn append(&mut self, samples: &[f32]) -> Vec<Chunk> {
        self.pending.extend_from_slice(samples);
        let mut out = vec![];
        while self.scanned + FRAME <= self.pending.len() {
            self.count(self.scanned..self.scanned + FRAME);
            self.scanned += FRAME;
            let silent = self.silent_frames * FRAME;
            let length = seconds(self.scanned);
            if length >= self.min_seconds && seconds(silent) >= self.silence_seconds {
                // In the middle of the silence: the next word stays whole.
                out.push(self.close(self.scanned - silent / 2));
            } else if length >= self.max_seconds {
                out.push(self.close(self.quietest()));
            }
        }
        out
    }

    /// The last segment.
    pub fn flush(&mut self) -> Option<Chunk> {
        if self.pending.is_empty() {
            return None;
        }
        while self.scanned < self.pending.len() {
            let end = (self.scanned + FRAME).min(self.pending.len());
            self.count(self.scanned..end);
            self.scanned = end;
        }
        Some(self.close(self.pending.len()))
    }

    /// Middle of the quietest frame of the last 3 seconds.
    fn quietest(&self) -> usize {
        let frames = (self.scanned / FRAME).min(3 * RATE / FRAME);
        let mut best = (f32::MAX, self.scanned);
        for i in 0..frames {
            let end = self.scanned - i * FRAME;
            let level = rms(&self.pending[end - FRAME..end]);
            if level < best.0 {
                best = (level, end - FRAME / 2);
            }
        }
        best.1
    }

    fn close(&mut self, cut: usize) -> Chunk {
        let cut = cut.min(self.pending.len());
        let rest = self.pending.split_off(cut);
        let samples = std::mem::replace(&mut self.pending, rest);
        let chunk = Chunk {
            index: self.next,
            start: seconds(self.before),
            end: seconds(self.before + cut),
            samples,
            has_speech: self.speech_frames >= MIN_SPEECH_FRAMES.max(1),
        };
        self.next += 1;
        self.before += cut;
        self.scanned = self.scanned.saturating_sub(cut);
        (self.speech_frames, self.silent_frames) = (0, 0);
        for i in 0..self.scanned / FRAME {
            self.count(i * FRAME..(i + 1) * FRAME);
        }
        chunk
    }
}

pub(super) fn to_i16(s: f32) -> i16 {
    let s = if s.is_finite() { s } else { 0.0 };
    (s.clamp(-1.0, 1.0) * 32767.0).round() as i16
}

/// PCM 16 bits mono: what Whisper and every provider read.
pub(super) fn wav(samples: &[f32]) -> Vec<u8> {
    let size = samples.len() as u32 * 2;
    let mut out = Vec::with_capacity(44 + samples.len() * 2);
    out.extend(b"RIFF");
    out.extend((36 + size).to_le_bytes());
    out.extend(b"WAVEfmt ");
    out.extend(16_u32.to_le_bytes());
    out.extend(1_u16.to_le_bytes());
    out.extend(1_u16.to_le_bytes());
    out.extend((RATE as u32).to_le_bytes());
    out.extend((RATE as u32 * 2).to_le_bytes());
    out.extend(2_u16.to_le_bytes());
    out.extend(16_u16.to_le_bytes());
    out.extend(b"data");
    out.extend(size.to_le_bytes());
    for s in samples {
        out.extend(to_i16(*s).to_le_bytes());
    }
    out
}

/// Samples of the microphone at any rate, to 16 kHz. Linear: enough for speech. Keeps its place
/// from one buffer to the next.
#[derive(Default)]
pub(super) struct Resampler {
    rate: usize,
    /// Last sample of the buffer before.
    last: Option<f32>,
    /// Place of the next output sample, in input samples from `last`.
    at: f64,
}

impl Resampler {
    /// `pcm`: 16 bits little endian, mono. An odd last byte is dropped.
    pub fn read(&mut self, pcm: &[u8], rate: usize) -> Vec<f32> {
        let input = pcm
            .as_chunks()
            .0
            .iter()
            .map(|b| f32::from(i16::from_le_bytes(*b)) / 32768.0);
        if rate == RATE || rate == 0 {
            return input.collect();
        }
        if rate != self.rate {
            // Another device.
            *self = Resampler {
                rate,
                ..Default::default()
            };
        }
        let mut all: Vec<f32> = self.last.into_iter().collect();
        all.extend(input);
        let step = rate as f64 / RATE as f64;
        let mut out = vec![];
        while (self.at as usize) + 1 < all.len() {
            let i = self.at as usize;
            let t = self.at.fract() as f32;
            out.push(all[i] + (all[i + 1] - all[i]) * t);
            self.at += step;
        }
        if let Some(last) = all.last() {
            self.at -= (all.len() - 1) as f64;
            self.last = Some(*last);
        }
        out
    }
}
