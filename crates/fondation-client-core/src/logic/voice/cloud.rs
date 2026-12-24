//! Calls to a provider with the key of the user (`CloudSpeech.swift`, `HostedSpeech.swift`). No
//! key is ever logged.

use std::time::Duration;

use base64::Engine as _;
use serde_json::{Value, json};

use super::settings::{DictationLanguage, SpeechProvider};
use crate::logic::percent;
use crate::logic::swift;
use crate::logic::swift_text::prefix;
use crate::transport::read_capped;

/// Why a segment has no text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SpeechError {
    RejectedKey,
    RateLimited,
    /// Status, 0 without an answer.
    Unavailable(u16),
    BadResponse,
}

pub(super) struct Call {
    pub url: String,
    pub headers: Vec<(&'static str, String)>,
    pub body: Vec<u8>,
    pub timeout: Duration,
}

/// A segment and what helps to understand it.
#[derive(Debug, Clone, Copy)]
pub(super) struct Speech<'a> {
    pub wav: &'a [u8],
    pub language: DictationLanguage,
    pub vocabulary: &'a [String],
    /// The text before.
    pub prompt: &'a str,
}

struct Form {
    boundary: String,
    body: Vec<u8>,
}

impl Form {
    fn new() -> Self {
        Form {
            boundary: format!("fondation-{}", uuid::Uuid::new_v4()),
            body: vec![],
        }
    }

    fn part(&mut self, disposition: &str, data: &[u8]) {
        let head = format!(
            "--{}\r\nContent-Disposition: form-data; {disposition}\r\n\r\n",
            self.boundary
        );
        self.body.extend(head.as_bytes());
        self.body.extend(data);
        self.body.extend(b"\r\n");
    }

    fn field(&mut self, name: &str, value: &str) {
        self.part(&format!("name=\"{name}\""), value.as_bytes());
    }

    /// The type of the content and the body.
    fn finish(mut self, wav: &[u8]) -> (String, Vec<u8>) {
        self.part(
            "name=\"file\"; filename=\"dictation.wav\"\r\nContent-Type: audio/wav",
            wav,
        );
        self.body
            .extend(format!("--{}--\r\n", self.boundary).as_bytes());
        let kind = format!("multipart/form-data; boundary={}", self.boundary);
        (kind, self.body)
    }
}

/// The last `n` characters.
pub(super) fn suffix(s: &str, n: usize) -> &str {
    let count = s.chars().count();
    let at = s.char_indices().nth(count.saturating_sub(n));
    at.map_or("", |(at, _)| &s[at..])
}

/// For Whisper: the vocabulary, then the end of the text before; 800 characters at most.
fn prompt_text(prompt: &str, terms: &[&str]) -> String {
    let mut parts = vec![];
    if !terms.is_empty() {
        parts.push(format!("{}.", terms[..terms.len().min(40)].join(", ")));
    }
    let tail = swift::trim(suffix(prompt, 400));
    if !tail.is_empty() {
        parts.push(tail.into());
    }
    suffix(&parts.join(" "), 800).into()
}

pub(super) fn transcription(provider: SpeechProvider, key: &str, model: &str, s: Speech) -> Call {
    let model = match swift::trim_spaces(model) {
        "" => provider.default_model(),
        _ => model,
    };
    let terms: Vec<&str> = s
        .vocabulary
        .iter()
        .map(String::as_str)
        .filter(|t| !t.contains(['<', '>', '\r', '\n']))
        .collect();
    let bearer = ("Authorization", format!("Bearer {key}"));
    let iso = s.language.iso();
    let mut form = Form::new();
    let url = match provider {
        SpeechProvider::Openrouter => return chat(bearer, model, iso, &terms, s.wav),
        SpeechProvider::Deepgram => return deepgram(key, model, iso, &terms, s.wav),
        SpeechProvider::Openai => {
            let own = model.starts_with("gpt-transcribe");
            form.field("model", model);
            if let Some(iso) = iso {
                form.field(if own { "languages[]" } else { "language" }, iso);
            }
            if own {
                terms
                    .iter()
                    .take(100)
                    .for_each(|t| form.field("keywords[]", t));
            }
            let prompt = prompt_text(s.prompt, &terms);
            if !prompt.is_empty() && (!own || !s.prompt.is_empty()) {
                form.field("prompt", &prompt);
            }
            form.field("response_format", "json");
            "https://api.openai.com/v1/audio/transcriptions"
        }
        SpeechProvider::Groq => {
            form.field("model", model);
            if let Some(iso) = iso {
                form.field("language", iso);
            }
            let prompt = prompt_text(s.prompt, &terms);
            if !prompt.is_empty() {
                form.field("prompt", &prompt);
            }
            form.field("response_format", "verbose_json");
            "https://api.groq.com/openai/v1/audio/transcriptions"
        }
        SpeechProvider::Xai => {
            form.field("model", model);
            if let Some(iso) = iso {
                form.field("language", iso);
                form.field("format", "true");
            }
            terms
                .iter()
                .take(100)
                .for_each(|t| form.field("keyterm", t));
            "https://api.x.ai/v1/stt"
        }
        SpeechProvider::Elevenlabs => {
            form.field("model_id", model);
            if let Some(iso) = iso {
                form.field("language_code", iso);
            }
            let short = |t: &&&str| swift::count(t) <= 50 && t.split(' ').count() <= 5;
            terms
                .iter()
                .take(100)
                .filter(short)
                .for_each(|t| form.field("keyterms", t));
            form.field("tag_audio_events", "false");
            "https://api.elevenlabs.io/v1/speech-to-text"
        }
    };
    let (kind, body) = form.finish(s.wav);
    let auth = if provider == SpeechProvider::Elevenlabs {
        ("xi-api-key", key.to_string())
    } else {
        bearer
    };
    Call {
        url: url.into(),
        headers: vec![auth, ("Content-Type", kind)],
        body,
        timeout: Duration::from_secs(60),
    }
}

/// OpenRouter: a chat with the audio. It is asked to keep nothing.
fn chat(
    bearer: (&'static str, String),
    model: &str,
    iso: Option<&str>,
    terms: &[&str],
    wav: &[u8],
) -> Call {
    let mut ask =
        "Transcribe this audio exactly as spoken. Reply with the transcript only, no commentary."
            .to_string();
    if let Some(iso) = iso {
        ask += &format!(" The language is {iso}.");
    }
    if !terms.is_empty() {
        let terms = terms[..terms.len().min(40)].join(", ");
        ask += &format!(" Spell these terms this way: {terms}.");
    }
    let audio = base64::engine::general_purpose::STANDARD.encode(wav);
    let body = json!({
        "model": model, "temperature": 0,
        "provider": {"data_collection": "deny", "zdr": true},
        "messages": [{"role": "user", "content": [
            {"type": "text", "text": ask},
            {"type": "input_audio", "input_audio": {"data": audio, "format": "wav"}},
        ]}],
    });
    Call {
        url: "https://openrouter.ai/api/v1/chat/completions".into(),
        headers: vec![
            bearer,
            ("Content-Type", "application/json".into()),
            ("X-Title", "Fondation".into()),
        ],
        body: body.to_string().into_bytes(),
        timeout: Duration::from_secs(90),
    }
}

fn deepgram(key: &str, model: &str, iso: Option<&str>, terms: &[&str], wav: &[u8]) -> Call {
    let value = |v: &str| percent::encode(v, "-._~");
    let mut url = format!(
        "https://api.deepgram.com/v1/listen?model={}&smart_format=true&punctuate=true&language={}",
        value(model),
        iso.unwrap_or("multi")
    );
    let name = if model.starts_with("nova-3") {
        "keyterm"
    } else {
        "keywords"
    };
    for t in terms.iter().take(50) {
        url += &format!("&{name}={}", value(t));
    }
    Call {
        url,
        headers: vec![
            ("Authorization", format!("Token {key}")),
            ("Content-Type", "audio/wav".into()),
        ],
        body: wav.into(),
        timeout: Duration::from_secs(60),
    }
}

/// The text, and the language when the provider tells it.
pub(super) fn read_transcription(
    provider: SpeechProvider,
    status: u16,
    body: &[u8],
) -> Result<(String, Option<DictationLanguage>), SpeechError> {
    match status {
        200..300 => {}
        401..=403 => return Err(SpeechError::RejectedKey),
        429 => return Err(SpeechError::RateLimited),
        s => return Err(SpeechError::Unavailable(s)),
    }
    let v: Value = serde_json::from_slice(body).map_err(|_| SpeechError::BadResponse)?;
    let (text, languages) = match provider {
        SpeechProvider::Openrouter => {
            let text = v["choices"][0]["message"]["content"].as_str();
            (text.map(swift::trim), vec![])
        }
        SpeechProvider::Deepgram => {
            let channel = &v["results"]["channels"][0];
            let best = &channel["alternatives"][0];
            let languages = vec![&channel["detected_language"], &best["languages"][0]];
            (best["transcript"].as_str(), languages)
        }
        _ => {
            let languages = vec![&v["language"], &v["language_code"], &v["languages"][0]];
            (v["text"].as_str(), languages)
        }
    };
    let language = languages.into_iter().find_map(Value::as_str);
    Ok((
        text.ok_or(SpeechError::BadResponse)?.into(),
        language.and_then(DictationLanguage::from_code),
    ))
}

/// The status and the body; status 0 without an answer.
pub(super) async fn send(call: Call) -> (u16, Vec<u8>) {
    let sent = async {
        let client = reqwest::Client::builder()
            // The key goes to the provider only.
            .redirect(reqwest::redirect::Policy::none())
            .build()?;
        let mut r = client.post(&call.url).timeout(call.timeout).body(call.body);
        for (name, value) in call.headers {
            r = r.header(name, value);
        }
        r.send().await
    };
    let Ok(response) = sent.await else {
        return (0, vec![]);
    };
    let status = response.status().as_u16();
    match read_capped(response, MAX_ANSWER).await {
        Ok(body) => (status, body.to_vec()),
        Err(_) => (0, vec![]),
    }
}

/// An MP3 of a long reply.
const MAX_ANSWER: usize = 64 << 20;

// MARK: read aloud

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReadAloudModel {
    pub id: String,
    pub label: String,
}

/// The voices of OpenAI, for the settings; the first one is the default.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ReadAloudChoices {
    pub models: Vec<ReadAloudModel>,
    pub voices: Vec<String>,
    /// 0.5 to 2.
    pub speeds: Vec<String>,
}

const MODELS: [(&str, &str); 3] = [
    ("gpt-4o-mini-tts", "GPT-4o mini TTS"),
    ("tts-1", "TTS 1"),
    ("tts-1-hd", "TTS 1 HD"),
];
const VOICES: [&str; 10] = [
    "alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer",
];
pub(super) const SPEEDS: [f64; 6] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];

#[uniffi::export]
pub fn read_aloud_choices() -> ReadAloudChoices {
    ReadAloudChoices {
        models: MODELS
            .map(|(id, label)| ReadAloudModel {
                id: id.into(),
                label: label.into(),
            })
            .into(),
        voices: VOICES.map(String::from).into(),
        speeds: SPEEDS.map(read_aloud_speed_label).into(),
    }
}

/// "1x", "1.25x".
#[uniffi::export]
pub fn read_aloud_speed_label(speed: f64) -> String {
    let s = format!("{speed:.2}");
    format!("{}x", s.trim_end_matches('0').trim_end_matches('.'))
}

/// An MP3 of the text. An empty `model` or `voice` is the default one.
pub(super) fn synthesis(text: &str, key: &str, model: &str, voice: &str, speed: f64) -> Call {
    let or = |s: &str, default: &str| if s.is_empty() { default } else { s }.to_string();
    let body = json!({"model": or(model, MODELS[0].0), "voice": or(voice, VOICES[0]),
        "input": text, "response_format": "mp3", "speed": speed.clamp(0.25, 4.0)});
    Call {
        url: "https://api.openai.com/v1/audio/speech".into(),
        headers: vec![
            ("Authorization", format!("Bearer {key}")),
            ("Content-Type", "application/json".into()),
        ],
        body: body.to_string().into_bytes(),
        timeout: Duration::from_secs(60),
    }
}

/// What to tell when the provider refused.
pub(super) fn refusal(status: u16, body: &[u8]) -> String {
    if status == 0 {
        return "OpenAI did not answer. Check the connection and try again.".into();
    }
    let v: Value = serde_json::from_slice(body).unwrap_or_default();
    let text = String::from_utf8_lossy(body);
    match v["error"]["message"].as_str().unwrap_or(prefix(&text, 200)) {
        "" => format!("OpenAI refused the request ({status})."),
        message => message.into(),
    }
}
