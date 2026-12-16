//! Vendor-neutral conversation types of the native engine: what a model client sends and gets.

use async_trait::async_trait;
use serde_json::Value;

use super::cost::Usage;
use super::tools::ToolCatalog;

/// One tool call of a model reply. `toolset` is `Some("computer")` for a member of Anthropic's
/// `computer_toolset_20260801` (then `name` is the member, like `left_click`).
#[derive(Debug, Clone, PartialEq)]
pub struct ToolCall {
    pub id: String,
    pub name: String,
    pub input: Value,
    pub toolset: Option<String>,
}

/// One block of a model reply, in order.
#[derive(Debug, Clone, PartialEq)]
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
#[derive(Debug, Clone, PartialEq)]
pub struct ModelReply {
    pub blocks: Vec<ReplyBlock>,
    pub stop: StopKind,
    pub usage: Usage,
    pub assistant: Value,
}

/// Result of one tool call, sent back in the next request.
#[derive(Debug, Clone, PartialEq)]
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
#[derive(Debug, Clone, PartialEq)]
pub enum ConvItem {
    User(String),
    /// Assistant message as the vendor returned it (`ModelReply::assistant`).
    Assistant(Value),
    ToolResults(Vec<ToolOutput>),
}

/// One request to a model.
#[derive(Debug, Clone, PartialEq)]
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
