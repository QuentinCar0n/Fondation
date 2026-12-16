//! Vendor-neutral conversation types of the native engine: what a model client sends and gets.
//!
//! `Debug` of every type that can hold a capture, typed text, a command, file content, the
//! system prompt or model thinking is written by hand: ids, names, keys and sizes only, so a
//! `{:?}` in a log or a panic message never carries content.

use std::fmt;

use async_trait::async_trait;
use serde_json::Value;

use super::cost::Usage;
use super::tools::ToolCatalog;

/// One tool call of a model reply. `toolset` is `Some("computer")` for a member of Anthropic's
/// `computer_toolset_20260801` (then `name` is the member, like `left_click`).
#[derive(Clone, PartialEq)]
pub struct ToolCall {
    pub id: String,
    pub name: String,
    pub input: Value,
    pub toolset: Option<String>,
}

/// One block of a model reply, in order.
#[derive(Clone, PartialEq)]
pub enum ReplyBlock {
    Text(String),
    /// Anthropic thinking block, sent back unchanged with the assistant message.
    Thinking(Value),
    ToolUse(ToolCall),
}

/// Why the model stopped.
#[derive(Debug, Clone, PartialEq)]
pub enum StopKind {
    EndTurn,
    ToolUse,
    MaxTokens,
    /// The model refused; the category when the vendor gives one. Ends the turn in failure.
    Refusal(Option<String>),
    Other(String),
}

/// A model reply: its blocks, why it stopped, the raw token usage (the ledger bills it with
/// `Usage::billed(vendor)`) and the assistant message as the vendor wants it sent back.
#[derive(Clone, PartialEq)]
pub struct ModelReply {
    pub blocks: Vec<ReplyBlock>,
    pub stop: StopKind,
    pub usage: Usage,
    pub assistant: Value,
}

/// Result of one tool call, sent back in the next request.
#[derive(Clone, PartialEq)]
pub struct ToolOutput {
    pub call_id: String,
    /// Echo of `ToolCall::toolset` (Anthropic needs `"toolset_name":"computer"` back).
    pub toolset: Option<String>,
    pub text: String,
    /// A capture, JPEG in base64, sent to the model only.
    pub image_jpeg_b64: Option<String>,
    pub is_error: bool,
}

/// One item of the conversation of a turn.
#[derive(Clone, PartialEq)]
pub enum ConvItem {
    User(String),
    /// Assistant message as the vendor returned it (`ModelReply::assistant`).
    Assistant(Value),
    ToolResults(Vec<ToolOutput>),
}

/// One request to a model.
#[derive(Clone, PartialEq)]
pub struct ModelRequest {
    pub model: String,
    pub system: String,
    pub catalog: ToolCatalog,
    pub conversation: Vec<ConvItem>,
}

/// Failure of a model request. Messages never carry the API key.
#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum ModelError {
    #[error("unauthorized: {0}")]
    Unauthorized(String),
    #[error("rate limited")]
    RateLimited { retry_after_ms: Option<u64> },
    /// 529 or an overload reply, with the `retry-after` delay in milliseconds when given.
    #[error("overloaded")]
    Overloaded(Option<u64>),
    #[error("bad request: {0}")]
    BadRequest(String),
    #[error("server error {0}")]
    Server(u16),
    #[error("transport error: {0}")]
    Transport(String),
    #[error("decode error: {0}")]
    Decode(String),
    /// The request went out and then failed (a 200 unread or not decoded, the connection cut
    /// or timed out after the send): the vendor may have billed it. Never retried; the loop
    /// charges its estimate.
    #[error("reply lost after the request was sent: {0}")]
    MaybeBilled(String),
}

/// `<n chars>` or `<n bytes>` in a `Debug` output, in place of the content.
pub(crate) struct Size(pub usize, pub &'static str);

impl fmt::Debug for Size {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "<{} {}>", self.0, self.1)
    }
}

pub(crate) fn chars(s: &str) -> Size {
    Size(s.chars().count(), "chars")
}

pub(crate) fn json_bytes(v: &Value) -> Size {
    Size(v.to_string().len(), "bytes")
}

/// Keys of a JSON object (never the values).
pub(crate) fn keys(v: &Value) -> Vec<&str> {
    v.as_object()
        .map(|o| o.keys().map(String::as_str).collect())
        .unwrap_or_default()
}

impl fmt::Debug for ToolCall {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ToolCall")
            .field("id", &self.id)
            .field("name", &self.name)
            .field("toolset", &self.toolset)
            .field("input_keys", &keys(&self.input))
            .finish()
    }
}

impl fmt::Debug for ReplyBlock {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ReplyBlock::Text(t) => f.debug_tuple("Text").field(&chars(t)).finish(),
            ReplyBlock::Thinking(v) => f.debug_tuple("Thinking").field(&json_bytes(v)).finish(),
            ReplyBlock::ToolUse(c) => f.debug_tuple("ToolUse").field(c).finish(),
        }
    }
}

impl fmt::Debug for ModelReply {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ModelReply")
            .field("blocks", &self.blocks)
            .field("stop", &self.stop)
            .field("usage", &self.usage)
            .field("assistant", &json_bytes(&self.assistant))
            .finish()
    }
}

impl fmt::Debug for ToolOutput {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ToolOutput")
            .field("call_id", &self.call_id)
            .field("toolset", &self.toolset)
            .field("is_error", &self.is_error)
            .field("text", &chars(&self.text))
            .field(
                "image",
                &self.image_jpeg_b64.as_ref().map(|i| Size(i.len(), "bytes")),
            )
            .finish()
    }
}

impl fmt::Debug for ConvItem {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ConvItem::User(t) => f.debug_tuple("User").field(&chars(t)).finish(),
            ConvItem::Assistant(v) => f.debug_tuple("Assistant").field(&json_bytes(v)).finish(),
            ConvItem::ToolResults(r) => f.debug_tuple("ToolResults").field(r).finish(),
        }
    }
}

impl fmt::Debug for ModelRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let tools: Vec<&str> = self.catalog.custom.iter().map(|s| s.name).collect();
        f.debug_struct("ModelRequest")
            .field("model", &self.model)
            .field("system", &chars(&self.system))
            .field("tools", &tools)
            .field("anthropic_toolset", &self.catalog.anthropic_toolset)
            .field("conversation", &self.conversation)
            .finish()
    }
}

/// A vendor client (Anthropic, or OpenAI-compatible for OpenAI and xAI).
#[async_trait]
pub trait ModelClient: Send + Sync {
    async fn send(&self, req: &ModelRequest) -> Result<ModelReply, ModelError>;
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine_native::tools::catalog_for;
    use crate::model::NativeVendor;
    use serde_json::json;
    use std::sync::Arc;

    struct Echo;

    #[async_trait]
    impl ModelClient for Echo {
        async fn send(&self, req: &ModelRequest) -> Result<ModelReply, ModelError> {
            match req.conversation.last() {
                Some(ConvItem::User(t)) => Ok(ModelReply {
                    blocks: vec![ReplyBlock::Text(t.clone())],
                    stop: StopKind::EndTurn,
                    usage: Usage {
                        input: 3,
                        ..Default::default()
                    },
                    assistant: json!({"role": "assistant", "content": t}),
                }),
                _ => Err(ModelError::BadRequest("no user message".into())),
            }
        }
    }

    #[tokio::test]
    async fn clients_are_usable_as_trait_objects() {
        let client: Arc<dyn ModelClient> = Arc::new(Echo);
        let mut req = ModelRequest {
            model: "claude-opus-5-5".into(),
            system: "s".into(),
            catalog: catalog_for(NativeVendor::Anthropic),
            conversation: vec![ConvItem::User("hi".into())],
        };
        let reply = client.send(&req).await.unwrap();
        assert_eq!(reply.blocks, vec![ReplyBlock::Text("hi".into())]);
        assert_eq!(reply.stop, StopKind::EndTurn);
        req.conversation.push(ConvItem::ToolResults(vec![]));
        assert_eq!(
            client.send(&req).await.unwrap_err(),
            ModelError::BadRequest("no user message".into())
        );
    }

    #[test]
    fn debug_never_shows_content() {
        const SECRET: &str = "hunter2-secret";
        let call = ToolCall {
            id: "toolu_1".into(),
            name: "type".into(),
            input: json!({"text": SECRET}),
            toolset: Some("computer".into()),
        };
        let out = ToolOutput {
            call_id: "toolu_1".into(),
            toolset: Some("computer".into()),
            text: format!("typed {SECRET}"),
            image_jpeg_b64: Some(format!("AAAA{SECRET}")),
            is_error: false,
        };
        let reply = ModelReply {
            blocks: vec![
                ReplyBlock::Thinking(json!({"type": "thinking", "thinking": SECRET})),
                ReplyBlock::Text(SECRET.into()),
                ReplyBlock::ToolUse(call.clone()),
            ],
            stop: StopKind::ToolUse,
            usage: Usage::default(),
            assistant: json!({"role": "assistant", "content": SECRET}),
        };
        let req = ModelRequest {
            model: "claude-opus-5-5".into(),
            system: SECRET.into(),
            catalog: catalog_for(NativeVendor::Anthropic),
            conversation: vec![
                ConvItem::User(SECRET.into()),
                ConvItem::Assistant(json!({"content": SECRET})),
                ConvItem::ToolResults(vec![out.clone()]),
            ],
        };
        let shown = [
            format!("{call:?}"),
            format!("{out:?}"),
            format!("{reply:?}"),
            format!("{req:?}"),
            format!("{:?}", req.conversation),
            format!("{:?}", reply.blocks),
        ];
        for s in &shown {
            assert!(!s.contains("hunter2"), "{s}");
        }
        assert!(
            shown[0].contains("toolu_1") && shown[0].contains("type") && shown[0].contains("text")
        );
        assert!(
            shown[1].contains("bytes") && shown[1].contains("chars"),
            "{}",
            shown[1]
        );
        assert!(shown[3].contains("claude-opus-5-5"), "{}", shown[3]);
    }

    #[test]
    fn errors_read_without_secrets() {
        assert_eq!(ModelError::Server(503).to_string(), "server error 503");
        assert_eq!(
            ModelError::RateLimited {
                retry_after_ms: Some(1000)
            }
            .to_string(),
            "rate limited"
        );
    }
}
