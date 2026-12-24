//! The dictation of an app (`DictationSession`, `DictationRecovery`): the engines, the thread of
//! the take, and what the app is asked.

use std::collections::HashMap;
use std::path::Path;
use std::pin::Pin;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::json;
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;

use super::engine::{Reach, machine_voice};
use super::journal::{
    DictationRecoveryPlan, DictationTake, DictationTakeState, Journal, Manifest, Writer,
};
use super::microphone::{AudioArbiter, Lease};
use super::segments::{DictationRecoveryFailure, Recognized, Recognizer, Segments, recover};
use super::settings::{DictationEngine, DictationLanguage, Settings, SpeechProvider, engine_order};
use super::take::{DictationError, DictationPhase, DictationView, Effect, Event, Take};
use super::text::DictationWord;
use crate::client::{FondationClient, lock};
use crate::logic::calls::DaemonCalls;
use crate::logic::drivers::{Attached, job};
use crate::logic::state::DeviceState;

const TICK: Duration = Duration::from_millis(250);
const RECOGNIZE: Duration = Duration::from_secs(60);

/// What opened with the microphone.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Record)]
pub struct DictationStart {
    pub microphone: bool,
    /// The system recognizes the speech live: `Dictation::live_words`.
    pub live: bool,
}

/// The part of the app, called on threads of the core. No call may wait for the core.
#[uniffi::export(with_foreign)]
pub trait DictationApp: Send + Sync {
    /// Opens the microphone, mono, and gives its sound to `Dictation::audio`, at once.
    /// `live`: also starts the recognition of the system, in this language with these words.
    fn open_microphone(
        &self,
        live: bool,
        locale: DictationLanguage,
        vocabulary: Vec<String>,
    ) -> DictationStart;
    /// Another try with the device of now, the live recognition goes on. `false`: it cannot.
    fn reopen_microphone(&self) -> bool;
    fn pause_microphone(&self);
    fn resume_microphone(&self) -> bool;
    /// Keeps the app awake: the last segments are transcribed.
    fn close_microphone(&self);
    /// The text is final: the sound goes back to the other apps.
    fn release(&self);
    /// Ends the live recognition: last `live_words`, then `live_finished`.
    fn finish_live(&self);
    /// Recognizes this WAV on the device, then calls `Dictation::recognized` with the same id.
    fn recognize(
        &self,
        id: u64,
        wav: Vec<u8>,
        language: DictationLanguage,
        vocabulary: Vec<String>,
    );
    /// Read `Dictation::view`.
    fn on_change(&self);
}

/// The draft that gets the text.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct DictationOrigin {
    /// A thread, or `draft:<project>`.
    pub key: Option<String>,
    pub label: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum DictationRecovery {
    Text { text: String },
    Failed { reason: DictationRecoveryFailure },
}

struct Device {
    app: Arc<dyn DictationApp>,
    next: AtomicU64,
    waiting: Mutex<HashMap<u64, oneshot::Sender<Recognized>>>,
    /// The user allows the recognition of the system.
    allowed: std::sync::atomic::AtomicBool,
}

impl Recognizer for Device {
    fn recognize(
        &self,
        wav: Vec<u8>,
        language: DictationLanguage,
        vocabulary: Vec<String>,
    ) -> Pin<Box<dyn Future<Output = Recognized> + Send + '_>> {
        Box::pin(async move {
            if !self.allowed.load(Ordering::SeqCst) {
                return None;
            }
            let id = self.next.fetch_add(1, Ordering::SeqCst);
            let (tx, rx) = oneshot::channel();
            lock(&self.waiting).insert(id, tx);
            self.app.recognize(id, wav, language, vocabulary);
            let text = tokio::time::timeout(RECOGNIZE, rx).await;
            lock(&self.waiting).remove(&id);
            text.ok()?.ok()?
        })
    }
}

type Slot = Arc<Mutex<Option<Take>>>;

enum Job {
    Chunk(super::audio::Chunk),
    Language(DictationLanguage),
}

struct Running {
    number: u32,
    events: mpsc::UnboundedSender<Event>,
    task: JoinHandle<()>,
    take: Slot,
}

struct Inner {
    client: Arc<FondationClient>,
    state: Arc<DeviceState>,
    app: Arc<dyn DictationApp>,
    arbiter: Arc<AudioArbiter>,
    device: Arc<Device>,
    journal: Journal,
    /// The app runs on the machine.
    is_machine: bool,
    view: Mutex<DictationView>,
    running: Mutex<Option<Running>>,
    takes: AtomicU32,
}

#[cfg(test)]
#[tokio::test(start_paused = true)]
async fn the_clock_of_a_take_only_goes_on() {
    let clock = TakeClock {
        started_ms: 1_000,
        started: tokio::time::Instant::now(),
    };
    tokio::time::advance(std::time::Duration::from_secs(5)).await;
    assert_eq!(clock.now_ms(), 6_000);
}

/// The time of one take: the clock of the device at its start, then the time that passed. A
/// clock set again meanwhile neither holds the end of a dictation nor cuts a pause.
struct TakeClock {
    started_ms: i64,
    started: tokio::time::Instant,
}

impl TakeClock {
    fn start() -> Self {
        TakeClock {
            started_ms: chrono::Utc::now().timestamp_millis(),
            started: tokio::time::Instant::now(),
        }
    }

    fn now_ms(&self) -> i64 {
        self.started_ms + self.started.elapsed().as_millis() as i64
    }
}

fn secret(provider: SpeechProvider) -> String {
    format!("com.ultra.fondation.speech.{}", provider.wire())
}

impl Inner {
    fn show(&self, view: DictationView) {
        let changed = {
            let mut old = lock(&self.view);
            let changed = *old != view;
            *old = view;
            changed
        };
        if changed {
            self.app.on_change();
        }
    }

    async fn reach(&self, settings: &Settings, device: bool, timeout_ms: u64) -> Reach {
        let machine = if settings.engine != DictationEngine::Device || self.is_machine {
            machine_voice(&Attached::new(&self.client), timeout_ms).await
        } else {
            None
        };
        Reach {
            client: Arc::clone(&self.client),
            transport: self.client.attached().ok(),
            machine,
            key: self
                .client
                .platform
                .secure_store
                .get(secret(settings.provider))
                .filter(|k| !k.is_empty()),
            device,
        }
    }

    /// The take is over, unless it was cancelled and another one may run.
    fn end(&self, number: u32) -> bool {
        let mut running = lock(&self.running);
        let mine = running.as_ref().is_some_and(|r| r.number == number);
        if mine {
            running.take();
        }
        mine
    }

    fn fail(&self, number: u32, error: DictationError, writer: Option<Writer>) {
        if let Some(mut w) = writer {
            w.close(DictationTakeState::Failed);
            if w.samples == 0 {
                w.journal.remove(&w.id);
            } else {
                w.journal
                    .update(&w.id, |m| m.last_error = Some(error.wire().into()));
            }
        }
        if self.end(number) {
            self.show_error(error);
        }
    }

    fn show_error(&self, error: DictationError) {
        self.show(DictationView {
            error: Some(error),
            ..Default::default()
        });
    }

    /// The whole take. The events that come before the microphone is ready wait in the channel:
    /// a microphone lost meanwhile is never a silent dictation.
    async fn run(
        self: Arc<Self>,
        number: u32,
        speech_allowed: bool,
        origin: DictationOrigin,
        events: mpsc::UnboundedSender<Event>,
        mut inbox: mpsc::UnboundedReceiver<Event>,
        slot: Slot,
    ) {
        let settings = Settings::load(&self.state);
        self.device.allowed.store(speech_allowed, Ordering::SeqCst);
        let reach = self.reach(&settings, speech_allowed, 1_500).await;
        let mut order = engine_order(settings.engine, reach.available(&settings));
        if self.is_machine {
            order.retain(|e| *e != DictationEngine::Machine);
        }
        let Some(&engine) = order.first() else {
            return self.fail(number, DictationError::Unavailable, None);
        };
        self.warm_up(&order, engine, &settings);
        let mut notice = None;
        if engine != settings.engine {
            let (chosen, used) = (settings.engine.label(), engine.label());
            notice = Some(format!("{chosen} unavailable, using {used}"));
        }
        // Before the microphone: the first buffer is written.
        let writer = Writer::open(
            self.journal.clone(),
            origin.key,
            origin.label,
            settings.language,
        );
        if writer.is_none() {
            notice = Some("Couldn’t save audio to disk".into());
        }

        let lease = Lease::take(&self.arbiter);
        let opened = self.app.open_microphone(
            speech_allowed,
            settings.language,
            settings.vocabulary.clone(),
        );
        let deaf = engine == DictationEngine::Device && !opened.live;
        if !opened.microphone || deaf {
            self.app.close_microphone();
            self.app.release();
            drop(lease);
            let error = if opened.microphone {
                DictationError::Unavailable
            } else {
                DictationError::StartFailed
            };
            return self.fail(number, error, writer);
        }
        let preview = Arc::default();
        let segments = Segments::new(
            settings.clone(),
            reach.engines(&order, &settings),
            engine,
            Arc::clone(&preview),
            Arc::clone(&self.device) as _,
        );
        let (jobs, work) = mpsc::unbounded_channel();
        // Dropped, so ended, with this future.
        let _worker = AbortOnDrop(tokio::spawn(transcribe(segments, work, events)));
        let clock = TakeClock::start();
        let mut take = Take::new(
            settings,
            engine,
            preview,
            writer,
            opened.live,
            number,
            clock.now_ms(),
        );
        take.view.notice = notice;
        let view = take.view.clone();
        {
            // `cancel` takes `running` first: either it comes later and finds the take, or it came
            // while the microphone was opening.
            let running = lock(&self.running);
            if running.as_ref().is_some_and(|r| r.number == number) {
                *lock(&slot) = Some(take);
            } else {
                drop(running);
                take.cancel();
                self.app.close_microphone();
                self.app.release();
                return;
            }
        }
        self.show(view);

        let mut ticks = tokio::time::interval(TICK);
        loop {
            let event = tokio::select! {
                e = inbox.recv() => match e {
                    Some(e) => e,
                    None => return,
                },
                _ = ticks.tick() => Event::Tick,
            };
            let mut events = vec![event];
            while let Some(event) = events.pop() {
                let step = lock(&slot).as_mut().map(|t| {
                    let effects = t.on(event, clock.now_ms());
                    (effects, t.view.clone())
                });
                // Cancelled.
                let Some((effects, view)) = step else {
                    return;
                };
                let done = effects.contains(&Effect::Done);
                if done {
                    self.remember(&view, engine);
                    self.app.release();
                    if self.end(number) {
                        self.show(view);
                    }
                    return;
                }
                self.show(view);
                for e in effects {
                    match e {
                        Effect::Reopen => {
                            events.push(Event::Reopened(self.app.reopen_microphone()))
                        }
                        Effect::PauseMicrophone => self.app.pause_microphone(),
                        Effect::ResumeMicrophone => {
                            events.push(Event::Resumed(self.app.resume_microphone()));
                        }
                        Effect::StopMicrophone => self.app.close_microphone(),
                        Effect::FinishLive => self.app.finish_live(),
                        Effect::Transcribe(c) => drop(jobs.send(Job::Chunk(c))),
                        Effect::Language(l) => drop(jobs.send(Job::Language(l))),
                        Effect::Done => {}
                    }
                }
            }
        }
    }

    /// The model of the machine loads while one speaks.
    fn warm_up(&self, order: &[DictationEngine], engine: DictationEngine, s: &Settings) {
        let whisper = engine == DictationEngine::Machine && s.machine_engine == "whisper";
        if whisper || order.contains(&DictationEngine::Local) {
            let c = Attached::new(&self.client);
            tokio::spawn(async move {
                c.call("POST", "/api/voice/prepare".into(), None, 3_000)
                    .await;
            });
        }
    }

    fn remember(&self, view: &DictationView, engine: DictationEngine) {
        let mut all = vec![("dictation.lastEngine", json!(engine.wire()))];
        if let Some(l) = view.language {
            all.push(("dictation.lastDetected", json!(l.wire())));
        }
        if let Some(ms) = view.latency_ms {
            all.push(("dictation.lastLatencyMs", json!(ms)));
        }
        for (key, value) in all {
            if let Err(e) = self.state.set_pref(key, value) {
                tracing::warn!("{key} not kept: {e}");
            }
        }
        if let Some(line) = &view.diagnostics
            && self.state.pref_bool("dictation.diagnostics") == Some(true)
        {
            tracing::info!("{line}");
        }
    }
}

struct AbortOnDrop(JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// One segment after the other: each has the text before it.
async fn transcribe(
    mut segments: Segments,
    mut work: mpsc::UnboundedReceiver<Job>,
    events: mpsc::UnboundedSender<Event>,
) {
    while let Some(job) = work.recv().await {
        match job {
            Job::Language(l) => segments.set_language(l),
            Job::Chunk(c) => {
                let s = segments.transcribe(c).await;
                if events.send(Event::Segment(s)).is_err() {
                    return;
                }
            }
        }
    }
}

/// One for the app.
#[derive(uniffi::Object)]
pub struct Dictation {
    inner: Arc<Inner>,
}

impl Dictation {
    fn send(&self, event: Event) {
        if let Some(r) = lock(&self.inner.running).as_ref() {
            // Closed: the take just ended.
            let _ = r.events.send(event);
        }
    }

    fn current_take(&self) -> Option<String> {
        let running = lock(&self.inner.running).is_some();
        lock(&self.inner.view).take_id.clone().filter(|_| running)
    }
}

#[uniffi::export]
impl Dictation {
    /// `is_machine`: the app is on the machine, which is then not another engine.
    #[uniffi::constructor]
    pub fn new(
        client: Arc<FondationClient>,
        state: Arc<DeviceState>,
        app: Arc<dyn DictationApp>,
        arbiter: Arc<AudioArbiter>,
        is_machine: bool,
    ) -> Self {
        let journal = Journal::new(Path::new(&client.data_dir).join("Dictations"));
        let device = Arc::new(Device {
            app: Arc::clone(&app),
            next: AtomicU64::new(1),
            waiting: Mutex::default(),
            allowed: false.into(),
        });
        Dictation {
            inner: Arc::new(Inner {
                client,
                state,
                app,
                arbiter,
                device,
                journal,
                is_machine,
                view: Mutex::default(),
                running: Mutex::default(),
                takes: AtomicU32::new(0),
            }),
        }
    }

    pub fn view(&self) -> DictationView {
        lock(&self.inner.view).clone()
    }

    /// Ask for the microphone and for the recognition first. Nothing when a dictation runs.
    pub fn start(&self, microphone_allowed: bool, speech_allowed: bool, origin: DictationOrigin) {
        let i = &self.inner;
        let mut running = lock(&i.running);
        if running.is_some() {
            return;
        }
        if !microphone_allowed {
            drop(running);
            return i.show_error(DictationError::MicrophoneBlocked);
        }
        let Some(rt) = i.client.runtime.as_ref() else {
            return;
        };
        let (events, inbox) = mpsc::unbounded_channel();
        let take = Arc::new(Mutex::new(None));
        let number = i.takes.fetch_add(1, Ordering::SeqCst) + 1;
        let work = Arc::clone(i).run(
            number,
            speech_allowed,
            origin,
            events.clone(),
            inbox,
            Arc::clone(&take),
        );
        *running = Some(Running {
            number,
            events,
            task: rt.spawn(work),
            take,
        });
        drop(running);
        i.show(DictationView {
            phase: DictationPhase::Preparing,
            ..Default::default()
        });
    }

    /// Sound of the microphone: 16 bits little endian, mono, at any rate.
    pub fn audio(&self, pcm: Vec<u8>, sample_rate: u32) {
        self.send(Event::Audio {
            pcm,
            rate: sample_rate as usize,
        });
    }

    /// All the words heard by the system since the start (`dictation_words` when it gives no
    /// time), and their language.
    pub fn live_words(&self, words: Vec<DictationWord>, language: DictationLanguage) {
        self.send(Event::Live(words, language));
    }

    pub fn live_finished(&self) {
        self.send(Event::LiveDone);
    }

    /// `text`: none when it failed.
    pub fn recognized(&self, id: u64, text: Option<String>, language: Option<DictationLanguage>) {
        if let Some(tx) = lock(&self.inner.device.waiting).remove(&id) {
            let _ = tx.send(text.map(|t| (t, language)));
        }
    }

    pub fn pause(&self) {
        self.send(Event::Pause);
    }

    pub fn resume(&self) {
        self.send(Event::Resume);
    }

    /// A call or another app took the microphone.
    pub fn interrupted(&self) {
        self.send(Event::Interrupted);
    }

    /// `resume`: the system allows it now. A pause of the user stays.
    pub fn interruption_ended(&self, resume: bool) {
        self.send(Event::InterruptionEnded { resume });
    }

    /// Headphones, another microphone, another format.
    pub fn microphone_changed(&self) {
        self.send(Event::MicrophoneChanged);
    }

    /// The final text comes with the phase `Idle`. Before the microphone is open: `cancel`.
    pub fn stop(&self) {
        if self.view().phase == DictationPhase::Preparing {
            self.cancel();
        } else {
            self.send(Event::Stop);
        }
    }

    /// Throws the dictation away, its audio too.
    pub fn cancel(&self) {
        let Some(r) = lock(&self.inner.running).take() else {
            return;
        };
        r.task.abort();
        if let Some(take) = lock(&r.take).take() {
            take.cancel();
        }
        self.inner.app.close_microphone();
        self.inner.app.release();
        self.inner.show(DictationView::default());
    }

    pub fn dismiss_error(&self) {
        let mut view = self.view();
        view.error = None;
        view.notice = None;
        self.inner.show(view);
    }

    /// For the next segments and the next dictations.
    pub fn set_language(&self, language: DictationLanguage) {
        if let Err(e) = self
            .inner
            .state
            .set_pref("dictation.language", json!(language.wire()))
        {
            tracing::warn!("dictation language not kept: {e}");
        }
        self.send(Event::Language(language));
    }

    // Takes on the device.

    /// The oldest first.
    pub fn takes(&self) -> Vec<DictationTake> {
        let all = self.inner.journal.takes();
        all.into_iter().map(Manifest::view).collect()
    }

    /// When the app starts and when the machine is back. The takes cut by a kill are closed first.
    pub fn recovery_plan(&self) -> DictationRecoveryPlan {
        let current = self.current_take();
        let journal = &self.inner.journal;
        journal.seal(current.as_deref());
        journal.plan(&current.into_iter().collect::<Vec<_>>())
    }

    /// Transcribes a take again. The text is kept with the audio until `remove_take`.
    pub async fn transcribe_take(&self, id: String, speech_allowed: bool) -> DictationRecovery {
        let i = Arc::clone(&self.inner);
        let done = job(&self.inner.client, |_| async move {
            let s = Settings::load(&i.state);
            i.device.allowed.store(speech_allowed, Ordering::SeqCst);
            let mut order = vec![
                DictationEngine::Machine,
                DictationEngine::Local,
                DictationEngine::Cloud,
            ];
            order.sort_by_key(|e| *e != s.engine);
            let any = Settings {
                // The machine is asked whatever the engine is.
                engine: DictationEngine::Local,
                ..s.clone()
            };
            let reach = i.reach(&any, speech_allowed, 3_000).await;
            let can = reach.available(&s);
            order.retain(|e| match e {
                DictationEngine::Machine => reach.machine.is_some() && !i.is_machine,
                DictationEngine::Local => can.local_model,
                _ => can.cloud_key,
            });
            let engines = reach.engines(&order, &s);
            recover(&id, &i.journal, &s, &engines, i.device.as_ref()).await
        })
        .await;
        match done.unwrap_or(Err(DictationRecoveryFailure::AllEnginesFailed)) {
            Ok(text) => DictationRecovery::Text { text },
            Err(reason) => DictationRecovery::Failed { reason },
        }
    }

    /// The draft has the text, or the user deletes the take: its audio goes. Not the one that
    /// runs.
    pub fn remove_take(&self, id: String) {
        if self.current_take().as_ref() != Some(&id) {
            self.inner.journal.remove(&id);
        }
    }

    // Keys of the providers.

    pub fn has_key(&self, provider: SpeechProvider) -> bool {
        let store = &self.inner.client.platform.secure_store;
        store.get(secret(provider)).is_some_and(|k| !k.is_empty())
    }

    /// On this device, in the secure store. Empty: removed.
    pub fn set_key(&self, provider: SpeechProvider, key: String) {
        let store = &self.inner.client.platform.secure_store;
        if key.is_empty() {
            store.remove(secret(provider));
        } else {
            store.set(secret(provider), key);
        }
    }

    /// In the vault of the machine. Empty: removed. `false`: the machine did not take it.
    pub async fn set_machine_key(&self, provider: SpeechProvider, key: String) -> bool {
        job(&self.inner.client, |c| async move {
            let path = format!("/api/voice/cloud/{}/key", provider.wire());
            let (method, body) = if key.is_empty() {
                ("DELETE", None)
            } else {
                ("PUT", Some(json!({ "key": key }).to_string()))
            };
            c.call(method, path, body, 10_000).await.ok()
        })
        .await
        .unwrap_or(false)
    }
}
