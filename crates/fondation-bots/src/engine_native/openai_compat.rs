//! OpenAI-compatible Chat Completions client of the native engine, for OpenAI and xAI Grok
//! (plan table "Valeurs fournisseurs").
//!
//! `POST {base}/chat/completions`, not streamed, with `Authorization: Bearer`. The body has the
//! system prompt as the first message, the twelve computer tools and the three local tools as
//! functions, `tool_choice: "auto"` and `max_completion_tokens: 16000` (never `max_tokens`).
//! Chat Completions takes no image in a tool message, so the captures of a batch follow its
//! tool messages in one user message, each after a label with its call id (plan decision 11).
//! Retries, cancellation, redaction, the refused redirects and the usage estimate are those of
//! the Anthropic client (`client_common`). The API key is never in an error, a log or `Debug`.

use std::fmt;

use async_trait::async_trait;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

pub use super::client_common::{REQUEST_TIMEOUT, RetryPolicy};
use super::client_common::{
    estimated_usage, has_counts, http_client, post_json, secret_header, send_with_retries,
    unusable_reply,
};
use super::cost::Usage;
use super::redact::{REDACTED, Redactor};
use super::tools::{INVALID_JSON_KEY, to_openai_tool};
use super::wire::{
    ConvItem, ModelClient, ModelError, ModelReply, ModelRequest, ReplyBlock, StopKind, ToolCall,
    ToolOutput,
};
use crate::model::NativeVendor;

pub const MAX_COMPLETION_TOKENS: u32 = 16_000;
/// Text of the user message that carries the captures of a batch of tool calls.
pub const SCREENSHOTS_TEXT: &str = "Screenshots after the tool calls above, in order.";

/// Chat Completions client of one turn for OpenAI or xAI. `Debug` never shows the key.
pub struct OpenAiCompatClient {
    vendor: NativeVendor,
    http: reqwest::Client,
    base_url: String,
    api_key: String,
    /// Masks the turn's secrets (the key first) in provider texts.
    redactor: Redactor,
    retry: RetryPolicy,
    cancel: CancellationToken,
}

impl fmt::Debug for OpenAiCompatClient {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OpenAiCompatClient")
            .field("vendor", &self.vendor)
            .field("base_url", &self.base_url)
            .field("api_key", &REDACTED)
            .field("retry", &self.retry)
            .finish()
    }
}

impl OpenAiCompatClient {
    /// `vendor` is `Openai` or `Xai`; `base_url` comes from `engine_native::base_url` (it
    /// already ends in `/v1`; the test override is gated there). `cancel` is the turn's token:
    /// once it fires, the request in flight and any retry wait are abandoned.
    pub fn new(
        vendor: NativeVendor,
        base_url: String,
        api_key: String,
        cancel: CancellationToken,
    ) -> Self {
        Self {
            vendor,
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
        let headers = vec![(
            "authorization",
            secret_header(&format!("Bearer {}", self.api_key))?,
        )];
        let url = format!("{}/chat/completions", self.base_url);
        let v = post_json(&self.http, &url, headers, body, &self.redactor).await?;
        let has_usage = has_counts(&v["usage"], "prompt_tokens", "completion_tokens");
        let mut reply = parse_reply(v, self.vendor).map_err(unusable_reply)?;
        if !has_usage {
            reply.usage = estimated_usage(self.vendor.slug(), model, body, MAX_COMPLETION_TOKENS);
        }
        Ok(reply)
    }
}

#[async_trait]
impl ModelClient for OpenAiCompatClient {
    async fn send(&self, req: &ModelRequest) -> Result<ModelReply, ModelError> {
        let body = request_body(req);
        send_with_retries(self.vendor.slug(), &self.retry, &self.cancel, || {
            self.once(&body, &req.model)
        })
        .await
    }
}

/// The Chat Completions request body of a turn's conversation.
pub fn request_body(req: &ModelRequest) -> Value {
    let tools: Vec<Value> = req.catalog.custom.iter().map(to_openai_tool).collect();
    let mut messages = vec![json!({ "role": "system", "content": req.system })];
    for item in &req.conversation {
        push_messages(&mut messages, item);
    }
    json!({
        "model": req.model,
        "messages": messages,
        "tools": tools,
        "tool_choice": "auto",
        "max_completion_tokens": MAX_COMPLETION_TOKENS,
    })
}

fn push_messages(out: &mut Vec<Value>, item: &ConvItem) {
    match item {
        ConvItem::User(text) => out.push(json!({ "role": "user", "content": text })),
        // Sent back as the vendor returned it (`choices[0].message`).
        ConvItem::Assistant(v) if v.get("role").is_some() => out.push(v.clone()),
        ConvItem::Assistant(v) => out.push(json!({ "role": "assistant", "content": v })),
        ConvItem::ToolResults(outputs) => {
            out.extend(outputs.iter().map(tool_message));
            // Each capture follows a label with its call id.
            let images: Vec<Value> = outputs
                .iter()
                .filter_map(|o| o.image_jpeg_b64.as_deref().map(|data| (&o.call_id, data)))
                .flat_map(|(id, data)| {
                    [
                        json!({ "type": "text", "text": format!("Screenshot for call {id}:") }),
                        json!({
                            "type": "image_url",
                            "image_url": { "url": format!("data:image/jpeg;base64,{data}") },
                        }),
                    ]
                })
                .collect();
            if !images.is_empty() {
                let mut content = vec![json!({ "type": "text", "text": SCREENSHOTS_TEXT })];
                content.extend(images);
                out.push(json!({ "role": "user", "content": content }));
            }
        }
    }
}

fn tool_message(o: &ToolOutput) -> Value {
    json!({ "role": "tool", "tool_call_id": o.call_id, "content": o.text })
}

/// The `arguments` string of a function call to the tool input. Text that is not JSON becomes
/// `{"__invalid_json": text}`, which `tools::route` refuses; an empty string is no argument.
fn arguments(raw: &Value) -> Value {
    match raw {
        Value::String(s) if s.trim().is_empty() => json!({}),
        Value::String(s) => {
            serde_json::from_str(s).unwrap_or_else(|_| json!({ INVALID_JSON_KEY: s }))
        }
        Value::Null => json!({}),
        // Some compatible servers send the object itself.
        other => other.clone(),
    }
}

/// A Chat Completions reply to blocks, stop reason, usage and the assistant message to send
/// back. xAI reasoning tokens are kept apart (billed as output, decision 6); OpenAI's are
/// already in `completion_tokens`.
pub fn parse_reply(v: Value, vendor: NativeVendor) -> Result<ModelReply, ModelError> {
    let choice = v["choices"]
        .as_array()
        .and_then(|c| c.first())
        .ok_or_else(|| ModelError::Decode("the reply has no choice".into()))?;
    let message = &choice["message"];
    if !message.is_object() {
        return Err(ModelError::Decode("the choice has no message".into()));
    }
    let mut blocks = Vec::new();
    if let Some(text) = message["content"].as_str().filter(|t| !t.is_empty()) {
        blocks.push(ReplyBlock::Text(text.to_string()));
    }
    for call in message["tool_calls"].as_array().into_iter().flatten() {
        let id = call["id"].as_str();
        let name = call["function"]["name"].as_str();
        let (Some(id), Some(name)) = (id, name) else {
            return Err(ModelError::Decode(
                "a tool call has no id or function name".into(),
            ));
        };
        blocks.push(ReplyBlock::ToolUse(ToolCall {
            id: id.to_string(),
            name: name.to_string(),
            input: arguments(&call["function"]["arguments"]),
            toolset: None,
        }));
    }
    let refused = message["refusal"].as_str().is_some_and(|r| !r.is_empty());
    let stop = match choice["finish_reason"].as_str() {
        _ if refused => StopKind::Refusal(None),
        Some("stop") => StopKind::EndTurn,
        Some("tool_calls") | Some("function_call") => StopKind::ToolUse,
        Some("length") => StopKind::MaxTokens,
        Some("content_filter") => StopKind::Refusal(None),
        Some(other) => StopKind::Other(other.to_string()),
        None => StopKind::Other("none".into()),
    };
    let u = &v["usage"];
    let cached = u["prompt_tokens_details"]["cached_tokens"]
        .as_u64()
        .unwrap_or(0);
    let reasoning = match vendor {
        NativeVendor::Xai => u["completion_tokens_details"]["reasoning_tokens"]
            .as_u64()
            .unwrap_or(0),
        NativeVendor::Openai | NativeVendor::Anthropic => 0,
    };
    let usage = Usage {
        input: u["prompt_tokens"]
            .as_u64()
            .unwrap_or(0)
            .saturating_sub(cached),
        output: u["completion_tokens"].as_u64().unwrap_or(0),
        cache_read: cached,
        cache_write: 0,
        reasoning,
    };
    Ok(ModelReply {
        blocks,
        stop,
        usage,
        assistant: message.clone(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn debug_hides_the_key() {
        let c = OpenAiCompatClient::new(
            NativeVendor::Xai,
            "http://127.0.0.1:9/v1/".into(),
            "xai-secret-1234".into(),
            CancellationToken::new(),
        );
        let shown = format!("{c:?}");
        assert!(!shown.contains("xai-secret"), "{shown}");
        assert!(shown.contains("http://127.0.0.1:9/v1\""), "{shown}");
        assert!(shown.contains("Xai"), "{shown}");
    }

    #[test]
    fn arguments_never_panic() {
        assert_eq!(arguments(&json!("{\"a\":1}")), json!({"a": 1}));
        assert_eq!(arguments(&json!("  ")), json!({}));
        assert_eq!(arguments(&Value::Null), json!({}));
        assert_eq!(arguments(&json!({"a": 1})), json!({"a": 1}));
        assert_eq!(
            arguments(&json!("{\"a\":")),
            json!({ INVALID_JSON_KEY: "{\"a\":" })
        );
    }

    #[test]
    fn usage_never_underflows() {
        let r = parse_reply(
            json!({
                "choices": [{"message": {"role": "assistant", "content": "x"}, "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 10, "completion_tokens": 1,
                          "prompt_tokens_details": {"cached_tokens": 50}}
            }),
            NativeVendor::Openai,
        )
        .unwrap();
        assert_eq!((r.usage.input, r.usage.cache_read), (0, 50));
    }
}
