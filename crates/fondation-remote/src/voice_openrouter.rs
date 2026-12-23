//! OpenRouter dictation.
//!
//! Sign-in uses OpenRouter's OAuth PKCE flow: the environment makes a verifier, the browser opens
//! `https://openrouter.ai/auth` with its S256 challenge, OpenRouter redirects to this environment's
//! callback with a code, and the environment trades code + verifier for an API key that goes to the
//! Fondation vault (`SPEECH_OPENROUTER_API_KEY`). The key is never returned to clients or logged.
//!
//! `POST /api/voice/openrouter/start`     `{ "url": "<auth url>" }`
//! `GET  /api/voice/openrouter/callback`  `?state=&code=` (browser redirect)
//! `GET  /api/voice/openrouter/status`    `{ "state": "idle" | "pending" | "done" | "expired" | "rejected" | "failed" }`

use std::collections::HashMap;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use axum::extract::Query;
use axum::http::{HeaderMap, StatusCode};
use axum::response::Html;
use axum::routing::{get, post};
use axum::{Json, Router};
use base64::Engine;
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

/// A sign-in that is not finished within this window has expired.
pub const SIGN_IN_TTL: Duration = Duration::from_secs(10 * 60);
pub const AUTH_URL: &str = "https://openrouter.ai/auth";
pub const KEYS_URL: &str = "https://openrouter.ai/api/v1/auth/keys";

struct Pending {
    verifier: String,
    started: Instant,
}

#[derive(Default)]
struct Flow {
    pending: HashMap<String, Pending>,
    last: Option<&'static str>,
}

fn flow() -> &'static Mutex<Flow> {
    static F: OnceLock<Mutex<Flow>> = OnceLock::new();
    F.get_or_init(Default::default)
}

fn b64url(bytes: &[u8]) -> String {
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes)
}

/// RFC 7636 S256 challenge of a verifier.
pub fn challenge(verifier: &str) -> String {
    b64url(&Sha256::digest(verifier.as_bytes()))
}

pub fn new_verifier() -> String {
    let a: [u8; 32] = rand::random();
    b64url(&a)
}

/// Auth page URL for a callback and verifier.
pub fn auth_url(callback: &str, verifier: &str) -> String {
    let enc = |s: &str| -> String {
        s.bytes()
            .map(|b| match b {
                b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                    (b as char).to_string()
                }
                _ => format!("%{b:02X}"),
            })
            .collect()
    };
    format!(
        "{AUTH_URL}?callback_url={}&code_challenge={}&code_challenge_method=S256",
        enc(callback),
        challenge(verifier)
    )
}

/// Takes the pending sign-in for `state`: its verifier, or the outcome to report.
fn take_pending(state: &str, now: Instant) -> Result<String, &'static str> {
    let mut f = flow().lock();
    f.pending
        .retain(|_, p| now.duration_since(p.started) < SIGN_IN_TTL * 3);
    match f.pending.remove(state) {
        Some(p) if now.duration_since(p.started) < SIGN_IN_TTL => Ok(p.verifier),
        _ => Err("expired"),
    }
}

fn set_last(s: &'static str) {
    flow().lock().last = Some(s);
}

async fn api_start(headers: HeaderMap) -> Result<Json<Value>, (StatusCode, String)> {
    let host = headers
        .get("host")
        .and_then(|v| v.to_str().ok())
        .filter(|h| h.starts_with("127.0.0.1") || h.starts_with("localhost"))
        .ok_or((
            StatusCode::FORBIDDEN,
            concat!(
                "Sign in from the ",
                fondation_platform::host_word!(),
                " that runs this environment."
            )
            .into(),
        ))?;
    let state = uuid::Uuid::new_v4().simple().to_string();
    let verifier = new_verifier();
    let callback = format!("http://{host}/api/voice/openrouter/callback?state={state}");
    let url = auth_url(&callback, &verifier);
    let mut f = flow().lock();
    f.pending.insert(
        state,
        Pending {
            verifier,
            started: Instant::now(),
        },
    );
    f.last = Some("pending");
    Ok(Json(json!({ "url": url })))
}

#[derive(Deserialize)]
struct Callback {
    #[serde(default)]
    state: String,
    #[serde(default)]
    code: String,
}

fn page(title: &str, body: &str) -> Html<String> {
    Html(format!(
        "<!doctype html><meta charset=utf-8><title>{title}</title>\
         <body style=\"font:15px -apple-system,sans-serif;margin:48px;color:#222\">\
         <h2 style=\"font-weight:600\">{title}</h2><p>{body}</p></body>"
    ))
}

async fn api_callback(Query(q): Query<Callback>) -> Html<String> {
    let verifier = match take_pending(&q.state, Instant::now()) {
        Ok(v) => v,
        Err(s) => {
            set_last(s);
            return page(
                "Sign-in expired",
                "This OpenRouter sign-in expired. Sign in again.",
            );
        }
    };
    if q.code.trim().is_empty() {
        set_last("rejected");
        return page(
            "Sign-in failed",
            "OpenRouter didn’t accept this code. Sign in again.",
        );
    }
    let resp = reqwest::Client::new()
        .post(KEYS_URL)
        .json(
            &json!({ "code": q.code, "code_verifier": verifier, "code_challenge_method": "S256" }),
        )
        .timeout(Duration::from_secs(20))
        .send()
        .await;
    let key = match resp {
        Ok(r) if r.status().is_success() => r
            .json::<Value>()
            .await
            .ok()
            .and_then(|v| v.get("key").and_then(Value::as_str).map(str::to_string)),
        Ok(r) if r.status().is_client_error() => {
            set_last("rejected");
            return page(
                "Sign-in failed",
                "OpenRouter didn’t accept this code. Sign in again.",
            );
        }
        _ => None,
    };
    let Some(key) = key.filter(|k| !k.trim().is_empty()) else {
        set_last("failed");
        return page("Sign-in failed", "Couldn’t reach OpenRouter. Try again.");
    };
    let saved = crate::device_connectors::installed()
        .ok_or_else(|| "Vault unavailable".to_string())
        .and_then(|hub| {
            hub.vault_put(
                &crate::voice::vault_name("openrouter"),
                key.trim(),
                "Dictation (speech to text) API key",
            )
        });
    match saved {
        Ok(()) => {
            tracing::info!("openrouter_sign_in_completed");
            set_last("done");
            page(
                "Signed in to OpenRouter",
                "You can close this tab and return to Fondation.",
            )
        }
        Err(_) => {
            set_last("failed");
            page("Sign-in failed", "Fondation couldn’t save the key.")
        }
    }
}

async fn api_status() -> Json<Value> {
    let now = Instant::now();
    let mut f = flow().lock();
    // A pending sign-in nobody finished turns into "expired".
    if f.last == Some("pending")
        && f.pending
            .values()
            .all(|p| now.duration_since(p.started) >= SIGN_IN_TTL)
    {
        f.last = Some("expired");
    }
    Json(json!({ "state": f.last.unwrap_or("idle") }))
}

pub fn router() -> Router {
    Router::new()
        .route("/api/voice/openrouter/start", post(api_start))
        .route("/api/voice/openrouter/callback", get(api_callback))
        .route("/api/voice/openrouter/status", get(api_status))
}

/// Chat completion that transcribes one WAV segment (OpenRouter audio input). Zero data retention
/// is requested (`provider.zdr`, `data_collection: deny`).
pub fn transcription_body(
    model: &str,
    wav: &[u8],
    language: Option<&str>,
    vocabulary: &[String],
) -> Value {
    let mut instruction = String::from(
        "Transcribe this audio exactly as spoken. Reply with the transcript only, no commentary.",
    );
    if let Some(l) = language {
        instruction.push_str(&format!(" The language is {l}."));
    }
    let terms: Vec<&str> = vocabulary
        .iter()
        .filter(|t| !t.contains(['<', '>', '\r', '\n']))
        .take(40)
        .map(String::as_str)
        .collect();
    if !terms.is_empty() {
        instruction.push_str(&format!(
            " Spell these terms this way: {}.",
            terms.join(", ")
        ));
    }
    json!({
        "model": model,
        "temperature": 0,
        "provider": { "data_collection": "deny", "zdr": true },
        "messages": [{
            "role": "user",
            "content": [
                { "type": "text", "text": instruction },
                { "type": "input_audio", "input_audio": {
                    "data": base64::engine::general_purpose::STANDARD.encode(wav),
                    "format": "wav"
                } }
            ]
        }]
    })
}

pub fn parse_reply(v: &Value) -> Option<String> {
    v.pointer("/choices/0/message/content")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn s256_challenge_matches_rfc_7636() {
        assert_eq!(
            challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        );
        let v = new_verifier();
        assert!(v.len() >= 43 && !v.contains('='));
    }

    #[test]
    fn auth_url_carries_encoded_callback_and_challenge() {
        let u = auth_url(
            "http://127.0.0.1:5/api/voice/openrouter/callback?state=a",
            "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
        );
        assert!(
            u.starts_with("https://openrouter.ai/auth?callback_url=http%3A%2F%2F127.0.0.1%3A5%2F")
        );
        assert!(u.contains("code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"));
        assert!(u.ends_with("code_challenge_method=S256"));
    }

    #[test]
    fn pending_sign_in_is_single_use_and_expires() {
        let t0 = Instant::now();
        flow().lock().pending.insert(
            "s1".into(),
            Pending {
                verifier: "v1".into(),
                started: t0,
            },
        );
        assert_eq!(
            take_pending("s1", t0 + Duration::from_secs(5)),
            Ok("v1".into())
        );
        assert_eq!(
            take_pending("s1", t0 + Duration::from_secs(6)),
            Err("expired")
        );
        flow().lock().pending.insert(
            "s2".into(),
            Pending {
                verifier: "v2".into(),
                started: t0,
            },
        );
        assert_eq!(
            take_pending("s2", t0 + SIGN_IN_TTL + Duration::from_secs(1)),
            Err("expired")
        );
    }

    #[test]
    fn transcription_request_sends_audio_and_asks_for_zero_retention() {
        let b = transcription_body(
            "google/gemini-2.5-flash",
            b"RIFF",
            Some("fr"),
            &["SwiftUI".into(), "x<y".into()],
        );
        assert_eq!(b["provider"]["zdr"], true);
        assert_eq!(b["provider"]["data_collection"], "deny");
        let parts = b["messages"][0]["content"].as_array().unwrap();
        assert_eq!(parts[1]["input_audio"]["format"], "wav");
        assert_eq!(parts[1]["input_audio"]["data"], "UklGRg==");
        let text = parts[0]["text"].as_str().unwrap();
        assert!(text.contains("fr") && text.contains("SwiftUI") && !text.contains("x<y"));
        let reply = json!({"choices":[{"message":{"content":" Bonjour. "}}]});
        assert_eq!(parse_reply(&reply).as_deref(), Some("Bonjour."));
    }
}
