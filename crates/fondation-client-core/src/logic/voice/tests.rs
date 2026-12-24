//! `DictationTests`, `DictationTimestampsTests`, `MicrophonePreferenceTests`, `MacVoicePrefsTests`,
//! `DictationBackgroundTests`, `DictationSessionTakesTests`, `DictationVoiceVisualsTests` and
//! `HostedSpeechTests`; those written from the Swift code say so.

use std::pin::Pin;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

use super::audio::*;
use super::cloud::*;
use super::engine::{Engine, Engines, HeardFuture, MachineVoice, machine_voice};
use super::journal::*;
use super::microphone::*;
use super::segments::*;
use super::settings::*;
use super::take::*;
use super::text::*;
use super::wave::*;
use crate::logic::calls::testing::Script;
use crate::logic::state::DeviceState;

/// 220 Hz.
fn tone(seconds: f64, amp: f32) -> Vec<f32> {
    (0..(seconds * RATE as f64) as usize)
        // The roundings of the Swift test: they choose the quietest frame.
        .map(|i| amp * (i as f32 * 2.0 * std::f32::consts::PI * 220.0 / 16_000.0).sin())
        .collect()
}

fn silence(seconds: f64) -> Vec<f32> {
    vec![0.0; (seconds * RATE as f64) as usize]
}

fn speech(seconds: f64, quiet: f64) -> Vec<f32> {
    [tone(seconds, 0.2), silence(quiet)].concat()
}

// MARK: segments of audio

#[test]
fn cuts_on_silence_after_the_minimum() {
    let mut c = Chunker::new(4.0, 20.0);
    assert!(c.append(&speech(2.0, 1.0)).is_empty());
    let out = c.append(&speech(2.0, 1.0));
    assert_eq!(out.len(), 1);
    assert_eq!((out[0].index, out[0].start), (0, 0.0));
    // In the middle of the silence.
    assert!(out[0].end > 5.0 && out[0].end < 6.0 && out[0].has_speech);
    let last = c.flush().unwrap();
    assert_eq!((last.index, last.start), (1, out[0].end));
}

#[test]
fn forces_a_cut_at_the_maximum() {
    let mut c = Chunker::new(3.0, 10.0);
    let out = c.append(&tone(25.0, 0.2));
    // The frames of a tone are as loud as each other: their last bits, which the sine of the
    // platform decides, choose where to cut. Swift sees 2 there.
    assert!((2..=3).contains(&out.len()));
    assert!(
        out.iter()
            .all(|c| (7.0..=10.01).contains(&(c.end - c.start)))
    );
    let total: usize = out.iter().map(|c| c.samples.len()).sum();
    // No sample is lost.
    assert_eq!(total + c.flush().unwrap().samples.len(), 25 * RATE);
}

/// Written from `quietestCut`.
#[test]
fn a_forced_cut_takes_the_quietest_point() {
    let mut sound = tone(12.0, 0.2);
    for s in &mut sound[9 * RATE..9 * RATE + 960] {
        *s *= 0.5;
    }
    let out = Chunker::new(3.0, 10.0).append(&sound);
    assert_eq!(out.len(), 1);
    assert!((out[0].end - 9.03).abs() < 0.031, "{}", out[0].end);
}

#[test]
fn silent_segments_are_marked() {
    let out = Chunker::new(1.0, 5.0).append(&silence(6.0));
    assert!(!out.is_empty() && out.iter().all(|c| !c.has_speech));
}

#[test]
fn a_long_dictation_stays_under_the_limits_of_the_providers() {
    let mut c = Chunker::default();
    let mut chunks = vec![];
    for _ in 0..30 {
        chunks.extend(c.append(&speech(8.0, 0.8)));
    }
    chunks.extend(c.flush());
    assert!(chunks.len() > 8);
    for (i, c) in chunks.iter().enumerate() {
        assert_eq!(c.index, i);
        assert!(wav(&c.samples).len() < 25 << 20 && c.end - c.start <= 24.01);
    }
}

fn pcm(samples: &[f32]) -> Vec<u8> {
    samples
        .iter()
        .flat_map(|s| to_i16(*s).to_le_bytes())
        .collect()
}

#[test]
fn wav_and_resampling() {
    let s = tone(0.5, 0.2);
    let w = wav(&s);
    assert_eq!(w.len(), 44 + s.len() * 2);
    assert_eq!(
        (&w[..4], &w[8..12], &w[36..40]),
        (&b"RIFF"[..], &b"WAVE"[..], &b"data"[..])
    );
    let back = Resampler::default().read(&w[44..], RATE);
    assert!(back.iter().zip(&s).all(|(a, b)| (a - b).abs() < 0.001));

    // 48 kHz in small buffers gives the same as in one.
    let input: Vec<u8> = pcm(&tone(1.0, 0.2));
    let whole = Resampler::default().read(&input, 48_000);
    assert!((whole.len() as i64 - RATE as i64 / 3).abs() <= 1);
    let mut r = Resampler::default();
    let cut: Vec<f32> = input.chunks(666).flat_map(|b| r.read(b, 48_000)).collect();
    assert_eq!(cut.len(), whole.len());
    assert!(cut.iter().zip(&whole).all(|(a, b)| (a - b).abs() < 1e-4));
}

// MARK: languages, engines, vocabulary, microphones

#[test]
fn languages() {
    use DictationLanguage::{Auto, En, Fr};
    let locale = |choice, last, list: &[&str]| {
        dictation_locale(choice, last, list.iter().map(|s| s.to_string()).collect())
    };
    assert_eq!(locale(Fr, Some(En), &["en-US"]), "fr-FR");
    assert_eq!(locale(En, None, &["fr-FR"]), "en-US");
    assert_eq!(locale(Auto, Some(Fr), &["en-US"]), "fr-FR");
    assert_eq!(locale(Auto, None, &["de-DE", "fr-CA", "en-US"]), "fr-FR");
    assert_eq!(locale(Auto, None, &["en_GB"]), "en-US");
    assert_eq!(locale(Auto, None, &["ja-JP"]), "en-US");

    assert_eq!(
        detect("Peux-tu ouvrir le fichier de configuration et corriger la fonction ?"),
        Some(Fr)
    );
    assert_eq!(
        detect("Please refactor the composer view so the button shows a waveform."),
        Some(En)
    );
    assert_eq!(detect("ok"), None);
    let text = || "Ouvre le fichier et corrige la fonction".to_string();
    assert!(dictation_score(text(), Fr, 0.5) > dictation_score(text(), En, 0.6));
}

#[test]
fn vocabulary_of_the_user_comes_first() {
    assert_eq!(
        dictation_vocabulary("SwiftUI, Fondation\nswiftui ;  pull   request,,".into()),
        ["SwiftUI", "Fondation", "pull request"]
    );
    let all = vocabulary("xcode, Soma");
    assert_eq!(all[0], "xcode");
    assert!(all.contains(&"Soma".into()) && !all.contains(&"Xcode".into()));
}

#[test]
fn engines_fall_back_in_order() {
    use DictationEngine::{Cloud, Device, Local, Machine};
    let all = Available {
        device: true,
        network: true,
        machine: true,
        local_model: true,
        cloud_key: true,
    };
    assert_eq!(engine_order(Cloud, all), [Cloud, Local, Machine, Device]);
    assert_eq!(engine_order(Machine, all), [Machine, Device]);
    assert_eq!(engine_order(Local, all), [Local, Machine, Device]);
    assert_eq!(engine_order(Device, all), [Device, Local]);
    let alone = Available {
        network: false,
        machine: false,
        local_model: false,
        ..all
    };
    assert_eq!(engine_order(Cloud, alone), [Device]);
    assert_eq!(engine_order(Machine, alone), [Device]);
    let no_key = Available {
        local_model: false,
        cloud_key: false,
        ..all
    };
    assert_eq!(engine_order(Cloud, no_key), [Machine, Device]);
    assert!(engine_order(Local, Available::default()).is_empty());
}

#[test]
fn silence_is_skipped_unless_asked() {
    let s = DeviceState::in_memory();
    let chunk = |has_speech| Chunk {
        index: 0,
        start: 0.0,
        end: 1.0,
        samples: vec![],
        has_speech,
    };
    let load = || Settings::load(&s);
    assert!(!load().sends(&chunk(false)) && load().sends(&chunk(true)));
    s.set_pref("pref.voice.silenceFiltering", json!(false))
        .unwrap();
    assert!(load().sends(&chunk(false)));
}

#[test]
fn microphones_of_a_phone() {
    let input = |name: &str, built_in| MicrophoneInput {
        name: name.into(),
        built_in,
    };
    let (own, airpods, usb) = (
        input("iPhone Microphone", true),
        input("AirPods", false),
        input("USB Mic", false),
    );
    let pick = |available: &[&MicrophoneInput], order: &[&str], forgotten: &[&str]| {
        let list = |l: &[&str]| l.iter().map(|s| s.to_string()).collect();
        let available = available.iter().map(|i| (*i).clone()).collect();
        pick_microphone(available, list(order), list(forgotten)).unwrap_or_default()
    };
    assert_eq!(pick(&[&own, &airpods], &[], &[]), "");
    let order = ["iPhone Microphone", "AirPods", "Other"];
    assert_eq!(pick(&[&airpods, &own], &order, &[]), "iPhone Microphone");
    assert_eq!(pick(&[&airpods], &order, &[]), "AirPods");
    let order = ["Other", "iPhone Microphone"];
    assert_eq!(pick(&[&own, &usb], &order, &[]), "USB Mic");
    assert_eq!(pick(&[&own], &order, &[]), "iPhone Microphone");
    let order = ["AirPods", "iPhone Microphone", "Other"];
    let gone = ["AirPods"];
    assert_eq!(pick(&[&own, &airpods], &order, &gone), "iPhone Microphone");
    let order = ["iPhone Microphone", "AirPods"];
    assert_eq!(pick(&[&airpods], &order, &gone), "AirPods");
}

#[test]
fn microphones_of_a_computer() {
    let pick = |order: &str, connected: &[&str]| {
        let connected = connected.iter().map(|s| s.to_string()).collect();
        pick_computer_microphone(order.into(), connected).unwrap_or_default()
    };
    assert_eq!(pick(r#"["usb","airpods"]"#, &["airpods", "usb"]), "usb");
    assert_eq!(pick(r#"["gone","airpods"]"#, &["airpods"]), "airpods");
    assert_eq!(pick(r#"["system","usb"]"#, &["usb"]), "");
    assert_eq!(pick(r#"["gone"]"#, &["usb"]), "");
    assert_eq!(pick("", &["usb"]), "");
}

// MARK: texts

fn word(text: &str, start: f64, end: f64) -> DictationWord {
    DictationWord {
        text: text.into(),
        start,
        end,
    }
}

#[test]
fn words_and_joins() {
    let live = [
        word("bonjour", 0.2, 0.6),
        word("le", 6.1, 6.2),
        word("monde", 6.3, 6.8),
    ];
    assert_eq!(words(&live, 6.0, f64::INFINITY), "le monde");
    assert_eq!(words(&live, 0.0, 6.0), "bonjour");
    assert_eq!(join(["Hello", ", world", "!"]), "Hello, world!");
    let spread = dictation_words("one two".into(), 1.0, 3.0);
    assert_eq!(spread, [word("one", 1.0, 2.0), word("two", 2.0, 3.0)]);
}

#[test]
fn fillers_go_in_both_languages() {
    use DictationLanguage::{Auto, En, Fr};
    let r = |t: &str, l| remove_fillers(t, l);
    assert_eq!(
        r("Euh, je pense que, euh, c'est bon.", Fr),
        "Je pense que, c'est bon."
    );
    assert_eq!(r("So um I think uh it works.", En), "So I think it works.");
    assert_eq!(r("Um, ok euh", Auto), "Ok");
    assert_eq!(r("The umbrella is here", En), "The umbrella is here");
    // Written from the Swift expression.
    assert_eq!(r("yes um... no", En), "Yes no");
    assert_eq!(r("um um um", En), "");
}

#[test]
fn vocabulary_restores_the_case() {
    let v = ["SwiftUI", "Xcode", "GitHub", "cargo"].map(String::from);
    assert_eq!(
        apply_vocabulary("open swift ui in x code and push to github", &v),
        "open SwiftUI in Xcode and push to GitHub"
    );
    assert_eq!(apply_vocabulary("Cargo test", &v), "Cargo test");
    assert_eq!(
        apply_vocabulary("cargo test sur le work space", &["workspace".into()]),
        "cargo test sur le workspace"
    );
    // Written from the Swift expression: not inside a word.
    assert_eq!(
        apply_vocabulary("rapid capi api", &["API".into()]),
        "rapid capi API"
    );
}

#[test]
fn made_up_texts_are_dropped() {
    let f = Finish {
        language: DictationLanguage::Fr,
        vocabulary: vec![],
        remove_fillers: false,
    };
    assert_eq!(
        f.text("Sous-titres réalisés par la communauté d'Amara.org"),
        ""
    );
    assert_eq!(f.text(" Thanks for watching! "), "");
    assert_eq!(f.text("ajoute un test"), "Ajoute un test");
}

#[test]
fn times_open_each_window_with_words() {
    let pieces = [
        word("The login button", 1.0, 3.0),
        word("does nothing.", 4.0, 6.0),
        word("Settings crash", 65.0, 67.0),
        word("on open.", 70.0, 72.0),
        word("  ", 95.0, 96.0),
    ];
    assert_eq!(
        annotate(&pieces),
        "[00:00] The login button does nothing. [01:00] Settings crash on open."
    );
    let live = [
        word("first", 2.0, 2.4),
        word("bug", 2.5, 2.8),
        word("second", 31.0, 31.5),
        word("bug", 31.6, 32.0),
    ];
    assert_eq!(
        annotate(&windows(&live, str::to_uppercase)),
        "[00:00] FIRST BUG [00:30] SECOND BUG"
    );
    assert_eq!(
        (marker(0), marker(754)),
        ("[00:00]".into(), "[12:34]".into())
    );
    let p = make_issues_prompt("[00:00] It crashes.".into());
    assert!(p.contains("one per problem") && p.contains("drafts first"));
    assert!(p.ends_with("\n\n[00:00] It crashes."));
}

// MARK: providers

fn call(
    provider: SpeechProvider,
    key: &str,
    language: DictationLanguage,
    terms: &[&str],
    prompt: &str,
    model: &str,
) -> (Call, String) {
    let vocabulary: Vec<String> = terms.iter().map(|s| s.to_string()).collect();
    let audio = wav(&[0.0, 0.1, -0.1]);
    let c = transcription(
        provider,
        key,
        model,
        Speech {
            wav: &audio,
            language,
            vocabulary: &vocabulary,
            prompt,
        },
    );
    let body = String::from_utf8_lossy(&c.body).into_owned();
    (c, body)
}

fn header<'a>(c: &'a Call, name: &str) -> &'a str {
    let h = c.headers.iter().find(|h| h.0 == name);
    h.map_or("", |h| &h.1)
}

#[test]
fn openai_and_whisper_requests() {
    use DictationLanguage::{Auto, En, Fr};
    let (c, b) = call(
        SpeechProvider::Openai,
        "sk-test",
        Fr,
        &["SwiftUI", "bad<term"],
        "",
        "",
    );
    assert_eq!(c.url, "https://api.openai.com/v1/audio/transcriptions");
    assert_eq!(header(&c, "Authorization"), "Bearer sk-test");
    assert!(b.contains("name=\"model\"\r\n\r\ngpt-transcribe\r\n"));
    assert!(b.contains("name=\"languages[]\"\r\n\r\nfr\r\n"));
    assert!(b.contains("name=\"keywords[]\"\r\n\r\nSwiftUI\r\n"));
    assert!(!b.contains("bad<term") && !b.contains("name=\"language\""));
    assert!(b.contains("filename=\"dictation.wav\"\r\nContent-Type: audio/wav\r\n\r\nRIFF"));

    let (_, b) = call(
        SpeechProvider::Openai,
        "k",
        En,
        &["Xcode"],
        "Earlier text.",
        "whisper-1",
    );
    assert!(b.contains("name=\"language\"\r\n\r\nen\r\n") && b.contains("Xcode. Earlier text."));
    let (c, b) = call(SpeechProvider::Groq, "k", Auto, &[], "", "");
    assert!(c.url.starts_with("https://api.groq.com/"));
    assert!(b.contains("whisper-large-v3-turbo") && !b.contains("name=\"language\""));
}

#[test]
fn the_other_providers() {
    use DictationLanguage::{Auto, En, Fr};
    let (c, _) = call(
        SpeechProvider::Deepgram,
        "dg",
        Auto,
        &["pull request"],
        "",
        "",
    );
    assert!(c.url.contains("?model=nova-3&") && c.url.contains("&language=multi"));
    assert!(c.url.ends_with("&keyterm=pull%20request"));
    assert_eq!(header(&c, "Authorization"), "Token dg");
    assert_eq!(c.body, wav(&[0.0, 0.1, -0.1]));

    let (c, b) = call(SpeechProvider::Elevenlabs, "el", En, &["Fondation"], "", "");
    assert_eq!(
        (header(&c, "xi-api-key"), header(&c, "Authorization")),
        ("el", "")
    );
    assert!(b.contains("name=\"model_id\"\r\n\r\nscribe_v3"));
    assert!(b.contains("name=\"language_code\"\r\n\r\nen") && b.contains("name=\"keyterms\""));

    let (c, b) = call(SpeechProvider::Openrouter, "or", Fr, &["SwiftUI"], "", "");
    assert_eq!(c.url, "https://openrouter.ai/api/v1/chat/completions");
    let v: Value = serde_json::from_str(&b).unwrap();
    assert_eq!(v["model"], "google/gemini-2.5-flash");
    assert_eq!(
        v["provider"],
        json!({"data_collection": "deny", "zdr": true})
    );
    assert!(b.contains("SwiftUI") && b.contains("input_audio"));
}

#[test]
fn answers_and_refusals_of_the_providers() {
    let read = |p, status, body: &str| read_transcription(p, status, body.as_bytes());
    assert_eq!(
        read(
            SpeechProvider::Openai,
            200,
            r#"{"text":"Bonjour","language":"french"}"#
        ),
        Ok(("Bonjour".into(), Some(DictationLanguage::Fr)))
    );
    let body = r#"{"results":{"channels":[{"detected_language":"en","alternatives":[{"transcript":"Hi there"}]}]}}"#;
    assert_eq!(
        read(SpeechProvider::Deepgram, 200, body),
        Ok(("Hi there".into(), Some(DictationLanguage::En)))
    );
    let body = r#"{"choices":[{"message":{"content":" Salut "}}]}"#;
    assert_eq!(
        read(SpeechProvider::Openrouter, 200, body).unwrap().0,
        "Salut"
    );
    let openai = |status| read(SpeechProvider::Openai, status, "");
    assert_eq!(openai(401), Err(SpeechError::RejectedKey));
    assert_eq!(openai(429), Err(SpeechError::RateLimited));
    assert_eq!(openai(500), Err(SpeechError::Unavailable(500)));
    assert_eq!(openai(200), Err(SpeechError::BadResponse));
}

#[test]
fn hosted_voices() {
    let body = |c: Call| -> Value { serde_json::from_slice(&c.body).unwrap() };
    let c = synthesis("Hello", "sk-test", "tts-1", "nova", 9.0);
    assert_eq!(c.url, "https://api.openai.com/v1/audio/speech");
    assert_eq!(header(&c, "Authorization"), "Bearer sk-test");
    assert_eq!(
        body(c),
        json!({"model": "tts-1", "voice": "nova", "input": "Hello",
            "response_format": "mp3", "speed": 4.0})
    );
    let b = body(synthesis("x", "k", "", "", 0.1));
    assert_eq!(
        (&b["model"], &b["voice"], &b["speed"]),
        (&json!("gpt-4o-mini-tts"), &json!("alloy"), &json!(0.25))
    );
    let error = br#"{"error":{"message":"Incorrect API key provided"}}"#;
    assert_eq!(refusal(401, error), "Incorrect API key provided");
    assert_eq!(refusal(500, b"plain"), "plain");
    assert_eq!(refusal(500, b""), "OpenAI refused the request (500).");
    assert_eq!(
        read_aloud_choices().speeds,
        ["0.5x", "0.75x", "1x", "1.25x", "1.5x", "2x"]
    );
}

/// Written from `EnvironmentVoiceStatus`.
#[tokio::test]
async fn the_machine_says_what_it_has() {
    let body = json!({"helper": true, "apple": {"available": false}, "whisper": {"model": "x"},
        "cloud": {"openai": true, "groq": false}});
    let c = Script::new([("GET /api/voice/status", 200, body.to_string())]);
    let expected = MachineVoice {
        speech: false,
        model: true,
        keys: vec!["openai".into()],
    };
    assert_eq!(machine_voice(&c, 1).await, Some(expected));
    let c = Script::new([("GET /api/voice/status", 0, String::new())]);
    assert_eq!(machine_voice(&c, 1).await, None);
}

// MARK: the journal

fn writer(j: &Journal) -> Writer {
    let origin = Some("thread-1".to_string());
    Writer::open(
        j.clone(),
        origin,
        Some("Fix bug".into()),
        DictationLanguage::Fr,
    )
    .unwrap()
}

fn kept(
    j: &Journal,
    seconds: f64,
    state: DictationTakeState,
    error: Option<&str>,
    attempts: u32,
    text: Option<&str>,
) -> String {
    let mut w = writer(j);
    w.append(&vec![0.1; (seconds * RATE as f64) as usize]);
    if state != DictationTakeState::Recording {
        w.close(state);
    }
    j.update(&w.id, |m| {
        m.last_error = error.map(Into::into);
        m.attempts = attempts;
        m.text = text.map(Into::into);
    });
    w.id
}

fn journal() -> (tempfile::TempDir, Journal) {
    let dir = tempfile::tempdir().unwrap();
    let j = Journal::new(dir.path().join("Dictations"));
    (dir, j)
}

#[test]
fn a_take_killed_while_recording_is_transcribed_later() {
    let (_dir, j) = journal();
    let id = kept(&j, 2.0, DictationTakeState::Recording, None, 0, None);
    assert!(j.seal(Some(&id)).is_empty());
    assert_eq!(j.seal(None), std::slice::from_ref(&id));
    let m = j.take(&id).unwrap();
    assert_eq!(m.state, DictationTakeState::Stopped);
    assert_eq!(m.last_error.as_deref(), Some("interrupted"));
    assert!((m.seconds - 2.0).abs() < 0.01);
    assert_eq!(j.plan(&[]).transcribe, [id]);
    assert!(j.seal(None).is_empty());
}

#[test]
fn the_audio_survives_a_kill() {
    let (_dir, j) = journal();
    let mut w = writer(&j);
    let signal = tone(25.0, 0.3);
    for part in signal.chunks(1600) {
        w.append(part);
    }
    // No close: the app is gone.
    let id = w.id.clone();
    drop(w);
    let m = j.takes().remove(0).view();
    assert_eq!(
        (m.id.as_str(), m.state),
        (id.as_str(), DictationTakeState::Recording)
    );
    assert_eq!(m.origin_key.as_deref(), Some("thread-1"));
    assert_eq!(m.language, DictationLanguage::Fr);
    assert!((m.seconds - 25.0).abs() < 0.01 && m.created_at_ms > 0);
    let back = j.samples(&id);
    assert_eq!(back.len(), signal.len());
    assert!(
        back.iter()
            .zip(&signal)
            .all(|(a, b)| (a - b).abs() < 0.0002)
    );
}

#[test]
fn the_recovery_sorts_the_takes() {
    use DictationTakeState::{Failed, Stopped, Transcribed};
    let (_dir, j) = journal();
    let stopped = kept(&j, 1.0, Stopped, None, 0, None);
    let failed = kept(&j, 1.0, Failed, Some("transcription-failed"), 1, None);
    kept(&j, 1.0, Failed, Some("partial"), 1, Some("half"));
    kept(&j, 1.0, Failed, Some("transcription-failed"), 6, None);
    kept(&j, 1.0, Failed, Some("no-speech"), 1, None);
    let ready = kept(
        &j,
        1.0,
        Transcribed,
        None,
        0,
        Some("The button does nothing"),
    );
    kept(&j, 0.1, Stopped, None, 0, None);
    let busy = kept(&j, 1.0, Stopped, None, 0, None);
    let mut plan = j.plan(&[busy]);
    plan.transcribe.sort();
    let mut expected = vec![stopped, failed];
    expected.sort();
    assert_eq!((plan.transcribe, plan.ready), (expected, vec![ready]));
}

#[test]
fn the_text_stays_until_the_draft_has_it() {
    let (_dir, j) = journal();
    let id = kept(&j, 1.0, DictationTakeState::Stopped, None, 0, None);
    j.mark_transcribed(&id, "Settings crash on open");
    let m = j.take(&id).unwrap();
    assert_eq!(m.text.as_deref(), Some("Settings crash on open"));
    assert!(m.transcribed_at.is_some() && !j.samples(&id).is_empty());
    assert_eq!(j.plan(&[]).ready, std::slice::from_ref(&id));
    // Only a folder of a take can be removed.
    j.remove("..");
    j.remove("");
    assert_eq!(j.takes().len(), 1);
    j.remove(&id);
    assert!(j.takes().is_empty());
}

#[test]
fn a_manifest_of_an_older_app_is_read() {
    let (dir, j) = journal();
    let id = "7C0B8C4E-3B52-4E9C-9E43-0E0D5C2C9A11";
    let folder = dir.path().join("Dictations").join(id);
    std::fs::create_dir_all(&folder).unwrap();
    let old = json!({"id": id, "createdAt": "2026-12-01T10:00:00Z", "updatedAt": "2026-12-01T10:00:00Z",
        "originKey": "draft:p1", "language": "fr", "state": "recording", "attempts": 0, "seconds": 3});
    std::fs::write(folder.join("manifest.json"), old.to_string()).unwrap();
    std::fs::write(folder.join("part-0000.pcm"), vec![0; RATE * 2]).unwrap();
    assert_eq!(j.seal(None), [id]);
    assert_eq!(j.plan(&[]).transcribe, [id]);
}

#[test]
fn each_pause_starts_a_part() {
    let (dir, j) = journal();
    let mut w = writer(&j);
    w.append(&[0.1; 8_000]);
    w.mark_pause();
    // No sound in between: no empty part.
    w.mark_pause();
    w.append(&[0.1; 8_000]);
    w.close(DictationTakeState::Stopped);
    let folder = dir.path().join("Dictations").join(&w.id);
    assert_eq!(std::fs::read_dir(folder).unwrap().count(), 3);
    assert_eq!(j.samples(&w.id).len(), 16_000);
    assert_eq!(j.take(&w.id).unwrap().paused_at.unwrap().len(), 2);
}

#[test]
fn a_dictation_makes_the_other_sounds_wait() {
    let a = Arc::new(AudioArbiter::new());
    assert_eq!(a.refusal(AudioUse::PictureInPicture), None);
    let lease = Lease::take(&a);
    for used_for in [
        AudioUse::PictureInPicture,
        AudioUse::ReadAloud,
        AudioUse::AudioRecorder,
    ] {
        assert!(a.refusal(used_for).is_some());
    }
    drop(lease);
    assert_eq!(a.refusal(AudioUse::ReadAloud), None);
}

// MARK: segments and recovery, with engines of the test

type Said = Option<(&'static str, Option<DictationLanguage>)>;

/// Answers in order; none left, or `None`: it failed.
struct Fake {
    answers: Mutex<Vec<Said>>,
    asked: Arc<Mutex<Vec<(DictationLanguage, String)>>>,
}

impl Engine for Fake {
    fn transcribe<'a>(&'a self, s: Speech<'a>) -> HeardFuture<'a> {
        self.asked
            .lock()
            .unwrap()
            .push((s.language, s.prompt.into()));
        let mut answers = self.answers.lock().unwrap();
        let next = (!answers.is_empty()).then(|| answers.remove(0)).flatten();
        let next = next.map(|(t, l)| (t.to_string(), l));
        Box::pin(async move { next.ok_or(SpeechError::Unavailable(0)) })
    }
}

type Asked = Arc<Mutex<Vec<(DictationLanguage, String)>>>;

fn fake(answers: &[Said]) -> (Box<dyn Engine>, Asked) {
    let asked = Asked::default();
    let engine = Fake {
        answers: Mutex::new(answers.into()),
        asked: Arc::clone(&asked),
    };
    (Box::new(engine), asked)
}

struct OnDevice(Option<&'static str>);

impl Recognizer for OnDevice {
    fn recognize(
        &self,
        _: Vec<u8>,
        _: DictationLanguage,
        _: Vec<String>,
    ) -> Pin<Box<dyn Future<Output = Recognized> + Send + '_>> {
        let text = self.0.map(|t| (t.to_string(), None));
        Box::pin(async move { text })
    }
}

fn settings(engine: DictationEngine) -> Settings {
    Settings {
        engine,
        vocabulary: vec![],
        ..Settings::load(&DeviceState::in_memory())
    }
}

fn chunk(index: usize, seconds: f64) -> Chunk {
    Chunk {
        index,
        start: index as f64 * 10.0,
        end: index as f64 * 10.0 + seconds,
        samples: vec![],
        has_speech: true,
    }
}

/// Written from `DictationSession.transcribe`.
#[tokio::test]
async fn segments_fall_back_and_keep_their_language() {
    let (cloud, asked) = fake(&[
        Some(("bonjour à tous", Some(DictationLanguage::Fr))),
        Some(("Le test", None)),
        None,
    ]);
    let (local, _) = fake(&[Some(("la suite", None))]);
    let engines: Engines = vec![
        (DictationEngine::Cloud, cloud),
        (DictationEngine::Local, local),
    ];
    let preview: Preview = Arc::new(Mutex::new(vec![word("mots", 30.1, 30.4)]));
    let mut s = Segments::new(
        settings(DictationEngine::Cloud),
        engines,
        DictationEngine::Cloud,
        preview,
        Arc::new(OnDevice(Some("sur l'appareil"))),
    );
    let first = s.transcribe(chunk(0, 5.0)).await;
    assert_eq!(first.text, "Bonjour à tous");
    assert_eq!(first.language, Some(DictationLanguage::Fr));
    let second = s.transcribe(chunk(1, 5.0)).await;
    assert_eq!((second.text.as_str(), second.language), ("Le test", None));
    assert_eq!(
        *asked.lock().unwrap(),
        [
            (DictationLanguage::Auto, "".into()),
            (DictationLanguage::Fr, "Bonjour à tous".into())
        ]
    );
    let third = s.transcribe(chunk(2, 5.0)).await;
    assert_eq!(third.text, "La suite");
    assert_eq!(
        third.notice.as_deref(),
        Some("Cloud provider failed, used Local model")
    );
    // No engine left: the words heard live, then the recognition of the device.
    let live = s.transcribe(chunk(3, 5.0)).await;
    assert_eq!(live.text, "Mots");
    assert_eq!(
        live.notice.as_deref(),
        Some("Cloud provider unreachable, used Speech on this device")
    );
    assert_eq!(s.transcribe(chunk(4, 5.0)).await.text, "Sur l'appareil");
    let mut quiet = chunk(5, 5.0);
    quiet.has_speech = false;
    let quiet = s.transcribe(quiet).await;
    assert!(quiet.text.is_empty() && !quiet.missed);
}

/// Written from `DictationRecovery`.
#[tokio::test]
async fn a_take_is_transcribed_again() {
    let (_dir, j) = journal();
    let keep = |samples: &[f32]| {
        let mut w = writer(&j);
        w.append(samples);
        w.close(DictationTakeState::Stopped);
        w.id
    };
    let s = settings(DictationEngine::Local);
    let id = keep(&speech(3.0, 0.5));
    let (engine, asked) = fake(&[None, Some(("La réunion est jeudi", None))]);
    let engines: Engines = vec![(DictationEngine::Local, engine)];
    let nobody = OnDevice(None);
    let r = recover(&id, &j, &s, &engines, &nobody).await;
    assert_eq!(r, Err(DictationRecoveryFailure::AllEnginesFailed));
    assert_eq!(j.take(&id).unwrap().attempts, 1);
    let r = recover(&id, &j, &s, &engines, &nobody).await;
    assert_eq!(r.unwrap(), "La réunion est jeudi");
    // In the language of the take.
    assert_eq!(asked.lock().unwrap()[1].0, DictationLanguage::Fr);
    assert_eq!(j.plan(&[]).ready, [id]);

    let id = keep(&silence(3.0));
    let r = recover(&id, &j, &s, &engines, &nobody).await;
    assert_eq!(r, Err(DictationRecoveryFailure::NoSpeech));
    let r = recover("x", &j, &s, &engines, &nobody).await;
    assert_eq!(r, Err(DictationRecoveryFailure::NoAudio));
}

// MARK: a dictation

struct Bench {
    take: Take,
    now: i64,
}

impl Bench {
    fn new(engine: DictationEngine, live: bool, writer: Option<Writer>) -> Self {
        let s = settings(engine);
        Bench {
            take: Take::new(s, engine, Arc::default(), writer, live, 1, 0),
            now: 0,
        }
    }

    fn on(&mut self, e: Event) -> Vec<Effect> {
        self.take.on(e, self.now)
    }

    /// Sound in buffers of 100 ms, with the look of every 250 ms.
    fn hear(&mut self, samples: &[f32]) -> Vec<Effect> {
        let mut out = vec![];
        for part in samples.chunks(RATE / 10) {
            self.now += 100;
            out.extend(self.on(Event::Audio {
                pcm: pcm(part),
                rate: RATE,
            }));
            out.extend(self.on(Event::Tick));
        }
        out
    }

    fn wait(&mut self, ms: i64) -> Vec<Effect> {
        let mut out = vec![];
        for _ in 0..ms / 250 {
            self.now += 250;
            out.extend(self.on(Event::Tick));
        }
        out
    }

    fn notice(&self) -> &str {
        self.take.view.notice.as_deref().unwrap_or("")
    }

    fn segment(&mut self, index: usize, text: &str) -> Vec<Effect> {
        self.on(Event::Segment(Segment {
            index,
            text: text.into(),
            missed: text.is_empty(),
            ..Default::default()
        }))
    }
}

#[test]
fn a_dictation_with_segments() {
    let (_dir, j) = journal();
    let w = writer(&j);
    let id = w.id.clone();
    let mut b = Bench::new(DictationEngine::Cloud, true, Some(w));
    let out = b.hear(&speech(7.0, 1.0));
    assert!(matches!(&out[..], [Effect::Transcribe(c)] if c.index == 0));
    assert_eq!(b.take.view.pending_segments, 1);
    assert!(b.take.view.microphone_confirmed);
    let live = vec![word("hello", 0.5, 1.0), word("again", 8.0, 8.4)];
    b.on(Event::Live(live, DictationLanguage::En));
    assert_eq!(b.take.view.text, "hello again");
    b.segment(0, "Hello.");
    assert_eq!(b.take.view.text, "Hello. again");

    b.hear(&tone(1.0, 0.2));
    let out = b.on(Event::Stop);
    assert_eq!(out[0], Effect::StopMicrophone);
    assert!(matches!(&out[1..], [Effect::Transcribe(c), Effect::FinishLive] if c.index == 1));
    assert_eq!(b.take.view.phase, DictationPhase::Finishing);
    assert!(b.on(Event::LiveDone).is_empty());
    b.now += 400;
    assert_eq!(b.segment(1, "Again."), [Effect::Done]);
    let v = &b.take.view;
    assert_eq!(
        (v.phase, v.text.as_str()),
        (DictationPhase::Idle, "Hello. Again.")
    );
    assert_eq!(v.marked_text.as_deref(), Some("[00:00] Hello. Again."));
    assert_eq!((v.latency_ms, v.error), (Some(400), None));
    // The audio stays until the draft has the text.
    assert_eq!(v.ready_take_id.as_ref(), Some(&id));
    assert_eq!(j.take(&id).unwrap().state, DictationTakeState::Transcribed);
    assert_eq!(j.samples(&id).len(), 9 * RATE);
    assert!(!v.diagnostics.as_ref().unwrap().contains("Hello"));
}

#[test]
fn a_missed_segment_keeps_the_audio() {
    let (_dir, j) = journal();
    let w = writer(&j);
    let id = w.id.clone();
    let mut b = Bench::new(DictationEngine::Cloud, false, Some(w));
    b.hear(&speech(7.0, 1.0));
    b.segment(0, "First.");
    b.hear(&tone(1.0, 0.2));
    b.on(Event::Stop);
    assert_eq!(b.segment(1, ""), [Effect::Done]);
    assert_eq!(
        (
            b.take.view.text.as_str(),
            b.take.view.ready_take_id.as_ref()
        ),
        ("First.", None)
    );
    let m = j.take(&id).unwrap();
    assert_eq!(
        (m.last_error.as_deref(), m.text.as_deref()),
        (Some("partial"), Some("First."))
    );
    assert!(j.plan(&[]).transcribe.is_empty());
}

#[test]
fn a_slow_engine_leaves_the_live_text() {
    let mut b = Bench::new(DictationEngine::Local, true, None);
    b.hear(&speech(2.0, 0.0));
    b.on(Event::Live(
        vec![word("hello", 0.5, 1.0)],
        DictationLanguage::En,
    ));
    b.on(Event::Stop);
    // The end of the live words is not told: waited for 3 s, then 20 s for the segments.
    assert!(b.wait(22_500).is_empty());
    assert_eq!(b.wait(1_000), [Effect::Done]);
    assert_eq!(b.take.view.text, "hello");
    assert_eq!(
        b.notice(),
        "Transcription took too long, kept the live text"
    );
}

/// `interruptionDuringPreparingIsNeverSilent`, `errorClearsOnNewTakeAndOnDismiss`.
#[test]
fn a_lost_microphone_ends_the_dictation_and_says_it() {
    let mut b = Bench::new(DictationEngine::Device, false, None);
    // Opened again three times for nothing.
    let out = b.wait(10_000);
    assert_eq!(out.iter().filter(|e| **e == Effect::Reopen).count(), 3);
    assert_eq!(out.last(), Some(&Effect::Done));
    assert_eq!(b.notice(), "Microphone stopped sending audio");
    let v = &b.take.view;
    assert_eq!(v.error, Some(DictationError::NoSpeech));
    let line = v.diagnostics.as_ref().unwrap();
    assert!(line.contains("interruptions=Microphone stopped sending audio@"));

    let mut b = Bench::new(DictationEngine::Device, false, None);
    assert_eq!(b.on(Event::MicrophoneChanged), [Effect::Reopen]);
    assert_eq!(b.on(Event::Reopened(false)).last(), Some(&Effect::Done));
    assert_eq!(b.notice(), "Microphone unavailable");
}

/// `digitalSilenceRaisesAnImmediateWarning`, `realSignalConfirmsTheMicrophone`.
#[test]
fn a_silent_microphone_warns_at_once() {
    let mut b = Bench::new(DictationEngine::Device, true, None);
    b.hear(&silence(1.4));
    assert_eq!(b.take.view.microphone_warning, None);
    b.hear(&silence(0.3));
    let warning = |b: &Bench| b.take.view.microphone_warning.clone().unwrap_or_default();
    assert_eq!(warning(&b), "Microphone isn’t picking up anything");
    assert_eq!(b.take.view.phase, DictationPhase::Recording);
    b.hear(&tone(1.0, 0.2));
    assert_eq!(warning(&b), "");
    assert!(b.take.view.microphone_confirmed);
    b.hear(&silence(2.6));
    assert_ne!(warning(&b), "");

    let mut b = Bench::new(DictationEngine::Device, true, None);
    b.wait(1_000);
    b.now += 600;
    b.on(Event::Tick);
    assert_eq!(warning(&b), "Microphone isn’t sending audio");
}

/// `pauseAndResumeAreVisible`, and the rules of `DictationRecorder`.
#[test]
fn pauses_follow_the_calls_and_the_button() {
    let mut b = Bench::new(DictationEngine::Device, true, None);
    b.hear(&tone(1.0, 0.2));
    b.on(Event::Interrupted);
    assert_eq!(b.notice(), "Paused by a call or another app");
    // No sound now: nothing is opened again, nothing warns.
    assert!(b.wait(5_000).is_empty());
    assert_eq!(b.take.view.microphone_warning, None);
    b.on(Event::InterruptionEnded { resume: false });
    assert_eq!(b.notice(), "Paused. Tap Resume");
    let ended = || Event::InterruptionEnded { resume: true };
    assert_eq!(b.on(ended()), [Effect::ResumeMicrophone]);
    b.on(Event::Resumed(false));
    assert!(b.take.view.is_paused);
    assert_eq!(b.on(Event::Resume), [Effect::ResumeMicrophone]);
    b.on(Event::Resumed(false));
    assert_eq!(b.notice(), "Tap to resume recording");
    b.on(Event::Resume);
    b.on(Event::Resumed(true));
    let v = &b.take.view;
    assert_eq!((v.is_paused, v.paused_total_ms), (false, 5_000));
    assert_eq!(b.notice(), "Resumed");

    // A pause of the user outlives a call.
    assert_eq!(b.on(Event::Pause), [Effect::PauseMicrophone]);
    assert!(b.on(ended()).is_empty());
    assert!(b.take.view.is_paused);
}

#[test]
fn a_long_pause_ends_the_take_and_keeps_the_audio() {
    let (_dir, j) = journal();
    let w = writer(&j);
    let id = w.id.clone();
    let mut b = Bench::new(DictationEngine::Device, false, Some(w));
    b.hear(&tone(1.0, 0.2));
    b.on(Event::Pause);
    let out = b.wait(600_000);
    assert_eq!(out, [Effect::StopMicrophone, Effect::Done]);
    assert_eq!(b.notice(), "Paused for 10 minutes, dictation saved");
    let m = j.take(&id).unwrap();
    assert_eq!(
        (m.state, m.last_error.as_deref()),
        (DictationTakeState::Failed, Some("no-speech"))
    );
    assert_eq!(j.samples(&id).len(), RATE);
}

#[test]
fn a_cancelled_dictation_leaves_nothing() {
    let (_dir, j) = journal();
    let mut b = Bench::new(DictationEngine::Device, true, Some(writer(&j)));
    b.hear(&tone(1.0, 0.2));
    b.take.cancel();
    assert!(j.takes().is_empty());
}

// MARK: the wave

#[test]
fn the_wave_goes_left() {
    assert_eq!(dictation_bars(vec![0.0; 32], 7), [0.0; 7]);
    let mut levels = vec![0.0; 32];
    levels[31] = 1.0;
    let bars = dictation_bars(levels.clone(), 7);
    assert_eq!((bars[6], &bars[..6]), (1.0, &[0.0; 6][..]));
    levels.drain(..2);
    levels.extend([0.0, 0.0]);
    let bars = dictation_bars(levels, 7);
    assert_eq!((bars[5], bars[6]), (1.0, 0.0));
    let equal = dictation_bars(vec![0.5; 32], 7);
    assert!(equal.iter().all(|b| *b == equal[0]));
    let wide = dictation_bars((0..32).map(|i| i as f32 / 31.0).collect(), 29);
    assert!(wide.len() == 29 && wide.iter().all(|b| (0.0..=1.0).contains(b)));
    assert_eq!(dictation_bars(vec![], 0), Vec::<f64>::new());
}

#[test]
fn the_glow_is_the_same_at_every_frame_rate() {
    let run = |hz: i32| {
        (0..hz).fold(0.0, |v, _| {
            dictation_smooth(v, 1.0, 1.0 / f64::from(hz), 28.0, 9.0)
        })
    };
    assert!((run(60) - run(120)).abs() < 0.001 && run(60) <= 1.0 && run(60) > 0.99);
    let up = dictation_smooth(0.0, 1.0, 1.0 / 60.0, 28.0, 9.0);
    let down = 1.0 - dictation_smooth(1.0, 0.0, 1.0 / 60.0, 28.0, 9.0);
    assert!(up > down);
    assert_eq!(dictation_energy(vec![]), 0.0);
    assert_eq!(
        dictation_energy(vec![0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0]),
        1.0
    );
}

/// The second part of the sound goes to a device that is always full.
#[cfg(target_os = "linux")]
#[test]
fn sound_the_disk_refuses_is_told_once() {
    let d = tempfile::tempdir().unwrap();
    let mut w = writer(&Journal::new(d.path().join("takes")));
    let folder = d.path().join("takes").join(&w.id);
    std::os::unix::fs::symlink("/dev/full", folder.join("part-0001.pcm")).unwrap();
    assert!(w.append(&vec![0.5; 16_000 * 5]));
    assert!(!w.append(&vec![0.5; 16_000 * 10]), "said when it happens");
    assert!(w.append(&vec![0.5; 16_000]), "and not again");
    // Never read /dev/full back: it gives zeros without end.
    std::fs::remove_file(folder.join("part-0001.pcm")).unwrap();
    let take = w.journal.take(&w.id).unwrap();
    assert_eq!(take.view().seconds, 10.0);
}
