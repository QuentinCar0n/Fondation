//! Read aloud (`VoiceController`, `ReadAloudBar.swift`): one message at a time, with the voice of
//! the system or the one of OpenAI.

use std::sync::{Arc, Mutex};

use serde_json::json;
use tokio::task::AbortHandle;

use super::cloud::{refusal, send, synthesis};
use super::microphone::{AudioArbiter, AudioUse};
use crate::client::{FondationClient, lock};
use crate::logic::state::DeviceState;

const KEY: &str = "readAloud.openai.apiKey";

/// The part of the app. No call may wait for the core.
#[uniffi::export(with_foreign)]
pub trait ReadAloudApp: Send + Sync {
    /// Reads with the system. `voice`: its id, empty for the usual one; `speed`: a factor of the
    /// usual rate, to hold within what the system takes. Then `ReadAloud::started` at the first
    /// word and `ReadAloud::finished`, both with `id`.
    fn speak(&self, id: u64, text: String, voice: String, speed: f64);
    /// Plays an MP3 made at the speed asked, then `ReadAloud::finished`.
    fn play(&self, id: u64, mp3: Vec<u8>);
    /// Of the MP3 that plays.
    fn set_rate(&self, rate: f64);
    /// At the end of the word.
    fn pause(&self);
    fn resume(&self);
    fn stop(&self);
    fn on_change(&self);
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ReadAloudView {
    /// The message being read, as given; none hides the bar.
    pub text: Option<String>,
    pub is_paused: bool,
    /// No word yet.
    pub is_preparing: bool,
    pub speed: f64,
    /// Changes at each "Jump to current": scroll to the message.
    pub jumps: u32,
    /// To show once.
    pub error: Option<String>,
}

/// The button of a message.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReadAloudButton {
    /// "Read aloud", "Stop reading", "Resume reading", "Cancel speech generation".
    pub label: String,
    pub is_reading: bool,
    pub is_paused: bool,
}

struct State {
    view: ReadAloudView,
    /// What is really said: without the code.
    spoken: String,
    /// Every reading has its own: the end of the one before is not the end of this one.
    id: u64,
    /// An MP3 plays.
    hosted: bool,
    making: Option<AbortHandle>,
}

struct Reader {
    client: Arc<FondationClient>,
    state: Arc<DeviceState>,
    app: Arc<dyn ReadAloudApp>,
    arbiter: Arc<AudioArbiter>,
    now: Mutex<State>,
}

impl Reader {
    fn change<T>(&self, f: impl FnOnce(&mut State) -> T) -> T {
        let out = f(&mut lock(&self.now));
        self.app.on_change();
        out
    }

    fn end(s: &mut State) {
        s.id += 1;
        s.hosted = false;
        if let Some(m) = s.making.take() {
            m.abort();
        }
        s.view.text = None;
        s.view.is_paused = false;
        s.view.is_preparing = false;
    }

    fn stop(&self) {
        self.change(Self::end);
        self.app.stop();
    }

    fn start(self: &Arc<Self>, text: String, spoken: String) {
        self.app.stop();
        let (id, speed) = self.change(|s| {
            Self::end(s);
            s.view.text = Some(text);
            s.view.is_preparing = true;
            s.view.error = None;
            s.spoken = spoken.clone();
            (s.id, s.view.speed)
        });
        let pref = |key| self.state.pref_str(key).unwrap_or_default();
        if pref("pref.voice.readAloud") != "openai" {
            let voice = pref("pref.readAloud.voice");
            return self.app.speak(id, spoken, voice, speed);
        }
        let model = pref("pref.readAloud.hostedModel");
        let voice = pref("pref.readAloud.hostedVoice");
        let Some(rt) = self.client.runtime.as_ref() else {
            return;
        };
        let me = Arc::clone(self);
        let task = rt.spawn(async move {
            let key = me.client.platform.secure_store.get(KEY.into());
            let made = match key.filter(|k| !k.is_empty()) {
                None => Err(
                    "This environment has no OpenAI API key. Add one with the key button.".into(),
                ),
                Some(key) => match send(synthesis(&spoken, &key, &model, &voice, speed)).await {
                    (200..300, mp3) => Ok(mp3),
                    (status, body) => Err(refusal(status, &body)),
                },
            };
            me.made(id, made);
        });
        let making = task.abort_handle();
        let mut s = lock(&self.now);
        if s.id == id {
            s.making = Some(making);
        }
    }

    fn made(&self, id: u64, made: Result<Vec<u8>, String>) {
        let play = self.change(|s| {
            if s.id != id {
                return None;
            }
            s.making = None;
            match made {
                Ok(mp3) => {
                    s.hosted = true;
                    s.view.is_preparing = false;
                    Some(mp3)
                }
                Err(e) => {
                    Self::end(s);
                    s.view.error = Some(e);
                    None
                }
            }
        });
        if let Some(mp3) = play {
            self.app.play(id, mp3);
        }
    }
}

/// One for the app.
#[derive(uniffi::Object)]
pub struct ReadAloud {
    reader: Arc<Reader>,
}

#[uniffi::export]
impl ReadAloud {
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        state: Arc<DeviceState>,
        app: Arc<dyn ReadAloudApp>,
        arbiter: Arc<AudioArbiter>,
    ) -> Self {
        let speed = state.pref_f64("pref.readAloud.speed").unwrap_or(1.0);
        ReadAloud {
            reader: Arc::new(Reader {
                client,
                state,
                app,
                arbiter,
                now: Mutex::new(State {
                    view: ReadAloudView {
                        text: None,
                        is_paused: false,
                        is_preparing: false,
                        speed,
                        jumps: 0,
                        error: None,
                    },
                    spoken: String::new(),
                    id: 0,
                    hosted: false,
                    making: None,
                }),
            }),
        }
    }

    pub fn view(&self) -> ReadAloudView {
        lock(&self.reader.now).view.clone()
    }

    pub fn button(&self, text: String) -> ReadAloudButton {
        let v = self.view();
        let mine = v.text.as_ref() == Some(&text);
        ReadAloudButton {
            label: match () {
                () if !mine => "Read aloud",
                () if v.is_preparing => "Cancel speech generation",
                () if v.is_paused => "Resume reading",
                () => "Stop reading",
            }
            .into(),
            is_reading: mine,
            is_paused: mine && v.is_paused,
        }
    }

    /// A tap on the button of a message: reads it, resumes it, or stops it. `text`: the message,
    /// which tells it from the others; `spoken`: what to say (`spoken_reply` with
    /// `pref.readAloud.skipCode`). `false`: nothing to say: "Could not read aloud", "There is
    /// nothing to read in this reply."
    pub fn tap(&self, text: String, spoken: Option<String>) -> bool {
        let v = self.view();
        if v.text.as_ref() == Some(&text) {
            if v.is_paused {
                self.resume();
            } else {
                self.reader.stop();
            }
            return true;
        }
        let Some(spoken) = spoken.filter(|s| !s.trim().is_empty()) else {
            return false;
        };
        // The voice would be in the recording.
        match self.reader.arbiter.refusal(AudioUse::ReadAloud) {
            Some(reason) => self.reader.change(|s| s.view.error = Some(reason)),
            None => self.reader.start(text, spoken),
        }
        true
    }

    pub fn started(&self, id: u64) {
        self.reader.change(|s| {
            if s.id == id {
                s.view.is_preparing = false;
            }
        });
    }

    pub fn finished(&self, id: u64) {
        self.reader.change(|s| {
            if s.id == id {
                Reader::end(s);
            }
        });
    }

    pub fn pause(&self) {
        let paused = self.reader.change(|s| {
            let can = s.view.text.is_some() && !s.view.is_paused && s.making.is_none();
            s.view.is_paused |= can;
            can
        });
        if paused {
            self.reader.app.pause();
        }
    }

    pub fn resume(&self) {
        if self
            .reader
            .change(|s| std::mem::replace(&mut s.view.is_paused, false))
        {
            self.reader.app.resume();
        }
    }

    pub fn stop(&self) {
        self.reader.stop();
    }

    /// An MP3 goes on at the new speed; the system reads the message again.
    pub fn set_speed(&self, speed: f64) {
        let r = &self.reader;
        if let Err(e) = r.state.set_pref("pref.readAloud.speed", json!(speed)) {
            tracing::warn!("read aloud speed not kept: {e}");
        }
        let (hosted, reading) = r.change(|s| {
            s.view.speed = speed;
            let text = s.view.text.clone();
            (s.hosted, text.map(|t| (t, s.spoken.clone())))
        });
        match reading {
            Some(_) if hosted => r.app.set_rate(speed),
            Some((text, spoken)) => r.start(text, spoken),
            None => {}
        }
    }

    pub fn jump_to_current(&self) {
        self.reader.change(|s| s.view.jumps += 1);
    }

    pub fn dismiss_error(&self) {
        self.reader.change(|s| s.view.error = None);
    }

    /// The OpenAI key of this device, in the secure store. Empty: removed.
    pub fn set_key(&self, key: String) {
        let store = &self.reader.client.platform.secure_store;
        if key.is_empty() {
            store.remove(KEY.into());
        } else {
            store.set(KEY.into(), key);
        }
    }

    pub fn has_key(&self) -> bool {
        let store = &self.reader.client.platform.secure_store;
        store.get(KEY.into()).is_some_and(|k| !k.is_empty())
    }
}
