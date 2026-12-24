//! A dictation and a reading against a scripted machine: what the state of a take cannot show
//! alone (threads, order, the calls to the app, the audio that arrives).

mod support;

use std::sync::{Arc, Mutex, Weak};

use axum::body::Bytes;
use axum::extract::RawQuery;
use axum::http::HeaderMap;
use axum::routing::{get, post};
use fondation_client_core::FondationClient;
use fondation_client_core::logic::settings::registry::SettingValue;
use fondation_client_core::logic::state::DeviceState;
use fondation_client_core::logic::voice::aloud::{ReadAloud, ReadAloudApp};
use fondation_client_core::logic::voice::dictation::{
    Dictation, DictationApp, DictationOrigin, DictationRecovery, DictationStart,
};
use fondation_client_core::logic::voice::microphone::{AudioArbiter, AudioUse};
use fondation_client_core::logic::voice::settings::DictationLanguage;
use fondation_client_core::logic::voice::take::{DictationError, DictationPhase};
use serde_json::json;
use support::rig::{new_client, until};

type Log = Arc<Mutex<Vec<String>>>;

/// A machine with a Whisper model.
async fn machine(log: Log) -> (Arc<FondationClient>, Arc<DeviceState>, tempfile::TempDir) {
    let status = json!({"helper": true, "apple": {"available": false},
        "whisper": {"model": "large"}, "cloud": {}});
    let app = axum::Router::new()
        .route(
            "/api/voice/status",
            get(move || async move { axum::Json(status) }),
        )
        .route("/api/voice/prepare", post(|| async {}))
        .route(
            "/api/voice/transcribe",
            post(
                move |RawQuery(q): RawQuery, h: HeaderMap, body: Bytes| async move {
                    let mut log = log.lock().unwrap();
                    let prompt = h.get("x-fondation-prompt").map(|v| v.to_str().unwrap());
                    let kind = String::from_utf8_lossy(&body[..4]);
                    log.push(format!(
                        "{} {kind} {:?}",
                        q.unwrap_or_default(),
                        prompt.unwrap_or("")
                    ));
                    let text = format!("part {}", log.len());
                    axum::Json(json!({"text": text, "language": "en", "engine": "whisper:large"}))
                },
            ),
        );
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move {
        let _ = axum::serve(l, app).await;
    });
    let dir = tempfile::tempdir().unwrap();
    let (client, ..) = new_client(dir.path());
    let _ = client.attach(url, None).await;
    let state = DeviceState::open(dir.path().to_str().unwrap().into()).unwrap();
    (client, state, dir)
}

fn set(state: &DeviceState, key: &str, value: &str) {
    let value = SettingValue::Text {
        value: value.into(),
    };
    state.set_setting(key.into(), value).unwrap();
}

#[derive(Default)]
struct Phone {
    calls: Mutex<Vec<String>>,
    /// The microphone refuses.
    broken: bool,
    dictation: Mutex<Weak<Dictation>>,
    /// While the microphone opens.
    cancels: bool,
}

impl Phone {
    fn say(&self, what: impl Into<String>) {
        self.calls.lock().unwrap().push(what.into());
    }

    fn said(&self, what: &str) -> usize {
        self.calls
            .lock()
            .unwrap()
            .iter()
            .filter(|c| *c == what)
            .count()
    }
}

impl DictationApp for Phone {
    fn open_microphone(&self, live: bool, _: DictationLanguage, _: Vec<String>) -> DictationStart {
        self.say("open");
        if self.cancels {
            self.dictation.lock().unwrap().upgrade().unwrap().cancel();
        }
        DictationStart {
            microphone: !self.broken,
            live,
        }
    }
    fn reopen_microphone(&self) -> bool {
        self.say("reopen");
        true
    }
    fn pause_microphone(&self) {
        self.say("pause");
    }
    fn resume_microphone(&self) -> bool {
        self.say("resume");
        true
    }
    fn close_microphone(&self) {
        self.say("close");
    }
    fn release(&self) {
        self.say("release");
    }
    fn finish_live(&self) {
        self.dictation
            .lock()
            .unwrap()
            .upgrade()
            .unwrap()
            .live_finished();
    }
    fn recognize(&self, id: u64, _: Vec<u8>, _: DictationLanguage, _: Vec<String>) {
        let d = self.dictation.lock().unwrap().upgrade().unwrap();
        d.recognized(id, Some("from the device".into()), None);
    }
    fn on_change(&self) {}
}

fn dictation(
    client: &Arc<FondationClient>,
    state: &Arc<DeviceState>,
    phone: Phone,
) -> (Arc<Dictation>, Arc<Phone>, Arc<AudioArbiter>) {
    let (phone, arbiter) = (Arc::new(phone), Arc::new(AudioArbiter::new()));
    let d = Arc::new(Dictation::new(
        Arc::clone(client),
        Arc::clone(state),
        Arc::clone(&phone) as _,
        Arc::clone(&arbiter),
        false,
    ));
    *phone.dictation.lock().unwrap() = Arc::downgrade(&d);
    (d, phone, arbiter)
}

/// Sound at 16 kHz, 16 bits: a square wave, then silence.
fn sound(seconds: usize, quiet: usize) -> Vec<u8> {
    let wave = (0..seconds * 16_000).map(|i| if i / 40 % 2 == 0 { 6_000_i16 } else { -6_000 });
    wave.chain(std::iter::repeat_n(0, quiet * 16_000))
        .flat_map(i16::to_le_bytes)
        .collect()
}

#[tokio::test(flavor = "multi_thread")]
async fn a_dictation_goes_to_the_machine_segment_by_segment() {
    let log = Log::default();
    let (client, state, _dir) = machine(Arc::clone(&log)).await;
    set(&state, "dictation.engine", "local");
    let (d, phone, arbiter) = dictation(&client, &state, Phone::default());
    let origin = DictationOrigin {
        key: Some("thread-1".into()),
        label: None,
    };
    d.start(true, false, origin);
    // It waits for the microphone, and is taken into account.
    d.audio(sound(7, 1), 16_000);
    until("the first segment", || !d.view().text.is_empty()).await;
    assert_eq!(d.view().phase, DictationPhase::Recording);
    assert!(arbiter.refusal(AudioUse::ReadAloud).is_some());
    let running = d.takes().remove(0).id;
    d.remove_take(running.clone());
    d.audio(sound(1, 0), 16_000);
    d.stop();
    until("the text", || d.view().phase == DictationPhase::Idle).await;
    let v = d.view();
    assert_eq!(
        (v.text.as_str(), v.error, v.notice),
        ("Part 1 Part 2", None, None)
    );
    assert_eq!(v.ready_take_id, Some(running.clone()));
    let seen = log.lock().unwrap().clone();
    assert_eq!(seen[0], "engine=whisper&language=auto RIFF \"\"");
    assert_eq!(seen[1], "engine=whisper&language=en RIFF \"Part%201\"");
    assert_eq!((phone.said("close"), phone.said("release")), (1, 1));
    until("the end of the lease", || {
        arbiter.refusal(AudioUse::ReadAloud).is_none()
    })
    .await;

    // The draft has it.
    assert_eq!(d.recovery_plan().ready, std::slice::from_ref(&running));
    let again = d.transcribe_take(running.clone(), false).await;
    assert_eq!(
        again,
        DictationRecovery::Text {
            text: "Part 3 Part 4".into()
        }
    );
    d.remove_take(running);
    assert!(d.takes().is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn starts_that_fail_leave_nothing_behind() {
    let (client, state, _dir) = machine(Log::default()).await;
    let origin = DictationOrigin::default;
    let idle = |d: &Dictation| d.view().phase == DictationPhase::Idle;

    let (d, phone, _) = dictation(&client, &state, Phone::default());
    d.start(false, true, origin());
    assert_eq!(d.view().error, Some(DictationError::MicrophoneBlocked));
    assert_eq!(phone.said("open"), 0);
    // The device cannot recognize, and nothing else is asked for.
    d.start(true, false, origin());
    until("no engine", || {
        d.view().error == Some(DictationError::Unavailable)
    })
    .await;

    let broken = Phone {
        broken: true,
        ..Default::default()
    };
    let (d, phone, arbiter) = dictation(&client, &state, broken);
    d.start(true, true, origin());
    until("the refusal", || {
        d.view().error == Some(DictationError::StartFailed)
    })
    .await;
    assert!(idle(&d) && d.takes().is_empty());
    assert_eq!(phone.said("release"), 1);
    assert_eq!(arbiter.refusal(AudioUse::ReadAloud), None);

    // Cancelled while the microphone opens: it is closed all the same.
    let cancels = Phone {
        cancels: true,
        ..Default::default()
    };
    let (d, phone, arbiter) = dictation(&client, &state, cancels);
    d.start(true, true, origin());
    until("the microphone is closed", || phone.said("release") == 2).await;
    until("no lease", || {
        arbiter.refusal(AudioUse::ReadAloud).is_none()
    })
    .await;
    assert!(idle(&d) && d.view().error.is_none() && d.takes().is_empty());
}

#[derive(Default)]
struct Speaker(Mutex<Vec<String>>);

impl Speaker {
    fn last(&self) -> String {
        self.0.lock().unwrap().last().cloned().unwrap_or_default()
    }
}

impl ReadAloudApp for Speaker {
    fn speak(&self, id: u64, text: String, _: String, speed: f64) {
        self.0.lock().unwrap().push(format!("{id} {text} {speed}"));
    }
    fn play(&self, _: u64, _: Vec<u8>) {}
    fn set_rate(&self, _: f64) {}
    fn pause(&self) {
        self.0.lock().unwrap().push("pause".into());
    }
    fn resume(&self) {
        self.0.lock().unwrap().push("resume".into());
    }
    fn stop(&self) {
        self.0.lock().unwrap().push("stop".into());
    }
    fn on_change(&self) {}
}

#[tokio::test(flavor = "multi_thread")]
async fn one_message_is_read_at_a_time() {
    let (client, state, _dir) = machine(Log::default()).await;
    let speaker = Arc::new(Speaker::default());
    let r = ReadAloud::new(
        client,
        Arc::clone(&state),
        Arc::clone(&speaker) as _,
        Arc::new(AudioArbiter::new()),
    );
    let label = |t: &str| r.button(t.into()).label;
    assert!(!r.tap("```x```".into(), None));
    assert!(r.tap("a".into(), Some("A".into())));
    assert_eq!(speaker.last(), "1 A 1");
    assert_eq!(
        (label("a").as_str(), label("b").as_str()),
        ("Cancel speech generation", "Read aloud")
    );
    r.started(1);
    assert_eq!(label("a"), "Stop reading");
    r.pause();
    assert_eq!(label("a"), "Resume reading");
    r.tap("a".into(), Some("A".into()));
    assert_eq!(speaker.last(), "resume");
    r.set_speed(1.5);
    assert_eq!(speaker.last(), "2 A 1.5");
    r.tap("b".into(), Some("B".into()));
    // The end of the reading before is not the end of this one.
    r.finished(2);
    assert_eq!(r.view().text.as_deref(), Some("b"));
    r.finished(3);
    assert_eq!(r.view().text, None);
    r.tap("b".into(), Some("B".into()));
    r.tap("b".into(), Some("B".into()));
    assert_eq!((speaker.last(), r.view().text), ("stop".into(), None));

    set(&state, "pref.voice.readAloud", "openai");
    r.tap("c".into(), Some("C".into()));
    until("no key", || r.view().error.is_some()).await;
    assert!(
        r.view()
            .error
            .unwrap()
            .starts_with("This environment has no OpenAI API key.")
    );
    assert_eq!(r.view().text, None);
}
