//! Client of the Telegram Bot API: outgoing long poll (`getUpdates`, never a webhook), `getMe`
//! to check a token, `sendMessage` in plain text.
//!
//! The token sits in the URL path (`/bot<token>/<method>`), so it must never reach an error,
//! a log or a `Debug` output: reqwest errors become fixed text (their URL is dropped with
//! `without_url()` and their text is not kept), Telegram's own descriptions are scrubbed of
//! the token, and no redirect is ever followed (it would resend the path elsewhere).

use std::fmt;
use std::time::Duration;

use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The real Bot API.
pub const TELEGRAM_API_URL: &str = "https://api.telegram.org";

/// Time-out of `getMe` and `sendMessage`.
const CALL_TIMEOUT: Duration = Duration::from_secs(30);
/// Margin added to a `getUpdates` long poll before the request times out.
const POLL_MARGIN: Duration = Duration::from_secs(10);
/// Most updates asked in one `getUpdates` (Bot API: 1-100).
const UPDATES_LIMIT: u32 = 100;
/// Longest Telegram description kept in an error, in characters.
const MAX_DESCRIPTION_CHARS: usize = 300;
/// Wait used when a 429 carries no `retry_after`.
const DEFAULT_RETRY_AFTER_SECS: u64 = 1;
/// Replaces the token wherever Telegram quotes it.
const REDACTED: &str = "[redacted]";
/// Largest answer body read for `getUpdates` (100 updates of 4096-character texts fit).
const MAX_UPDATES_BODY_BYTES: usize = 8 * 1024 * 1024;
/// Largest answer body read for any other method.
const MAX_BODY_BYTES: usize = 1024 * 1024;
/// Text of an answer that cannot be read as Telegram's JSON envelope.
const UNREADABLE: &str = "Unreadable answer from Telegram.";
/// Text of an error whose envelope has no (or a blank) description.
const NO_DESCRIPTION: &str = "No description from Telegram.";

#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum TgError {
    #[error("Telegram refused this token.")]
    Unauthorized,
    #[error("{0}")]
    Conflict(String),
    #[error("Telegram rate limit, retry in {retry_after_secs} s.")]
    RateLimited { retry_after_secs: u64 },
    #[error("Telegram error {code}: {description}")]
    Api { code: i64, description: String },
    #[error("Network error: {0}")]
    Network(String),
    /// A failure on the Mac (the store holding the channel position), never Telegram's. The
    /// text is fixed.
    #[error("{0}")]
    Local(&'static str),
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TgUpdate {
    pub update_id: i64,
    #[serde(default)]
    pub message: Option<TgMessage>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TgMessage {
    pub message_id: i64,
    #[serde(default)]
    pub from: Option<TgUser>,
    pub chat: TgChat,
    pub date: i64,
    #[serde(default)]
    pub text: Option<String>,
    /// Origin of a forwarded message (Bot API 7.0 and later). Kept raw: only its presence
    /// matters, and a shape Fondation does not know must not hide the forward.
    #[serde(default)]
    pub forward_origin: Option<Value>,
    /// Older forward fields, still sent by some servers.
    #[serde(default)]
    pub forward_from: Option<Value>,
    #[serde(default)]
    pub forward_from_chat: Option<Value>,
    #[serde(default)]
    pub forward_sender_name: Option<Value>,
    #[serde(default)]
    pub forward_date: Option<Value>,
    /// The inline bot the message was sent through.
    #[serde(default)]
    pub via_bot: Option<Value>,
}

impl TgMessage {
    /// Written by someone else than its sender: forwarded, or sent through an inline bot.
    pub fn is_forwarded_or_via_bot(&self) -> bool {
        [
            &self.forward_origin,
            &self.forward_from,
            &self.forward_from_chat,
            &self.forward_sender_name,
            &self.forward_date,
            &self.via_bot,
        ]
        .iter()
        .any(|f| f.as_ref().is_some_and(|v| !v.is_null()))
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TgUser {
    pub id: i64,
    /// A sender without the field counts as a bot (the cautious choice: its messages are
    /// ignored).
    #[serde(default = "default_is_bot")]
    pub is_bot: bool,
    #[serde(default)]
    pub first_name: String,
    #[serde(default)]
    pub username: Option<String>,
}

fn default_is_bot() -> bool {
    true
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TgChat {
    pub id: i64,
    #[serde(rename = "type")]
    pub kind: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TgBotInfo {
    pub id: i64,
    #[serde(default)]
    pub username: Option<String>,
}

/// Telegram's answer envelope: `{ok, result}` or `{ok: false, error_code, description,
/// parameters}`.
#[derive(Deserialize)]
struct Envelope {
    #[serde(default)]
    ok: bool,
    #[serde(default)]
    result: Option<Value>,
    #[serde(default)]
    error_code: Option<i64>,
    #[serde(default)]
    description: Option<String>,
    #[serde(default)]
    parameters: Option<ResponseParameters>,
}

#[derive(Deserialize)]
struct ResponseParameters {
    #[serde(default)]
    retry_after: Option<u64>,
}

pub struct TelegramApi {
    http: reqwest::Client,
    base: String,
    token: String,
}

impl fmt::Debug for TelegramApi {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TelegramApi")
            .field("base", &self.base)
            .field("token", &REDACTED)
            .finish()
    }
}

impl TelegramApi {
    /// `base_url` is [`TELEGRAM_API_URL`] outside tests.
    pub fn new(base_url: &str, token: String) -> Self {
        // No redirect is followed: the token is in the path and would go wherever the answer
        // points. A build failure (no TLS backend) is a programming error.
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(10))
            .build()
            .expect("the Telegram HTTP client builds (fixed settings)");
        Self {
            http,
            base: base_url.trim_end_matches('/').to_string(),
            token,
        }
    }

    /// Checks the token; returns the bot's id and username.
    pub async fn get_me(&self) -> Result<TgBotInfo, TgError> {
        self.call("getMe", &json!({}), CALL_TIMEOUT).await
    }

    /// Long poll of at most `timeout_secs`. `offset` confirms every update below it; a
    /// negative one keeps only the last `-offset` updates (Bot API). An update whose message
    /// does not parse comes back with `message: None`, so the cursor still moves past it.
    pub async fn get_updates(
        &self,
        offset: Option<i64>,
        timeout_secs: u32,
    ) -> Result<Vec<TgUpdate>, TgError> {
        let mut body = json!({
            "timeout": timeout_secs,
            "limit": UPDATES_LIMIT,
            "allowed_updates": ["message"],
        });
        if let Some(offset) = offset {
            body["offset"] = json!(offset);
        }
        let timeout = Duration::from_secs(u64::from(timeout_secs)) + POLL_MARGIN;
        let raw: Vec<Value> = self.call("getUpdates", &body, timeout).await?;
        Ok(raw.into_iter().filter_map(parse_update).collect())
    }

    /// Sends `text` as is (no `parse_mode`), to a private chat.
    pub async fn send_message(&self, chat_id: i64, text: &str) -> Result<(), TgError> {
        let body = json!({"chat_id": chat_id, "text": text});
        let _: Value = self.call("sendMessage", &body, CALL_TIMEOUT).await?;
        Ok(())
    }

    async fn call<T: DeserializeOwned>(
        &self,
        method: &str,
        body: &Value,
        timeout: Duration,
    ) -> Result<T, TgError> {
        let url = format!("{}/bot{}/{method}", self.base, self.token);
        let resp = self
            .http
            .post(url)
            .timeout(timeout)
            .json(body)
            .send()
            .await
            .map_err(network_error)?;
        let status = i64::from(resp.status().as_u16());
        let cap = if method == "getUpdates" {
            MAX_UPDATES_BODY_BYTES
        } else {
            MAX_BODY_BYTES
        };
        let bytes = read_capped(resp, cap).await?;
        let unreadable = || TgError::Api {
            code: status,
            description: UNREADABLE.into(),
        };
        let Ok(env) = serde_json::from_slice::<Envelope>(&bytes) else {
            // Not Telegram's envelope (a proxy page, an empty body): a 404 here says nothing
            // about the token, so it stays a generic error the poller retries.
            return Err(self
                .status_error(status, None, None, false)
                .unwrap_or_else(unreadable));
        };
        if env.ok && (200..300).contains(&status) {
            let result = env.result.unwrap_or(Value::Null);
            return serde_json::from_value(result).map_err(|_| unreadable());
        }
        let telegram_404 = !env.ok && env.error_code == Some(404);
        let code = env.error_code.unwrap_or(status);
        let retry_after = env.parameters.and_then(|p| p.retry_after);
        Err(self
            .status_error(code, env.description.as_deref(), retry_after, telegram_404)
            .unwrap_or_else(|| TgError::Api {
                code,
                description: self.describe(env.description.as_deref()),
            }))
    }

    /// The error of a status Fondation acts on (`None` for any other). A 404 means the token
    /// only when Telegram's own envelope says so (`telegram_404`).
    fn status_error(
        &self,
        code: i64,
        description: Option<&str>,
        retry_after: Option<u64>,
        telegram_404: bool,
    ) -> Option<TgError> {
        match code {
            // Telegram answers 404 to a token it does not know at all, 401 to a revoked one;
            // the method path is fixed, so its own 404 envelope always means the token.
            401 => Some(TgError::Unauthorized),
            404 if telegram_404 => Some(TgError::Unauthorized),
            409 => Some(TgError::Conflict(match description {
                Some(d) if !d.trim().is_empty() => self.scrub(d),
                _ => "Conflict".into(),
            })),
            429 => Some(TgError::RateLimited {
                retry_after_secs: retry_after.unwrap_or(DEFAULT_RETRY_AFTER_SECS),
            }),
            _ => None,
        }
    }

    /// The scrubbed description, or a fixed text when Telegram gave none (so an error never
    /// ends on a bare colon).
    fn describe(&self, description: Option<&str>) -> String {
        let text = self.scrub(description.unwrap_or(""));
        if text.trim().is_empty() {
            NO_DESCRIPTION.into()
        } else {
            text
        }
    }

    /// Telegram's description without the token (whole, or its secret half), control
    /// characters or excess length.
    fn scrub(&self, text: &str) -> String {
        let mut out = text.to_string();
        let secret = self.token.split_once(':').map(|(_, s)| s).unwrap_or("");
        for part in [self.token.as_str(), secret] {
            if !part.is_empty() {
                out = out.replace(part, REDACTED);
            }
        }
        let out: String = out
            .chars()
            .map(|c| if c.is_control() { ' ' } else { c })
            .collect();
        if out.chars().count() > MAX_DESCRIPTION_CHARS {
            out.chars().take(MAX_DESCRIPTION_CHARS).collect::<String>() + "..."
        } else {
            out
        }
    }
}

/// Fixed text per kind of transport failure: reqwest's own text is never kept, even
/// `without_url()`, so nothing of the request (the token is in its path) can leak.
fn network_error(e: reqwest::Error) -> TgError {
    let e = e.without_url();
    let text = if e.is_timeout() {
        "Telegram did not answer in time."
    } else if e.is_connect() {
        "Telegram could not be reached."
    } else if e.is_body() || e.is_decode() {
        "The answer from Telegram was cut off."
    } else {
        "The request to Telegram failed."
    };
    TgError::Network(text.into())
}

/// The answer body, read chunk by chunk; past `cap` bytes the read stops with a fixed error
/// (a huge body is never held in memory whole).
async fn read_capped(mut resp: reqwest::Response, cap: usize) -> Result<Vec<u8>, TgError> {
    let mut out = Vec::new();
    while let Some(chunk) = resp.chunk().await.map_err(network_error)? {
        if out.len() + chunk.len() > cap {
            return Err(TgError::Network(
                "The answer from Telegram was too large.".into(),
            ));
        }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

/// An update as Telegram sent it; one whose message has an unexpected shape keeps its id with
/// no message. `None` only without a usable `update_id`.
fn parse_update(raw: Value) -> Option<TgUpdate> {
    let update_id = raw.get("update_id")?.as_i64()?;
    Some(serde_json::from_value::<TgUpdate>(raw).unwrap_or(TgUpdate {
        update_id,
        message: None,
    }))
}
