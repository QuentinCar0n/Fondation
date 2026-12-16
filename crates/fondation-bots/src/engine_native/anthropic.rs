//! Anthropic Messages client of the native engine (plan table "Valeurs fournisseurs").
//!
//! `POST {base}/v1/messages`, not streamed, with `x-api-key`, `anthropic-version: 2026-10-21`
//! and `anthropic-beta: context-management-2025-06-27`. The body asks for adaptive thinking,
//! medium effort, 16 000 output tokens and the `clear_tool_uses_20250919` context edit; the
//! history is never trimmed here and thinking blocks go back unchanged. No `fallbacks` (plan
//! decision 7). 429, 529 and 5xx are retried three times, honoring `retry-after` (60 s at
//! most); a cancelled turn stops at once. The API key is never in an error, a log or `Debug`.

use std::fmt;
use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

use super::cost::Usage;
use super::tools::{anthropic_toolset_entry, to_anthropic_tool};
use super::wire::{
    ConvItem, ModelClient, ModelError, ModelReply, ModelRequest, ReplyBlock, StopKind, ToolCall,
    ToolOutput,
};

pub const ANTHROPIC_VERSION: &str = "2026-10-21";
pub const ANTHROPIC_BETA: &str = "context-management-2025-06-27";
pub const MAX_TOKENS: u32 = 16_000;
/// Whole-request timeout (a long thinking turn can take minutes).
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(600);
/// Longest provider message kept in an error, after redaction.
const MAX_ERROR_CHARS: usize = 300;
const REDACTED: &str = "[redacted]";

/// Retries of 429, 529 and 5xx answers (plan decision 10).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RetryPolicy {
    pub max_retries: u32,
    /// Cap of any wait, `retry-after` included.
    pub max_wait: Duration,
    /// First wait without `retry-after`; doubled at each retry.
    pub base_delay: Duration,
}

impl Default for RetryPolicy {
    fn default() -> Self {
        Self {
            max_retries: 3,
            max_wait: Duration::from_secs(60),
            base_delay: Duration::from_secs(1),
        }
    }
}

/// Anthropic Messages client. `Debug` never shows the key.
pub struct AnthropicClient {
    http: reqwest::Client,
    base_url: String,
    api_key: String,
    retry: RetryPolicy,
    cancel: Option<CancellationToken>,
}

impl fmt::Debug for AnthropicClient {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AnthropicClient")
            .field("base_url", &self.base_url)
            .field("api_key", &REDACTED)
            .field("retry", &self.retry)
            .finish()
    }
}

impl AnthropicClient {
    /// `base_url` comes from `engine_native::base_url` (the test override is gated there).
    pub fn new(base_url: String, api_key: String) -> Self {
        let http = reqwest::Client::builder()
            .timeout(REQUEST_TIMEOUT)
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());
        Self {
            http,
            base_url: base_url.trim_end_matches('/').to_string(),
            api_key,
            retry: RetryPolicy::default(),
            cancel: None,
        }
    }

    pub fn with_retry(mut self, retry: RetryPolicy) -> Self {
        self.retry = retry;
        self
    }

    /// The turn's token: a cancelled turn abandons the request in flight and any retry wait.
    pub fn with_cancel(mut self, cancel: CancellationToken) -> Self {
        self.cancel = Some(cancel);
        self
    }

    fn redact(&self, text: &str) -> String {
        redact_secret(text, &self.api_key)
    }

    async fn once(&self, body: &Value) -> Result<ModelReply, ModelError> {
        let resp = self
            .http
            .post(format!("{}/v1/messages", self.base_url))
            .header("x-api-key", &self.api_key)
            .header("anthropic-version", ANTHROPIC_VERSION)
            .header("anthropic-beta", ANTHROPIC_BETA)
            .header("content-type", "application/json")
            .json(body)
            .send()
            .await
            .map_err(|e| ModelError::Transport(self.redact(&e.without_url().to_string())))?;
        let status = resp.status().as_u16();
        let retry_after_ms = resp
            .headers()
            .get("retry-after")
            .and_then(|v| v.to_str().ok())
            .and_then(parse_retry_after_ms);
        let text = resp
            .text()
            .await
            .map_err(|e| ModelError::Transport(self.redact(&e.without_url().to_string())))?;
        if status == 200 {
            let v: Value = serde_json::from_str(&text)
                .map_err(|_| ModelError::Decode("the reply is not JSON".into()))?;
            return parse_reply(v);
        }
        let message = || {
            let m = serde_json::from_str::<Value>(&text)
                .ok()
                .and_then(|v| v["error"]["message"].as_str().map(str::to_string))
                .unwrap_or_else(|| format!("HTTP {status}"));
            self.redact(&m)
        };
        Err(match status {
            401 | 403 => ModelError::Unauthorized(message()),
            429 => ModelError::RateLimited { retry_after_ms },
            529 => ModelError::Overloaded(retry_after_ms),
            500..=599 => ModelError::Server(status),
            _ => ModelError::BadRequest(message()),
        })
    }

    async fn cancellable<T>(&self, fut: impl Future<Output = T>) -> Option<T> {
        match &self.cancel {
            Some(c) => tokio::select! {
                _ = c.cancelled() => None,
                v = fut => Some(v),
            },
            None => Some(fut.await),
        }
    }
}

#[async_trait]
impl ModelClient for AnthropicClient {
    async fn send(&self, req: &ModelRequest) -> Result<ModelReply, ModelError> {
        let body = request_body(req);
        let mut attempt = 0;
        loop {
            let result = self
                .cancellable(self.once(&body))
                .await
                .unwrap_or_else(|| Err(ModelError::Transport("turn cancelled".into())));
            let err = match result {
                Ok(reply) => return Ok(reply),
                Err(e) if is_retryable(&e) && attempt < self.retry.max_retries => e,
                Err(e) => return Err(e),
            };
            let delay = retry_delay(&err, attempt, &self.retry);
            tracing::warn!(
                vendor = "anthropic",
                attempt = attempt + 1,
                delay_ms = delay.as_millis() as u64,
                error = %err,
                "bot_model_retry"
            );
            if self.cancellable(tokio::time::sleep(delay)).await.is_none() {
                return Err(err);
            }
            attempt += 1;
        }
    }
}

fn is_retryable(e: &ModelError) -> bool {
    matches!(
        e,
        ModelError::RateLimited { .. } | ModelError::Overloaded(_) | ModelError::Server(_)
    )
}

/// `retry-after` when the vendor gave it, else `base_delay` doubled per attempt; never more
/// than `max_wait`.
pub fn retry_delay(err: &ModelError, attempt: u32, policy: &RetryPolicy) -> Duration {
    let hinted = match err {
        ModelError::RateLimited { retry_after_ms } | ModelError::Overloaded(retry_after_ms) => {
            *retry_after_ms
        }
        _ => None,
    };
    let delay = match hinted {
        Some(ms) => Duration::from_millis(ms),
        None => policy
            .base_delay
            .saturating_mul(2u32.saturating_pow(attempt.min(16))),
    };
    delay.min(policy.max_wait)
}

/// `retry-after` in seconds (integer or decimal) to milliseconds; an HTTP date is ignored.
pub fn parse_retry_after_ms(v: &str) -> Option<u64> {
    let secs: f64 = v.trim().parse().ok()?;
    (secs.is_finite() && secs >= 0.0).then(|| (secs * 1000.0).round() as u64)
}

/// Masks the key and anything shaped like an API key (`sk-...`) in a provider text, then
/// truncates it. Provider error bodies can echo request headers.
///
/// TODO(Task 4): use `engine_native::redact::Redactor` once it lands (base64, percent-encoded
/// and wrapped forms of the key).
pub fn redact_secret(text: &str, key: &str) -> String {
    let mut out = if key.len() >= 4 {
        text.replace(key, REDACTED)
    } else {
        text.to_string()
    };
    // Any `sk-` token of 8 characters or more.
    let mut masked = String::with_capacity(out.len());
    let mut rest = out.as_str();
    while let Some(at) = rest.find("sk-") {
        masked.push_str(&rest[..at]);
        let tail = &rest[at..];
        let len = tail
            .char_indices()
            .find(|(_, c)| !(c.is_ascii_alphanumeric() || *c == '-' || *c == '_'))
            .map(|(i, _)| i)
            .unwrap_or(tail.len());
        if len >= 8 + 3 {
            masked.push_str(REDACTED);
        } else {
            masked.push_str(&tail[..len]);
        }
        rest = &tail[len..];
    }
    masked.push_str(rest);
    out = masked;
    if out.chars().count() > MAX_ERROR_CHARS {
        out = out.chars().take(MAX_ERROR_CHARS).collect::<String>() + "...";
    }
    out
}

/// The Messages request body of a turn's conversation.
pub fn request_body(req: &ModelRequest) -> Value {
    let mut tools = Vec::new();
    if req.catalog.anthropic_toolset {
        tools.push(anthropic_toolset_entry());
    }
    tools.extend(req.catalog.custom.iter().map(to_anthropic_tool));
    let messages: Vec<Value> = req.conversation.iter().map(message).collect();
    json!({
        "model": req.model,
        "max_tokens": MAX_TOKENS,
        "system": [{ "type": "text", "text": req.system, "cache_control": { "type": "ephemeral" } }],
        "tools": tools,
        "messages": messages,
        "thinking": { "type": "adaptive" },
        "output_config": { "effort": "medium" },
        "context_management": { "edits": [{ "type": "clear_tool_uses_20250919" }] },
    })
}

fn message(item: &ConvItem) -> Value {
    match item {
        ConvItem::User(text) => json!({
            "role": "user",
            "content": [{ "type": "text", "text": text }],
        }),
        // Sent back as the vendor returned it: a full message, or its content blocks.
        ConvItem::Assistant(v) if v.get("role").is_some() => v.clone(),
        ConvItem::Assistant(v) => json!({ "role": "assistant", "content": v }),
        ConvItem::ToolResults(outputs) => json!({
            "role": "user",
            "content": outputs.iter().map(tool_result).collect::<Vec<_>>(),
        }),
    }
}

fn tool_result(o: &ToolOutput) -> Value {
    let mut content = vec![json!({ "type": "text", "text": o.text })];
    if let Some(data) = &o.image_jpeg_b64 {
        content.push(json!({
            "type": "image",
            "source": { "type": "base64", "media_type": "image/jpeg", "data": data },
        }));
    }
    let mut block = json!({
        "type": "tool_result",
        "tool_use_id": o.call_id,
        "content": content,
        "is_error": o.is_error,
    });
    if let Some(t) = &o.toolset {
        block["toolset_name"] = json!(t);
    }
    block
}

/// A Messages reply to blocks, stop reason, usage and the assistant message to send back.
pub fn parse_reply(v: Value) -> Result<ModelReply, ModelError> {
    if v["type"] != "message" {
        return Err(ModelError::Decode("the reply is not a message".into()));
    }
    let content = v["content"]
        .as_array()
        .ok_or_else(|| ModelError::Decode("the reply has no content".into()))?;
    let mut blocks = Vec::new();
    for b in content {
        match b["type"].as_str() {
            Some("text") => blocks.push(ReplyBlock::Text(
                b["text"].as_str().unwrap_or_default().to_string(),
            )),
            Some("thinking") | Some("redacted_thinking") => {
                blocks.push(ReplyBlock::Thinking(b.clone()))
            }
            Some("tool_use") => {
                let id = b["id"].as_str();
                let name = b["name"].as_str();
                let (Some(id), Some(name)) = (id, name) else {
                    return Err(ModelError::Decode(
                        "a tool_use block has no id or name".into(),
                    ));
                };
                blocks.push(ReplyBlock::ToolUse(ToolCall {
                    id: id.to_string(),
                    name: name.to_string(),
                    input: b.get("input").cloned().unwrap_or_else(|| json!({})),
                    toolset: b["toolset_name"].as_str().map(str::to_string),
                }));
            }
            _ => {}
        }
    }
    let stop = match v["stop_reason"].as_str() {
        Some("end_turn") | Some("stop_sequence") => StopKind::EndTurn,
        Some("tool_use") => StopKind::ToolUse,
        Some("max_tokens") => StopKind::MaxTokens,
        Some("refusal") => {
            StopKind::Refusal(v["stop_details"]["category"].as_str().map(str::to_string))
        }
        Some(other) => StopKind::Other(other.to_string()),
        None => StopKind::Other("none".into()),
    };
    let u = &v["usage"];
    let n = |k: &str| u[k].as_u64().unwrap_or(0);
    let usage = Usage {
        input: n("input_tokens"),
        output: n("output_tokens"),
        cache_read: n("cache_read_input_tokens"),
        cache_write: n("cache_creation_input_tokens"),
        reasoning: 0,
    };
    let assistant = json!({ "role": "assistant", "content": v["content"].clone() });
    Ok(ModelReply {
        blocks,
        stop,
        usage,
        assistant,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retry_after_parses_seconds() {
        assert_eq!(parse_retry_after_ms("7"), Some(7000));
        assert_eq!(parse_retry_after_ms(" 1.5 "), Some(1500));
        assert_eq!(parse_retry_after_ms("0"), Some(0));
        assert_eq!(parse_retry_after_ms("-1"), None);
        assert_eq!(parse_retry_after_ms("Wed, 21 Oct 2026 07:28:00 GMT"), None);
    }

    #[test]
    fn retry_delay_honors_the_hint_and_the_cap() {
        let p = RetryPolicy::default();
        let rl = |ms| ModelError::RateLimited {
            retry_after_ms: Some(ms),
        };
        assert_eq!(retry_delay(&rl(7000), 0, &p), Duration::from_secs(7));
        assert_eq!(retry_delay(&rl(120_000), 0, &p), Duration::from_secs(60));
        assert_eq!(
            retry_delay(&ModelError::Overloaded(Some(90_000)), 1, &p),
            Duration::from_secs(60)
        );
        assert_eq!(
            retry_delay(&ModelError::Server(500), 0, &p),
            Duration::from_secs(1)
        );
        assert_eq!(
            retry_delay(&ModelError::Server(500), 2, &p),
            Duration::from_secs(4)
        );
        assert_eq!(
            retry_delay(&ModelError::Server(500), 30, &p),
            Duration::from_secs(60)
        );
        assert!(is_retryable(&ModelError::Server(502)));
        assert!(is_retryable(&ModelError::Overloaded(None)));
        assert!(!is_retryable(&ModelError::Unauthorized("x".into())));
        assert!(!is_retryable(&ModelError::BadRequest("x".into())));
        assert!(!is_retryable(&ModelError::Transport("x".into())));
    }

    #[test]
    fn redaction_masks_the_key_and_key_shapes() {
        let key = "sk-ant-api03-abcdefghij";
        assert_eq!(
            redact_secret(&format!("bad key {key}!"), key),
            "bad key [redacted]!"
        );
        assert_eq!(
            redact_secret("Bearer sk-proj-0123456789abc rest", "other"),
            "Bearer [redacted] rest"
        );
        assert_eq!(redact_secret("task-list", key), "task-list");
        assert_eq!(redact_secret("sk-short", key), "sk-short");
        let long = "x".repeat(1000);
        assert_eq!(
            redact_secret(&long, key).chars().count(),
            MAX_ERROR_CHARS + 3
        );
    }

    #[test]
    fn debug_hides_the_key() {
        let c = AnthropicClient::new("http://127.0.0.1:9/".into(), "sk-ant-secret-1234".into());
        let shown = format!("{c:?}");
        assert!(!shown.contains("sk-ant-secret"), "{shown}");
        assert!(shown.contains("http://127.0.0.1:9"), "{shown}");
    }

    #[test]
    fn unknown_reply_shapes_are_decode_errors() {
        assert!(matches!(
            parse_reply(json!({"type": "error"})),
            Err(ModelError::Decode(_))
        ));
        assert!(matches!(
            parse_reply(json!({"type": "message"})),
            Err(ModelError::Decode(_))
        ));
        let r = parse_reply(json!({
            "type": "message",
            "content": [{"type": "server_tool_use", "id": "x"}],
            "stop_reason": "pause_turn"
        }))
        .unwrap();
        assert!(r.blocks.is_empty());
        assert_eq!(r.stop, StopKind::Other("pause_turn".into()));
    }
}
