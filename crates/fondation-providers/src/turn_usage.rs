//! Tokens and cost a provider reports for one turn, read from its own stream:
//!
//! - Claude Code stream-json: the final `result` event carries the turn's `usage`,
//!   `total_cost_usd` and `modelUsage`. A turn stopped before its result still has the
//!   `message.usage` of each assistant message (deduplicated by message id).
//! - Codex app-server: `thread/tokenUsage/updated` notifications (`tokenUsage.last` per model
//!   response, added up over the turn), and the older `token_count` event shape.
//! - ACP: the `session/prompt` answer may carry `usage` (camelCase counters).
//!
//! The daemon adds each report to the turn's usage ledger row.

use std::collections::HashMap;

use serde_json::Value;

/// Tokens and cost of a turn (or of one attempt of it).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct TurnUsage {
    /// Fresh input tokens (not served from the prompt cache).
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    /// Reasoning tokens, already part of `output_tokens`.
    pub reasoning_tokens: u64,
    /// Cost the provider itself reported (Claude `total_cost_usd`), 0 when it does not say.
    pub cost_usd: f64,
    /// Model the provider says answered, when it says so.
    pub model: Option<String>,
}

impl TurnUsage {
    pub fn is_empty(&self) -> bool {
        self.input_tokens == 0
            && self.output_tokens == 0
            && self.cache_read_tokens == 0
            && self.cache_write_tokens == 0
            && self.cost_usd == 0.0
    }

    fn add(&mut self, o: &TurnUsage) {
        self.input_tokens += o.input_tokens;
        self.output_tokens += o.output_tokens;
        self.cache_read_tokens += o.cache_read_tokens;
        self.cache_write_tokens += o.cache_write_tokens;
        self.reasoning_tokens += o.reasoning_tokens;
        self.cost_usd += o.cost_usd;
        if o.model.is_some() {
            self.model.clone_from(&o.model);
        }
    }
}

fn n(v: &Value, k: &str) -> u64 {
    v.get(k).and_then(Value::as_u64).unwrap_or(0)
}

/// Anthropic `usage` object (`input_tokens`, `cache_read_input_tokens`...).
fn claude_counts(u: &Value) -> TurnUsage {
    TurnUsage {
        input_tokens: n(u, "input_tokens"),
        output_tokens: n(u, "output_tokens"),
        cache_read_tokens: n(u, "cache_read_input_tokens"),
        cache_write_tokens: n(u, "cache_creation_input_tokens"),
        ..Default::default()
    }
}

/// Follows a Claude Code stream-json turn and gives its usage at the end.
#[derive(Debug, Default)]
pub struct ClaudeUsageTracker {
    /// `message.usage` of each assistant message, by message id (blocks repeat the id).
    messages: HashMap<String, TurnUsage>,
    order: Vec<String>,
    result: Option<TurnUsage>,
    last_model: Option<String>,
}

impl ClaudeUsageTracker {
    pub fn observe(&mut self, line: &Value) {
        match line.get("type").and_then(Value::as_str) {
            Some("assistant") => {
                let Some(msg) = line.get("message") else {
                    return;
                };
                let model = msg
                    .get("model")
                    .and_then(Value::as_str)
                    .filter(|m| !m.is_empty() && *m != "<synthetic>")
                    .map(str::to_string);
                if model.is_some() {
                    self.last_model.clone_from(&model);
                }
                let Some(u) = msg.get("usage").filter(|u| u.is_object()) else {
                    return;
                };
                let id = msg
                    .get("id")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("#{}", self.order.len()));
                let mut counts = claude_counts(u);
                counts.model = model;
                if !self.messages.contains_key(&id) {
                    self.order.push(id.clone());
                }
                // Later lines of the same message carry the final counters.
                self.messages.insert(id, counts);
            }
            Some("result") => {
                let mut total = line.get("usage").map(claude_counts).unwrap_or_default();
                total.cost_usd = line
                    .get("total_cost_usd")
                    .and_then(Value::as_f64)
                    .unwrap_or(0.0);
                // `modelUsage`: the model with the largest cost (or output) answered the turn.
                if let Some(models) = line.get("modelUsage").and_then(Value::as_object) {
                    total.model = models
                        .iter()
                        .max_by(|a, b| {
                            let key = |v: &Value| {
                                (
                                    v.get("costUSD").and_then(Value::as_f64).unwrap_or(0.0),
                                    n(v, "outputTokens"),
                                )
                            };
                            let (ca, oa) = key(a.1);
                            let (cb, ob) = key(b.1);
                            ca.total_cmp(&cb).then(oa.cmp(&ob))
                        })
                        .map(|(k, _)| k.clone());
                }
                if total.model.is_none() {
                    total.model.clone_from(&self.last_model);
                }
                self.result = Some(total);
            }
            _ => {}
        }
    }

    /// The turn's usage: the `result` totals, or the sum of the assistant messages seen when
    /// the turn ended without a result (interrupted, crashed). `None` when nothing is known.
    pub fn finish(self) -> Option<TurnUsage> {
        let usage = match self.result {
            Some(r) if !r.is_empty() => r,
            _ => {
                let mut sum = TurnUsage::default();
                for id in &self.order {
                    if let Some(u) = self.messages.get(id) {
                        sum.add(u);
                    }
                }
                sum
            }
        };
        (!usage.is_empty()).then_some(usage)
    }
}

/// OpenAI-style counters where `input` includes the cached part.
fn openai_counts(input: u64, cached: u64, output: u64, reasoning: u64) -> TurnUsage {
    let cached = cached.min(input);
    TurnUsage {
        input_tokens: input - cached,
        output_tokens: output,
        cache_read_tokens: cached,
        reasoning_tokens: reasoning,
        ..Default::default()
    }
}

/// Usage of one Codex model response from an app-server message, if it carries one:
/// `thread/tokenUsage/updated` (`params.tokenUsage.last`, camelCase) or a `token_count` event
/// (`info.last_token_usage`, snake_case).
pub fn codex_usage(msg: &Value) -> Option<TurnUsage> {
    if msg.get("method").and_then(Value::as_str) == Some("thread/tokenUsage/updated") {
        let last = msg.pointer("/params/tokenUsage/last")?;
        let u = openai_counts(
            n(last, "inputTokens"),
            n(last, "cachedInputTokens"),
            n(last, "outputTokens"),
            n(last, "reasoningOutputTokens"),
        );
        return (!u.is_empty()).then_some(u);
    }
    let event = msg
        .pointer("/params/msg")
        .or_else(|| msg.get("payload"))
        .filter(|e| e.get("type").and_then(Value::as_str) == Some("token_count"))?;
    let last = event.pointer("/info/last_token_usage")?;
    let u = openai_counts(
        n(last, "input_tokens"),
        n(last, "cached_input_tokens"),
        n(last, "output_tokens"),
        n(last, "reasoning_output_tokens"),
    );
    (!u.is_empty()).then_some(u)
}

/// Usage in an ACP `session/prompt` answer (`result.usage`), if the agent sends it.
pub fn acp_usage(answer: &Value) -> Option<TurnUsage> {
    let u = answer.pointer("/result/usage")?;
    let usage = TurnUsage {
        input_tokens: n(u, "inputTokens"),
        output_tokens: n(u, "outputTokens"),
        cache_read_tokens: n(u, "cachedReadTokens"),
        cache_write_tokens: n(u, "cachedWriteTokens"),
        reasoning_tokens: n(u, "thoughtTokens"),
        ..Default::default()
    };
    (!usage.is_empty()).then_some(usage)
}

/// Adds Codex reports over a turn. A server that sends both shapes for the same response
/// (`thread/tokenUsage/updated` and the legacy `token_count` event) is counted from the first.
#[derive(Debug, Default)]
pub struct CodexUsageTracker {
    v2: TurnUsage,
    legacy: TurnUsage,
}

impl CodexUsageTracker {
    pub fn observe(&mut self, msg: &Value) {
        if let Some(u) = codex_usage(msg) {
            let v2 = msg.get("method").and_then(Value::as_str) == Some("thread/tokenUsage/updated");
            if v2 {
                self.v2.add(&u);
            } else {
                self.legacy.add(&u);
            }
        }
    }

    pub fn finish(self) -> Option<TurnUsage> {
        let total = if self.v2.is_empty() {
            self.legacy
        } else {
            self.v2
        };
        (!total.is_empty()).then_some(total)
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn claude_result_gives_tokens_cost_and_model() {
        let mut t = ClaudeUsageTracker::default();
        t.observe(&json!({"type": "assistant", "message": {"id": "m1",
            "model": "claude-opus-5-5",
            "usage": {"input_tokens": 3, "output_tokens": 10}}}));
        t.observe(&json!({"type": "result", "subtype": "success",
            "usage": {"input_tokens": 12, "output_tokens": 340,
                "cache_read_input_tokens": 20000, "cache_creation_input_tokens": 1500},
            "total_cost_usd": 0.0421,
            "modelUsage": {
                "claude-haiku-4-5": {"costUSD": 0.001, "outputTokens": 20},
                "claude-opus-5-5": {"costUSD": 0.0411, "outputTokens": 320}}}));
        let u = t.finish().expect("usage");
        assert_eq!(u.input_tokens, 12);
        assert_eq!(u.output_tokens, 340);
        assert_eq!(u.cache_read_tokens, 20_000);
        assert_eq!(u.cache_write_tokens, 1_500);
        assert!((u.cost_usd - 0.0421).abs() < 1e-9);
        assert_eq!(u.model.as_deref(), Some("claude-opus-5-5"));
    }

    #[test]
    fn claude_without_result_sums_assistant_messages_once() {
        let mut t = ClaudeUsageTracker::default();
        let line = |id: &str, out: u64| {
            json!({"type": "assistant", "message": {"id": id, "model": "claude-sonnet-4-5",
                "usage": {"input_tokens": 5, "output_tokens": out,
                    "cache_read_input_tokens": 100}}})
        };
        t.observe(&line("m1", 1));
        t.observe(&line("m1", 7));
        t.observe(&line("m2", 3));
        let u = t.finish().expect("usage");
        assert_eq!((u.input_tokens, u.output_tokens), (10, 10));
        assert_eq!(u.cache_read_tokens, 200);
        assert_eq!(u.model.as_deref(), Some("claude-sonnet-4-5"));
        assert!(ClaudeUsageTracker::default().finish().is_none());
    }

    #[test]
    fn codex_token_usage_adds_up_over_the_turn() {
        let mut t = CodexUsageTracker::default();
        t.observe(
            &json!({"method": "thread/tokenUsage/updated", "params": {"tokenUsage": {
            "last": {"inputTokens": 1000, "cachedInputTokens": 800, "outputTokens": 50,
                "reasoningOutputTokens": 20},
            "total": {"inputTokens": 1000}}}}),
        );
        t.observe(
            &json!({"method": "thread/tokenUsage/updated", "params": {"tokenUsage": {
            "last": {"inputTokens": 300, "cachedInputTokens": 100, "outputTokens": 30}}}}),
        );
        // The same responses as legacy events: not counted again.
        t.observe(
            &json!({"method": "codex/event/token_count", "params": {"msg": {
            "type": "token_count", "info": {"last_token_usage": {"input_tokens": 300,
                "cached_input_tokens": 100, "output_tokens": 30}}}}}),
        );
        let u = t.finish().expect("usage");
        assert_eq!(u.input_tokens, 400);
        assert_eq!(u.cache_read_tokens, 900);
        assert_eq!(u.output_tokens, 80);
        assert_eq!(u.reasoning_tokens, 20);

        let mut legacy = CodexUsageTracker::default();
        legacy.observe(
            &json!({"method": "codex/event/token_count", "params": {"msg": {
            "type": "token_count", "info": {"last_token_usage": {"input_tokens": 300,
                "cached_input_tokens": 100, "output_tokens": 30}}}}}),
        );
        assert_eq!(legacy.finish().map(|u| u.input_tokens), Some(200));
    }

    #[test]
    fn acp_prompt_answer_usage() {
        let u = acp_usage(&json!({"id": 3, "result": {"stopReason": "end_turn",
            "usage": {"inputTokens": 9, "outputTokens": 4, "cachedReadTokens": 2}}}))
        .expect("usage");
        assert_eq!(
            (u.input_tokens, u.output_tokens, u.cache_read_tokens),
            (9, 4, 2)
        );
        assert!(acp_usage(&json!({"id": 3, "result": {"stopReason": "end_turn"}})).is_none());
    }
}
