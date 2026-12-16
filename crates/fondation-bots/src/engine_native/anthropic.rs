//! Anthropic Messages client of the native engine (plan table "Valeurs fournisseurs").
//!
//! `POST {base}/v1/messages`, not streamed, with `x-api-key`, `anthropic-version: 2026-10-21`
//! and `anthropic-beta: context-management-2025-06-27`. The body asks for adaptive thinking,
//! medium effort, 16 000 output tokens and the `clear_tool_uses_20250919` context edit; the
//! history is never trimmed here and thinking blocks go back unchanged. No `fallbacks` (plan
//! decision 7). 429, 529 and 5xx are retried three times, honoring `retry-after` (60 s at
//! most); a cancelled turn stops at once. The API key is never in an error, a log or `Debug`.

use std::fmt;

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

pub use super::client_common::{
    REQUEST_TIMEOUT, RetryPolicy, parse_retry_after_ms, redact_secret, retry_delay,
};
use super::client_common::{
    estimated_usage, has_counts, http_client, post_json, secret_header, send_with_retries,
    unusable_reply,
};
use super::cost::Usage;
use super::redact::{REDACTED, Redactor};
use super::tools::{anthropic_toolset_entry, to_anthropic_tool};
use super::wire::{
    ConvItem, ModelClient, ModelError, ModelReply, ModelRequest, ReplyBlock, StopKind, ToolCall,
    ToolOutput,
};

pub const ANTHROPIC_VERSION: &str = "2026-10-21";
pub const ANTHROPIC_BETA: &str = "context-management-2025-06-27";
pub const MAX_TOKENS: u32 = 16_000;

/// Anthropic Messages client of one turn. `Debug` never shows the key.
pub struct AnthropicClient {
    http: reqwest::Client,
    base_url: String,
    api_key: String,
    /// Masks the turn's secrets (the key first) in provider texts.
    redactor: Redactor,
    retry: RetryPolicy,
    cancel: CancellationToken,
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
    /// `cancel` is the turn's token: once it fires, the request in flight and any retry wait
    /// are abandoned.
    pub fn new(base_url: String, api_key: String, cancel: CancellationToken) -> Self {
        Self {
            http: http_client(),
            base_url: base_url.trim_end_matches('/').to_string(),
            redactor: Redactor::new([&api_key]),
            api_key,
            retry: RetryPolicy::default(),
            cancel,
        }
    }

    pub fn with_retry(mut self, retry: RetryPolicy) -> Self {
        self.retry = retry;
        self
    }

    /// Also masks the turn's other secrets in provider texts (the key is always masked).
    pub fn with_secrets<I, S>(mut self, secrets: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<str>,
    {
        let mut all: Vec<String> = vec![self.api_key.clone()];
        all.extend(secrets.into_iter().map(|s| s.as_ref().to_string()));
        self.redactor = Redactor::new(all);
        self
    }

    async fn once(&self, body: &Value, model: &str) -> Result<ModelReply, ModelError> {
        let headers = vec![
            ("x-api-key", secret_header(&self.api_key)?),
            (
                "anthropic-version",
                ANTHROPIC_VERSION.parse().expect("static header"),
            ),
            (
                "anthropic-beta",
                ANTHROPIC_BETA.parse().expect("static header"),
            ),
        ];
        let url = format!("{}/v1/messages", self.base_url);
        let v = post_json(&self.http, &url, headers, body, &self.redactor).await?;
        let has_usage = has_counts(&v["usage"], "input_tokens", "output_tokens");
        let mut reply = parse_reply(v).map_err(unusable_reply)?;
        if !has_usage {
            reply.usage = estimated_usage("anthropic", model, body, MAX_TOKENS);
        }
        Ok(reply)
    }
}

#[async_trait]
impl ModelClient for AnthropicClient {
    async fn send(&self, req: &ModelRequest) -> Result<ModelReply, ModelError> {
        let body = request_body(req);
        send_with_retries("anthropic", &self.retry, &self.cancel, || {
            self.once(&body, &req.model)
        })
        .await
    }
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
    fn debug_hides_the_key() {
        let c = AnthropicClient::new(
            "http://127.0.0.1:9/".into(),
            "sk-ant-secret-1234".into(),
            CancellationToken::new(),
        );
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
