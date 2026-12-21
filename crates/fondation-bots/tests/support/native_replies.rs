//! Builders of scripted model replies for the native engine tests.

use fondation_bots::engine_native::cost::Usage;
use fondation_bots::engine_native::wire::{ModelError, ModelReply, ReplyBlock, StopKind, ToolCall};
use serde_json::{Value, json};

pub fn text(t: &str) -> ReplyBlock {
    ReplyBlock::Text(t.into())
}

pub fn member(id: &str, name: &str, input: Value) -> ReplyBlock {
    ReplyBlock::ToolUse(ToolCall {
        id: id.into(),
        name: name.into(),
        input,
        toolset: Some("computer".into()),
    })
}

pub fn custom(id: &str, name: &str, input: Value) -> ReplyBlock {
    ReplyBlock::ToolUse(ToolCall {
        id: id.into(),
        name: name.into(),
        input,
        toolset: None,
    })
}

pub fn reply_with(blocks: Vec<ReplyBlock>, stop: StopKind, input_tokens: u64) -> ModelReply {
    ModelReply {
        blocks,
        stop,
        usage: Usage {
            input: input_tokens,
            output: 10,
            ..Usage::default()
        },
        assistant: json!({ "role": "assistant", "content": "..." }),
    }
}

pub fn reply(blocks: Vec<ReplyBlock>, stop: StopKind) -> ModelReply {
    reply_with(blocks, stop, 100)
}

pub fn tool_reply(blocks: Vec<ReplyBlock>) -> Result<ModelReply, ModelError> {
    Ok(reply(blocks, StopKind::ToolUse))
}

pub fn end_reply(t: &str) -> Result<ModelReply, ModelError> {
    Ok(reply(vec![text(t)], StopKind::EndTurn))
}
