//! A microphone that is never silent without the user knowing (`DictationRecorder.swift`,
//! `AudioSessionArbiter.swift`): it is opened again when the sound stops, and the pauses follow
//! the calls and the button.

use std::sync::atomic::{AtomicUsize, Ordering};

/// Without a buffer for this long, the microphone is opened again.
const STALL_MS: i64 = 1_200;
const MAX_RESTARTS: u32 = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Look {
    Fine,
    OpenAgain,
    /// It was opened again too many times for nothing.
    Lost,
}

#[derive(Debug, Default)]
pub(super) struct Watchdog {
    last_audio: i64,
    /// Without a buffer since.
    stalled: u32,
    pub paused: bool,
    /// Paused with the button: the end of a call does not start it again.
    pub by_user: bool,
}

impl Watchdog {
    pub fn new(now: i64) -> Self {
        Watchdog {
            last_audio: now,
            ..Default::default()
        }
    }

    pub fn heard(&mut self, now: i64) {
        self.last_audio = now;
        self.stalled = 0;
    }

    /// It was just opened again.
    pub fn opened(&mut self, now: i64) {
        self.last_audio = now;
    }

    pub fn look(&mut self, now: i64) -> Look {
        if self.paused || now - self.last_audio <= STALL_MS {
            return Look::Fine;
        }
        self.last_audio = now;
        self.stalled += 1;
        if self.stalled > MAX_RESTARTS {
            Look::Lost
        } else {
            Look::OpenAgain
        }
    }
}

/// What else uses the sound of the device.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum AudioUse {
    PictureInPicture,
    ReadAloud,
    AudioRecorder,
    BackgroundPlayback,
}

/// The dictation wins: from the opening of the microphone until its text is final, the others
/// wait. One for the app, given to `Dictation` and `ReadAloud`.
#[derive(Debug, Default, uniffi::Object)]
pub struct AudioArbiter {
    dictations: AtomicUsize,
}

#[uniffi::export]
impl AudioArbiter {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    /// The reason to show; `None`: go on.
    pub fn refusal(&self, used_for: AudioUse) -> Option<String> {
        let reason = match used_for {
            AudioUse::PictureInPicture => "Picture in picture waits until the dictation ends.",
            AudioUse::ReadAloud => "Read aloud waits until the dictation ends.",
            AudioUse::AudioRecorder => "Finish the dictation before recording audio.",
            AudioUse::BackgroundPlayback => "This applies after the dictation ends.",
        };
        (self.dictations.load(Ordering::SeqCst) > 0).then(|| reason.into())
    }
}

/// Held by a dictation, given back when it is dropped.
#[derive(Debug)]
pub(super) struct Lease(std::sync::Arc<AudioArbiter>);

impl Lease {
    pub fn take(a: &std::sync::Arc<AudioArbiter>) -> Self {
        a.dictations.fetch_add(1, Ordering::SeqCst);
        Lease(std::sync::Arc::clone(a))
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        self.0.dictations.fetch_sub(1, Ordering::SeqCst);
    }
}
