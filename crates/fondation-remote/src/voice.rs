//! Dictation transcription served by the environment (the Mac), for the phone and the Mac composer.
//!
//! `GET    /api/voice/status`                     helper, Apple locales, active Whisper model, vault keys
//! `POST   /api/voice/transcribe?engine=&language=&provider=&model=`
//!         body: 16-bit PCM WAV (one dictation segment); headers `X-Fondation-Vocabulary` (percent-encoded
//!         JSON list) and `X-Fondation-Prompt` (percent-encoded previous text)
//!         engine `whisper`: active local model (speech_models), `apple`: SpeechAnalyzer on the Mac,
//!         `cloud`: provider API with the key from the Fondation vault
//! `POST   /api/voice/prepare`                    load the Whisper model ahead of the first segment
//! `PUT    /api/voice/cloud/{provider}/key`        `{ "key": "..." }` into the vault
//! `DELETE /api/voice/cloud/{provider}/key`
//!
//! Whisper and Apple run in the `fondation-speech` helper (Swift, whisper.cpp with Metal), kept alive
//! between segments so the model stays loaded, and stopped after a few idle minutes. Keys and audio are
//! never logged.

use std::path::PathBuf;
use std::process::Stdio;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Path as AxPath, Query};
use axum::http::{HeaderMap, StatusCode};
use axum::routing::{get, post, put};
use axum::{Json, Router};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::Mutex;

pub const PROVIDERS: &[&str] = &[
    "openai",
    "groq",
    "deepgram",
    "elevenlabs",
    "xai",
    "openrouter",
];
/// Default idle time before the helper (and its model) is stopped. `modelUnloadTimeout`.
const HELPER_IDLE_DEFAULT_SECS: u64 = 300;

fn unload_timeout_path() -> PathBuf {
    crate::speech_models::models_dir().join("unload-timeout")
}

/// Seconds the model stays loaded after its last use (0: unload right after each use).
pub fn unload_timeout_secs() -> u64 {
    std::fs::read_to_string(unload_timeout_path())
        .ok()
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or(HELPER_IDLE_DEFAULT_SECS)
}

/// Load state of the local model: "busy" while a segment runs, "loaded" or "unloaded".
pub fn model_load_state() -> &'static str {
    match helper_slot().try_lock() {
        Err(_) => "busy",
        Ok(slot) if slot.is_some() => "loaded",
        Ok(_) => "unloaded",
    }
}
const HELPER_TIMEOUT: Duration = Duration::from_secs(120);
const MAX_AUDIO_BYTES: usize = 25 * 1024 * 1024;

/// Vault name of a provider key (same as the apps: `SPEECH_OPENAI_API_KEY`).
pub fn vault_name(provider: &str) -> String {
    format!("SPEECH_{}_API_KEY", provider.to_ascii_uppercase())
}

// ── Helper process ──

struct Running {
    child: Child,
    stdin: ChildStdin,
    stdout: tokio::io::Lines<BufReader<ChildStdout>>,
    last_used: Instant,
}

fn helper_slot() -> &'static Mutex<Option<Running>> {
    static S: OnceLock<Mutex<Option<Running>>> = OnceLock::new();
    S.get_or_init(|| Mutex::new(None))
}

/// `FONDATION_SPEECH_HELPER`, else `fondation-speech` next to the daemon (app `Contents/Helpers`),
/// else `~/.fondation/speech-helper/fondation-speech` (developer install, next to whisper.framework).
pub fn helper_path() -> Option<PathBuf> {
    if let Ok(p) = std::env::var("FONDATION_SPEECH_HELPER") {
        let p = PathBuf::from(p);
        return p.is_file().then_some(p);
    }
    let mut candidates = Vec::new();
    if let Some(dir) = std::env::current_exe()
        .ok()
        .and_then(|e| e.parent().map(PathBuf::from))
    {
        candidates.push(dir.join("fondation-speech"));
        candidates.push(dir.join("../Helpers/fondation-speech"));
    }
    if let Ok(home) = std::env::var("HOME") {
        candidates.push(PathBuf::from(home).join(".fondation/speech-helper/fondation-speech"));
    }
    candidates.into_iter().find(|p| p.is_file())
}

async fn spawn_helper() -> Result<Running, String> {
    let path = helper_path().ok_or("speech helper not installed")?;
    let mut child = Command::new(path)
        .arg("serve")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| e.to_string())?;
    let stdin = child.stdin.take().ok_or("no stdin")?;
    let stdout = BufReader::new(child.stdout.take().ok_or("no stdout")?).lines();
    // Idle reaper: frees the model's memory when nobody dictates.
    static REAPER: OnceLock<()> = OnceLock::new();
    REAPER.get_or_init(|| {
        tokio::spawn(async {
            loop {
                tokio::time::sleep(Duration::from_secs(5)).await;
                let idle = Duration::from_secs(unload_timeout_secs());
                let mut slot = helper_slot().lock().await;
                if slot.as_ref().is_some_and(|r| r.last_used.elapsed() >= idle)
                    && let Some(mut r) = slot.take()
                {
                    let _ = r.child.kill().await;
                    tracing::debug!("speech_helper_unloaded");
                }
            }
        });
    });
    Ok(Running {
        child,
        stdin,
        stdout,
        last_used: Instant::now(),
    })
}

/// One request to the helper (serialised: one model in memory, one segment at a time).
async fn helper_call(req: Value) -> Result<Value, String> {
    let mut slot = helper_slot().lock().await;
    for attempt in 0..2 {
        if slot.is_none() {
            *slot = Some(spawn_helper().await?);
        }
        let r = slot.as_mut().expect("helper");
        r.last_used = Instant::now();
        let line = format!("{req}\n");
        let sent =
            r.stdin.write_all(line.as_bytes()).await.is_ok() && r.stdin.flush().await.is_ok();
        let reply = if sent {
            tokio::time::timeout(HELPER_TIMEOUT, r.stdout.next_line()).await
        } else {
            Ok(Ok(None))
        };
        match reply {
            Ok(Ok(Some(text))) => {
                return serde_json::from_str(&text).map_err(|_| "bad helper reply".to_string());
            }
            _ => {
                // Helper died or hung: restart it once.
                if let Some(mut dead) = slot.take() {
                    let _ = dead.child.kill().await;
                }
                if attempt == 1 {
                    return Err("speech helper stopped".into());
                }
            }
        }
    }
    Err("speech helper stopped".into())
}

async fn apple_status() -> Value {
    static CACHE: OnceLock<parking_lot::Mutex<Option<(Instant, Value)>>> = OnceLock::new();
    let cache = CACHE.get_or_init(Default::default);
    if let Some((at, v)) = cache.lock().clone()
        && at.elapsed() < Duration::from_secs(60)
    {
        return v;
    }
    let v = match helper_call(json!({"engine": "status"})).await {
        Ok(r) => r
            .get("apple")
            .cloned()
            .unwrap_or(json!({"available": false})),
        Err(_) => json!({"available": false}),
    };
    *cache.lock() = Some((Instant::now(), v.clone()));
    v
}

// ── Vault ──

fn vault_key(provider: &str) -> Option<String> {
    let hub = crate::device_connectors::installed()?;
    hub.vault_secret(&vault_name(provider))
        .ok()
        .flatten()
        .filter(|k| !k.trim().is_empty())
}

// ── Cloud requests (mirror of the apps' CloudSpeechRequest) ──

pub struct CloudRequest {
    pub url: String,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

pub fn default_model(provider: &str) -> &'static str {
    match provider {
        "openai" => "gpt-transcribe",
        "groq" => "whisper-large-v3-turbo",
        "deepgram" => "nova-3",
        "elevenlabs" => "scribe_v3",
        "openrouter" => "google/gemini-2.5-flash",
        _ => "grok-voice-transcribe-2.0",
    }
}

struct Multipart {
    boundary: String,
    body: Vec<u8>,
}

impl Multipart {
    fn new() -> Self {
        Self {
            boundary: format!("fondation-{}", uuid::Uuid::new_v4().simple()),
            body: Vec::new(),
        }
    }
    fn field(&mut self, name: &str, value: &str) {
        self.body.extend_from_slice(
            format!(
                "--{}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n",
                self.boundary
            )
            .as_bytes(),
        );
    }
    fn file(&mut self, wav: &[u8]) {
        self.body.extend_from_slice(
            format!(
                "--{}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"\r\nContent-Type: audio/wav\r\n\r\n",
                self.boundary
            )
            .as_bytes(),
        );
        self.body.extend_from_slice(wav);
        self.body.extend_from_slice(b"\r\n");
    }
    fn finish(mut self) -> (String, Vec<u8>) {
        self.body
            .extend_from_slice(format!("--{}--\r\n", self.boundary).as_bytes());
        (
            format!("multipart/form-data; boundary={}", self.boundary),
            self.body,
        )
    }
}

fn prompt_text(prompt: &str, vocabulary: &[String]) -> String {
    let mut parts = Vec::new();
    if !vocabulary.is_empty() {
        let list: Vec<&str> = vocabulary.iter().take(40).map(String::as_str).collect();
        parts.push(format!("{}.", list.join(", ")));
    }
    let tail: String = {
        let chars: Vec<char> = prompt.chars().collect();
        chars[chars.len().saturating_sub(400)..].iter().collect()
    };
    if !tail.trim().is_empty() {
        parts.push(tail.trim().to_string());
    }
    parts.join(" ")
}

fn encode_query(v: &str) -> String {
    v.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                (b as char).to_string()
            }
            _ => format!("%{b:02X}"),
        })
        .collect()
}

pub fn build_cloud_request(
    provider: &str,
    key: &str,
    wav: &[u8],
    language: Option<&str>,
    vocabulary: &[String],
    prompt: &str,
    model: &str,
) -> Result<CloudRequest, String> {
    if !PROVIDERS.contains(&provider) {
        return Err("unknown provider".into());
    }
    let model = if model.trim().is_empty() {
        default_model(provider)
    } else {
        model
    };
    let terms: Vec<&String> = vocabulary
        .iter()
        .filter(|t| !t.contains(['<', '>', '\r', '\n']))
        .collect();
    if provider == "openrouter" {
        let body = crate::voice_openrouter::transcription_body(model, wav, language, vocabulary);
        return Ok(CloudRequest {
            url: "https://openrouter.ai/api/v1/chat/completions".into(),
            headers: vec![
                ("Authorization".into(), format!("Bearer {key}")),
                ("Content-Type".into(), "application/json".into()),
                ("X-Title".into(), "Fondation".into()),
            ],
            body: serde_json::to_vec(&body).map_err(|e| e.to_string())?,
        });
    }
    if provider == "deepgram" {
        let mut q = vec![
            format!("model={}", encode_query(model)),
            "smart_format=true".into(),
            "punctuate=true".into(),
            format!("language={}", language.unwrap_or("multi")),
        ];
        let name = if model.starts_with("nova-3") {
            "keyterm"
        } else {
            "keywords"
        };
        q.extend(
            terms
                .iter()
                .take(50)
                .map(|t| format!("{name}={}", encode_query(t))),
        );
        return Ok(CloudRequest {
            url: format!("https://api.deepgram.com/v1/listen?{}", q.join("&")),
            headers: vec![
                ("Authorization".into(), format!("Token {key}")),
                ("Content-Type".into(), "audio/wav".into()),
            ],
            body: wav.to_vec(),
        });
    }
    let mut form = Multipart::new();
    let url = match provider {
        "openai" => {
            form.field("model", model);
            if model.starts_with("gpt-transcribe") {
                if let Some(l) = language {
                    form.field("languages[]", l);
                }
                for t in terms.iter().take(100) {
                    form.field("keywords[]", t);
                }
            } else {
                if let Some(l) = language {
                    form.field("language", l);
                }
                let p = prompt_text(prompt, vocabulary);
                if !p.is_empty() {
                    form.field("prompt", &p);
                }
            }
            form.field("response_format", "json");
            "https://api.openai.com/v1/audio/transcriptions"
        }
        "groq" => {
            form.field("model", model);
            if let Some(l) = language {
                form.field("language", l);
            }
            let p = prompt_text(prompt, vocabulary);
            if !p.is_empty() {
                form.field("prompt", &p);
            }
            form.field("response_format", "verbose_json");
            "https://api.groq.com/openai/v1/audio/transcriptions"
        }
        "xai" => {
            form.field("model", model);
            if let Some(l) = language {
                form.field("language", l);
                form.field("format", "true");
            }
            for t in terms.iter().take(100) {
                form.field("keyterm", t);
            }
            "https://api.x.ai/v1/stt"
        }
        _ => {
            form.field("model_id", model);
            if let Some(l) = language {
                form.field("language_code", l);
            }
            for t in terms
                .iter()
                .take(100)
                .filter(|t| t.chars().count() <= 50 && t.split_whitespace().count() <= 5)
            {
                form.field("keyterms", t);
            }
            form.field("tag_audio_events", "false");
            "https://api.elevenlabs.io/v1/speech-to-text"
        }
    };
    form.file(wav);
    let (content_type, body) = form.finish();
    let auth = if provider == "elevenlabs" {
        ("xi-api-key".to_string(), key.to_string())
    } else {
        ("Authorization".to_string(), format!("Bearer {key}"))
    };
    Ok(CloudRequest {
        url: url.into(),
        headers: vec![auth, ("Content-Type".into(), content_type)],
        body,
    })
}

/// Text and language of a provider reply.
pub fn parse_cloud_reply(provider: &str, v: &Value) -> Option<(String, Option<String>)> {
    if provider == "openrouter" {
        return crate::voice_openrouter::parse_reply(v).map(|t| (t, None));
    }
    if provider == "deepgram" {
        let ch = v.pointer("/results/channels/0")?;
        let text = ch
            .pointer("/alternatives/0/transcript")?
            .as_str()?
            .to_string();
        let lang = ch
            .get("detected_language")
            .and_then(Value::as_str)
            .map(str::to_string);
        return Some((text, lang));
    }
    let text = v.get("text")?.as_str()?.to_string();
    let lang = v
        .get("language")
        .or_else(|| v.get("language_code"))
        .and_then(Value::as_str)
        .map(str::to_string)
        .or_else(|| {
            v.pointer("/languages/0")
                .and_then(Value::as_str)
                .map(str::to_string)
        });
    Some((text, lang))
}

/// "french" / "fr-FR" / "eng" -> "fr" / "en".
pub fn short_language(l: &str) -> Option<&'static str> {
    let l = l.to_ascii_lowercase();
    if l.starts_with("fr") {
        Some("fr")
    } else if l.starts_with("en") {
        Some("en")
    } else {
        None
    }
}

// ── Routes ──

#[derive(Clone, Default, Deserialize)]
pub(crate) struct TranscribeQuery {
    #[serde(default)]
    pub(crate) engine: String,
    #[serde(default)]
    pub(crate) language: String,
    #[serde(default)]
    pub(crate) provider: String,
    #[serde(default)]
    pub(crate) model: String,
}

fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            let hex = |c: u8| (c as char).to_digit(16);
            if let (Some(h), Some(l)) = (hex(b[i + 1]), hex(b[i + 2])) {
                out.push((h * 16 + l) as u8);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn header_text(h: &HeaderMap, name: &str) -> String {
    h.get(name)
        .and_then(|v| v.to_str().ok())
        .map(percent_decode)
        .unwrap_or_default()
}

type ApiError = (StatusCode, Json<Value>);

fn err(code: StatusCode, msg: &str) -> ApiError {
    (code, Json(json!({ "error": msg })))
}

async fn api_status() -> Json<Value> {
    let helper = helper_path().is_some();
    let (model, model_name) = crate::speech_models::active_model()
        .map(|(id, name, _)| (Some(id), Some(name)))
        .unwrap_or((None, None));
    let apple = if helper {
        apple_status().await
    } else {
        json!({"available": false})
    };
    let cloud: serde_json::Map<String, Value> = PROVIDERS
        .iter()
        .map(|p| (p.to_string(), json!(vault_key(p).is_some())))
        .collect();
    Json(json!({
        "helper": helper,
        "apple": apple,
        "whisper": { "model": model, "modelName": model_name },
        "cloud": cloud,
        "vault": crate::device_connectors::installed().is_some(),
        "modelLoadState": model_load_state(),
        "modelUnloadTimeoutSecs": unload_timeout_secs(),
    }))
}

/// Also run by the transcript of a sent file (media_send/transcript.rs), piece by piece.
pub(crate) async fn api_transcribe(
    Query(q): Query<TranscribeQuery>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<Value>, ApiError> {
    if body.is_empty() || body.len() > MAX_AUDIO_BYTES || !body.starts_with(b"RIFF") {
        return Err(err(StatusCode::BAD_REQUEST, "Send a 16-bit PCM WAV"));
    }
    let language = match q.language.as_str() {
        "fr" => Some("fr"),
        "en" => Some("en"),
        _ => None,
    };
    let vocabulary: Vec<String> =
        serde_json::from_str(&header_text(&headers, "x-fondation-vocabulary")).unwrap_or_default();
    let vocabulary: Vec<String> = vocabulary
        .into_iter()
        .filter(|t| !t.is_empty() && t.chars().count() <= 50)
        .take(100)
        .collect();
    let prompt = header_text(&headers, "x-fondation-prompt");
    let started = Instant::now();
    match q.engine.as_str() {
        "whisper" | "apple" => {
            let mut req = json!({
                "engine": q.engine,
                "language": language.unwrap_or("auto"),
                "vocabulary": vocabulary,
                "prompt": prompt,
            });
            if q.engine == "whisper" {
                let (_, _, path) = crate::speech_models::active_model().ok_or_else(|| {
                    err(StatusCode::CONFLICT, "No transcription model is installed")
                })?;
                req["model"] = json!(path.to_string_lossy());
            }
            let file = tempfile::Builder::new()
                .prefix("fondation-dictation-")
                .suffix(".wav")
                .tempfile()
                .map_err(|_| err(StatusCode::INTERNAL_SERVER_ERROR, "temp file"))?;
            std::fs::write(file.path(), &body)
                .map_err(|_| err(StatusCode::INTERNAL_SERVER_ERROR, "temp file"))?;
            req["wav"] = json!(file.path().to_string_lossy());
            let reply = helper_call(req)
                .await
                .map_err(|e| err(StatusCode::SERVICE_UNAVAILABLE, &e))?;
            if reply.get("ok").and_then(Value::as_bool) != Some(true) {
                return Err(err(StatusCode::BAD_GATEWAY, "Transcription failed"));
            }
            let model = crate::speech_models::active_model().map(|(id, _, _)| id);
            let engine = if q.engine == "whisper" {
                format!("whisper:{}", model.unwrap_or_default())
            } else {
                "apple".into()
            };
            tracing::debug!(engine = %engine, audio_bytes = body.len(), duration_ms = started.elapsed().as_millis() as u64, "dictation_transcribed");
            Ok(Json(json!({
                "text": reply.get("text").and_then(Value::as_str).unwrap_or(""),
                "language": reply.get("language").and_then(Value::as_str).and_then(short_language),
                "engine": engine,
                "ms": started.elapsed().as_millis() as u64,
            })))
        }
        "cloud" => {
            let provider = q.provider.as_str();
            if !PROVIDERS.contains(&provider) {
                return Err(err(StatusCode::BAD_REQUEST, "Unknown provider"));
            }
            let key = vault_key(provider).ok_or_else(|| {
                err(
                    StatusCode::PRECONDITION_FAILED,
                    "Add an API key for this provider",
                )
            })?;
            let r = build_cloud_request(
                provider,
                &key,
                &body,
                language,
                &vocabulary,
                &prompt,
                &q.model,
            )
            .map_err(|e| err(StatusCode::BAD_REQUEST, &e))?;
            let client = reqwest::Client::builder()
                .timeout(Duration::from_secs(90))
                .build()
                .map_err(|_| err(StatusCode::INTERNAL_SERVER_ERROR, "client"))?;
            let mut rb = client.post(&r.url).body(r.body);
            for (k, v) in &r.headers {
                rb = rb.header(k, v);
            }
            let resp = rb
                .send()
                .await
                .map_err(|_| err(StatusCode::BAD_GATEWAY, "Provider unreachable"))?;
            let status = resp.status();
            if !status.is_success() {
                let code = match status.as_u16() {
                    401..=403 => StatusCode::FORBIDDEN,
                    429 => StatusCode::TOO_MANY_REQUESTS,
                    _ => StatusCode::BAD_GATEWAY,
                };
                return Err(err(code, "Provider refused the request"));
            }
            let v: Value = resp
                .json()
                .await
                .map_err(|_| err(StatusCode::BAD_GATEWAY, "Bad provider reply"))?;
            let (text, lang) = parse_cloud_reply(provider, &v)
                .ok_or_else(|| err(StatusCode::BAD_GATEWAY, "Bad provider reply"))?;
            Ok(Json(json!({
                "text": text,
                "language": lang.as_deref().and_then(short_language),
                "engine": format!("cloud:{provider}"),
                "ms": started.elapsed().as_millis() as u64,
            })))
        }
        _ => Err(err(StatusCode::BAD_REQUEST, "Unknown engine")),
    }
}

/// Starts the helper and loads the active Whisper model in the background, so the first segment
/// of a dictation does not pay the model load (about 4 s cold, 0.3 s warm).
async fn api_prepare() -> StatusCode {
    let Some((_, _, path)) = crate::speech_models::active_model() else {
        return StatusCode::NO_CONTENT;
    };
    if helper_path().is_none() {
        return StatusCode::NO_CONTENT;
    }
    tokio::spawn(async move {
        let _ = helper_call(json!({"engine": "load", "model": path.to_string_lossy()})).await;
    });
    StatusCode::ACCEPTED
}

/// "Unload now": frees the model's memory; it reloads on the next transcription.
async fn api_unload() -> Result<StatusCode, ApiError> {
    let mut slot = helper_slot()
        .try_lock()
        .map_err(|_| err(StatusCode::CONFLICT, "The speech engine is busy."))?;
    if let Some(mut r) = slot.take() {
        let _ = r.child.kill().await;
        tracing::debug!("speech_helper_unloaded");
    }
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct UnloadTimeoutBody {
    secs: u64,
}

/// "Unload model" (after it sits idle): 0, 120, 300, 600, 900 or 3600 seconds.
async fn api_unload_timeout(Json(b): Json<UnloadTimeoutBody>) -> Result<StatusCode, ApiError> {
    if ![0, 120, 300, 600, 900, 3600].contains(&b.secs) {
        return Err(err(StatusCode::BAD_REQUEST, "Unsupported unload timeout"));
    }
    let path = unload_timeout_path();
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    std::fs::write(&path, b.secs.to_string())
        .map_err(|_| err(StatusCode::INTERNAL_SERVER_ERROR, "Could not save"))?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
struct KeyBody {
    key: String,
}

async fn api_put_key(
    AxPath(provider): AxPath<String>,
    Json(b): Json<KeyBody>,
) -> Result<StatusCode, ApiError> {
    if !PROVIDERS.contains(&provider.as_str()) {
        return Err(err(StatusCode::NOT_FOUND, "Unknown provider"));
    }
    let hub = crate::device_connectors::installed()
        .ok_or_else(|| err(StatusCode::SERVICE_UNAVAILABLE, "Vault unavailable"))?;
    hub.vault_put(
        &vault_name(&provider),
        b.key.trim(),
        "Dictation (speech to text) API key",
    )
    .map_err(|e| err(StatusCode::BAD_REQUEST, &e))?;
    Ok(StatusCode::NO_CONTENT)
}

async fn api_delete_key(AxPath(provider): AxPath<String>) -> Result<StatusCode, ApiError> {
    if !PROVIDERS.contains(&provider.as_str()) {
        return Err(err(StatusCode::NOT_FOUND, "Unknown provider"));
    }
    let hub = crate::device_connectors::installed()
        .ok_or_else(|| err(StatusCode::SERVICE_UNAVAILABLE, "Vault unavailable"))?;
    hub.vault_delete(&vault_name(&provider))
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, &e))?;
    Ok(StatusCode::NO_CONTENT)
}

pub fn voice_router() -> Router {
    Router::new()
        .route("/api/voice/status", get(api_status))
        .route("/api/voice/prepare", post(api_prepare))
        .route("/api/voice/unload", post(api_unload))
        .route("/api/voice/unload-timeout", put(api_unload_timeout))
        .merge(crate::voice_openrouter::router())
        .route(
            "/api/voice/transcribe",
            post(api_transcribe).layer(DefaultBodyLimit::max(MAX_AUDIO_BYTES)),
        )
        .route(
            "/api/voice/cloud/{provider}/key",
            put(api_put_key).delete(api_delete_key),
        )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(r: &CloudRequest) -> String {
        String::from_utf8_lossy(&r.body).into_owned()
    }

    #[test]
    fn openai_request_uses_languages_and_keywords() {
        let v = vec!["SwiftUI".to_string(), "bad<x".to_string()];
        let r = build_cloud_request("openai", "sk", b"RIFFwav", Some("fr"), &v, "", "").unwrap();
        assert_eq!(r.url, "https://api.openai.com/v1/audio/transcriptions");
        assert!(
            r.headers
                .contains(&("Authorization".into(), "Bearer sk".into()))
        );
        let b = text(&r);
        assert!(b.contains("name=\"model\"\r\n\r\ngpt-transcribe\r\n"));
        assert!(b.contains("name=\"languages[]\"\r\n\r\nfr\r\n"));
        assert!(b.contains("name=\"keywords[]\"\r\n\r\nSwiftUI\r\n"));
        assert!(!b.contains("bad<x"));
        assert!(b.contains("filename=\"dictation.wav\"") && b.contains("RIFFwav"));
    }

    #[test]
    fn whisper_models_get_language_and_prompt() {
        let v = vec!["Xcode".to_string()];
        let r = build_cloud_request("groq", "k", b"RIFF", None, &v, "Avant.", "").unwrap();
        let b = text(&r);
        assert!(r.url.contains("api.groq.com"));
        assert!(b.contains("whisper-large-v3-turbo"));
        assert!(!b.contains("name=\"language\""));
        assert!(b.contains("Xcode. Avant."));
        let o =
            build_cloud_request("openai", "k", b"RIFF", Some("en"), &v, "", "whisper-1").unwrap();
        assert!(text(&o).contains("name=\"language\"\r\n\r\nen\r\n"));
    }

    #[test]
    fn deepgram_and_elevenlabs_requests() {
        let v = vec!["pull request".to_string()];
        let d = build_cloud_request("deepgram", "dg", b"RIFF", None, &v, "", "").unwrap();
        assert!(
            d.url
                .starts_with("https://api.deepgram.com/v1/listen?model=nova-3")
        );
        assert!(d.url.contains("language=multi") && d.url.contains("keyterm=pull%20request"));
        assert!(
            d.headers
                .contains(&("Authorization".into(), "Token dg".into()))
        );
        assert_eq!(d.body, b"RIFF");
        let e = build_cloud_request("elevenlabs", "el", b"RIFF", Some("en"), &v, "", "").unwrap();
        assert!(e.headers.contains(&("xi-api-key".into(), "el".into())));
        let b = text(&e);
        assert!(
            b.contains("scribe_v3")
                && b.contains("name=\"language_code\"\r\n\r\nen")
                && b.contains("name=\"keyterms\"")
        );
        assert!(build_cloud_request("nope", "k", b"", None, &[], "", "").is_err());
    }

    #[test]
    fn parses_replies_and_languages() {
        let o =
            parse_cloud_reply("openai", &json!({"text": "Bonjour", "language": "french"})).unwrap();
        assert_eq!(o.0, "Bonjour");
        assert_eq!(o.1.as_deref().and_then(short_language), Some("fr"));
        let d = parse_cloud_reply(
            "deepgram",
            &json!({"results":{"channels":[{"detected_language":"en","alternatives":[{"transcript":"Hi"}]}]}}),
        )
        .unwrap();
        assert_eq!(d, ("Hi".to_string(), Some("en".to_string())));
        assert!(parse_cloud_reply("openai", &json!({"nope": 1})).is_none());
        assert_eq!(short_language("eng"), Some("en"));
        assert_eq!(short_language("de"), None);
    }

    #[test]
    fn headers_are_percent_decoded() {
        assert_eq!(percent_decode("%5B%22SwiftUI%22%5D"), "[\"SwiftUI\"]");
        assert_eq!(percent_decode("Caf%C3%A9 %"), "Café %");
        assert_eq!(vault_name("openai"), "SPEECH_OPENAI_API_KEY");
        assert!(crate::device_connectors::valid_secret_name(&vault_name(
            "elevenlabs"
        )));
    }
}
