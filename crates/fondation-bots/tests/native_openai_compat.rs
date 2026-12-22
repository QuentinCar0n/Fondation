//! OpenAI-compatible client (OpenAI and xAI Grok) against a fake vendor on 127.0.0.1.

mod support;

use std::time::{Duration, Instant};

use fondation_bots::NativeVendor;
use fondation_bots::computer::mcp::COMPUTER_USE_SUPPORTED;
use fondation_bots::engine_native::openai_compat::{OpenAiCompatClient, RetryPolicy};
use fondation_bots::engine_native::tools::{Routed, catalog_for, route};
use fondation_bots::engine_native::wire::{
    ConvItem, ModelClient, ModelError, ModelRequest, ReplyBlock, StopKind, ToolCall, ToolOutput,
};
use serde_json::{Value, json};
use support::fake_vendor::{FakeVendor, Reply, broken_vendor, closed_port, fixture};
use tokio_util::sync::CancellationToken;

/// Tools sent to a function vendor: 26, or 10 without computer use (Windows).
const TOOL_COUNT: usize = if COMPUTER_USE_SUPPORTED { 26 } else { 10 };

const KEY: &str = "sk-oa-test";
const XAI_KEY: &str = "xai-test-key-0000";

fn req_for(vendor: NativeVendor, model: &str, conversation: Vec<ConvItem>) -> ModelRequest {
    ModelRequest {
        model: model.into(),
        system: "You are Scout.".into(),
        catalog: catalog_for(vendor),
        conversation,
    }
}

fn hi() -> ModelRequest {
    req_for(
        NativeVendor::Openai,
        "gpt-6.2-sol",
        vec![ConvItem::User("hi".into())],
    )
}

fn openai(base: &str) -> OpenAiCompatClient {
    OpenAiCompatClient::new(
        NativeVendor::Openai,
        base.to_string(),
        KEY.into(),
        CancellationToken::new(),
    )
}

fn fast_retries(max_retries: u32) -> RetryPolicy {
    RetryPolicy {
        max_retries,
        max_wait: Duration::from_secs(60),
        base_delay: Duration::from_millis(5),
    }
}

fn with_finish(reason: &str) -> Value {
    let mut v = fixture("openai_stop");
    v["choices"][0]["finish_reason"] = json!(reason);
    v
}

#[tokio::test]
async fn openai_request_shape() {
    let fake = FakeVendor::start(vec![(200, fixture("openai_stop"), None)]).await;
    openai(&fake.base_url).send(&hi()).await.unwrap();
    let r = &fake.requests.lock()[0];
    assert_eq!(r.path, "/chat/completions");
    assert_eq!(r.headers["authorization"], format!("Bearer {KEY}"));
    assert!(!r.headers.contains_key("x-api-key"));
    assert_eq!(r.body["model"], "gpt-6.2-sol");
    assert_eq!(r.body["max_completion_tokens"], 16000);
    assert!(r.body.get("max_tokens").is_none());
    assert_eq!(r.body["tool_choice"], "auto");
    assert_eq!(
        r.body["messages"],
        json!([
            {"role": "system", "content": "You are Scout."},
            {"role": "user", "content": "hi"}
        ])
    );
    let tools = r.body["tools"].as_array().unwrap();
    // Twelve computer tools, three local tools, two team tools, five proactive tools, four Mail
    // and calendar tools; on Windows (no computer use) the ten that are not the computer's.
    assert_eq!(tools.len(), TOOL_COUNT);
    for t in tools {
        assert_eq!(t["type"], "function");
        assert!(t["function"]["name"].is_string());
        assert!(t["function"]["description"].is_string());
        assert!(t["function"]["parameters"].is_object());
    }
    let names: Vec<_> = tools
        .iter()
        .map(|t| t["function"]["name"].as_str().unwrap())
        .collect();
    assert!(names.contains(&"shell"));
    assert_eq!(names.contains(&"screenshot"), COMPUTER_USE_SUPPORTED);
    assert!(r.body.get("stream").is_none() || r.body["stream"] == false);
    assert!(!r.body.to_string().contains(KEY));
}

#[tokio::test]
async fn xai_uses_same_shape_on_its_base_url() {
    let fake = FakeVendor::start(vec![(200, fixture("xai_stop"), None)]).await;
    let c = OpenAiCompatClient::new(
        NativeVendor::Xai,
        format!("{}/v1/", fake.base_url),
        XAI_KEY.into(),
        CancellationToken::new(),
    );
    let req = req_for(
        NativeVendor::Xai,
        "grok-4.7",
        vec![ConvItem::User("hi".into())],
    );
    let reply = c.send(&req).await.unwrap();
    assert_eq!(reply.stop, StopKind::EndTurn);
    assert_eq!(
        reply.blocks,
        vec![ReplyBlock::Text("Done. The folder has 3 files.".into())]
    );
    let r = &fake.requests.lock()[0];
    assert_eq!(r.path, "/v1/chat/completions");
    assert_eq!(r.headers["authorization"], format!("Bearer {XAI_KEY}"));
    assert_eq!(r.body["model"], "grok-4.7");
    assert!(r.body.get("max_tokens").is_none());
    assert_eq!(r.body["max_completion_tokens"], 16000);
    assert_eq!(r.body["tools"].as_array().unwrap().len(), TOOL_COUNT);
    assert!(!r.body.to_string().contains(XAI_KEY));
}

#[tokio::test]
async fn parses_tool_calls_and_usage() {
    let fake = FakeVendor::start(vec![(200, fixture("openai_tool_calls"), None)]).await;
    let reply = openai(&fake.base_url).send(&hi()).await.unwrap();
    assert_eq!(reply.stop, StopKind::ToolUse);
    assert_eq!(
        reply.blocks,
        vec![
            ReplyBlock::Text("Let me look at the screen first.".into()),
            ReplyBlock::ToolUse(ToolCall {
                id: "call_test_01".into(),
                name: "screenshot".into(),
                input: json!({}),
                toolset: None,
            }),
            ReplyBlock::ToolUse(ToolCall {
                id: "call_test_02".into(),
                name: "shell".into(),
                input: json!({"command": "ls work"}),
                toolset: None,
            }),
        ]
    );
    let u = reply.usage;
    // OpenAI reasoning is already in completion_tokens: not kept apart.
    assert_eq!(
        (u.input, u.cache_read, u.output, u.cache_write, u.reasoning),
        (1000, 200, 300, 0, 0)
    );
    assert_eq!(
        reply.assistant,
        fixture("openai_tool_calls")["choices"][0]["message"]
    );

    let fake = FakeVendor::start(vec![(200, fixture("xai_tool_calls"), None)]).await;
    let c = OpenAiCompatClient::new(
        NativeVendor::Xai,
        format!("{}/v1", fake.base_url),
        XAI_KEY.into(),
        CancellationToken::new(),
    );
    let req = req_for(
        NativeVendor::Xai,
        "grok-4.7",
        vec![ConvItem::User("hi".into())],
    );
    let reply = c.send(&req).await.unwrap();
    assert_eq!(reply.stop, StopKind::ToolUse);
    assert_eq!(reply.blocks.len(), 3);
    let u = reply.usage;
    assert_eq!(
        (u.input, u.cache_read, u.output, u.reasoning),
        (1000, 200, 300, 50)
    );
    // xAI reasoning is billed as output on top of completion_tokens (decision 6).
    assert_eq!(u.billed(NativeVendor::Xai).tokens().output, 350);
}

#[tokio::test]
async fn finish_reasons_map() {
    for (reason, stop) in [
        ("stop", StopKind::EndTurn),
        ("tool_calls", StopKind::ToolUse),
        ("length", StopKind::MaxTokens),
        ("content_filter", StopKind::Refusal(None)),
        ("something_new", StopKind::Other("something_new".into())),
    ] {
        let fake = FakeVendor::start(vec![(200, with_finish(reason), None)]).await;
        let reply = openai(&fake.base_url).send(&hi()).await.unwrap();
        assert_eq!(reply.stop, stop, "{reason}");
    }
    // A refusal message is a refusal even when the reason says stop.
    let mut v = fixture("openai_stop");
    v["choices"][0]["message"] =
        json!({"role": "assistant", "content": null, "refusal": "I can't help with that."});
    let fake = FakeVendor::start(vec![(200, v, None)]).await;
    let reply = openai(&fake.base_url).send(&hi()).await.unwrap();
    assert_eq!(reply.stop, StopKind::Refusal(None));
    assert!(reply.blocks.is_empty());
}

#[tokio::test]
async fn screenshots_follow_tool_messages_as_user_images() {
    let fake = FakeVendor::start(vec![(200, fixture("openai_stop"), None)]).await;
    let assistant = fixture("openai_tool_calls")["choices"][0]["message"].clone();
    let req = req_for(
        NativeVendor::Openai,
        "gpt-6.2-sol",
        vec![
            ConvItem::User("hi".into()),
            ConvItem::Assistant(assistant.clone()),
            ConvItem::ToolResults(vec![
                ToolOutput {
                    call_id: "call_test_01".into(),
                    toolset: None,
                    text: "Screen captured.".into(),
                    image_jpeg_b64: Some("/9j/AAAA".into()),
                    is_error: false,
                },
                ToolOutput {
                    call_id: "call_test_02".into(),
                    toolset: None,
                    text: "exit 0".into(),
                    image_jpeg_b64: None,
                    is_error: false,
                },
            ]),
        ],
    );
    openai(&fake.base_url).send(&req).await.unwrap();
    let body = fake.requests.lock()[0].body.clone();
    let msgs = body["messages"].as_array().unwrap();
    assert_eq!(msgs.len(), 6);
    assert_eq!(msgs[0]["role"], "system");
    assert_eq!(msgs[1], json!({"role": "user", "content": "hi"}));
    // The assistant message goes back as the vendor returned it.
    assert_eq!(msgs[2], assistant);
    assert_eq!(
        msgs[3],
        json!({"role": "tool", "tool_call_id": "call_test_01", "content": "Screen captured."})
    );
    assert_eq!(
        msgs[4],
        json!({"role": "tool", "tool_call_id": "call_test_02", "content": "exit 0"})
    );
    assert_eq!(
        msgs[5],
        json!({"role": "user", "content": [
            {"type": "text", "text": "Screenshots after the tool calls above, in order."},
            {"type": "text", "text": "Screenshot for call call_test_01:"},
            {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,/9j/AAAA"}}
        ]})
    );

    // Without any capture, no user message follows the tool messages.
    let fake = FakeVendor::start(vec![(200, fixture("openai_stop"), None)]).await;
    let req = req_for(
        NativeVendor::Openai,
        "gpt-6.2-sol",
        vec![
            ConvItem::User("hi".into()),
            ConvItem::Assistant(assistant),
            ConvItem::ToolResults(vec![ToolOutput {
                call_id: "call_test_02".into(),
                toolset: None,
                text: "exit 0".into(),
                image_jpeg_b64: None,
                is_error: true,
            }]),
        ],
    );
    openai(&fake.base_url).send(&req).await.unwrap();
    let body = fake.requests.lock()[0].body.clone();
    let msgs = body["messages"].as_array().unwrap();
    assert_eq!(msgs.len(), 4);
    assert_eq!(msgs[3]["role"], "tool");
}

#[tokio::test]
async fn invalid_arguments_become_invalid_input() {
    let mut v = fixture("openai_tool_calls");
    v["choices"][0]["message"]["tool_calls"][0]["function"]["arguments"] = json!("{oops");
    v["choices"][0]["message"]["tool_calls"][1]["function"]["arguments"] = json!("");
    let fake = FakeVendor::start(vec![(200, v, None)]).await;
    let reply = openai(&fake.base_url).send(&hi()).await.unwrap();
    let calls: Vec<&ToolCall> = reply
        .blocks
        .iter()
        .filter_map(|b| match b {
            ReplyBlock::ToolUse(c) => Some(c),
            _ => None,
        })
        .collect();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0].input["__invalid_json"], "{oops");
    // A computer tool passes objects through, so route must refuse the marker itself.
    match route(calls[0]) {
        Routed::Invalid(m) => assert!(m.contains("not valid JSON"), "{m}"),
        other => panic!("{other:?}"),
    }
    // Empty arguments read as no argument.
    assert_eq!(calls[1].input, json!({}));
}

#[tokio::test]
async fn errors_map_and_retry() {
    let fake = FakeVendor::start(vec![(401, fixture("openai_401"), None)]).await;
    let c = openai(&fake.base_url).with_retry(fast_retries(3));
    assert_eq!(
        c.send(&hi()).await.unwrap_err(),
        ModelError::Unauthorized(
            "Incorrect API key provided. You can find your API key in your account settings."
                .into()
        )
    );
    assert_eq!(fake.requests.lock().len(), 1, "401 is not retried");

    let fake = FakeVendor::start(vec![(
        400,
        json!({"error": {"message": "max_completion_tokens is too large", "type": "invalid_request_error"}}),
        None,
    )])
    .await;
    let c = openai(&fake.base_url).with_retry(fast_retries(3));
    assert_eq!(
        c.send(&hi()).await.unwrap_err(),
        ModelError::BadRequest("max_completion_tokens is too large".into())
    );
    assert_eq!(fake.requests.lock().len(), 1, "400 is not retried");

    let fake = FakeVendor::start_replies(vec![
        Reply::new(429, json!({"error": {"message": "slow down"}})).header("retry-after", "0"),
        Reply::new(503, json!({})),
        Reply::new(200, fixture("openai_stop")),
    ])
    .await;
    let c = openai(&fake.base_url).with_retry(fast_retries(3));
    assert_eq!(c.send(&hi()).await.unwrap().stop, StopKind::EndTurn);
    assert_eq!(fake.requests.lock().len(), 3);

    let fake =
        FakeVendor::start_replies(vec![Reply::new(429, json!({})).header("retry-after", "0")])
            .await;
    let c = openai(&fake.base_url).with_retry(fast_retries(3));
    assert_eq!(
        c.send(&hi()).await.unwrap_err(),
        ModelError::RateLimited {
            retry_after_ms: Some(0)
        }
    );
    assert_eq!(fake.requests.lock().len(), 4, "one try and three retries");

    for bad in [
        json!({"not": "a completion"}),
        json!({"choices": []}),
        json!({"choices": [{"message": {"role": "assistant", "tool_calls": [{"type": "function"}]}, "finish_reason": "tool_calls"}]}),
    ] {
        let fake = FakeVendor::start(vec![(200, bad.clone(), None)]).await;
        assert!(
            matches!(
                openai(&fake.base_url)
                    .with_retry(fast_retries(3))
                    .send(&hi())
                    .await,
                Err(ModelError::MaybeBilled(_))
            ),
            "{bad}"
        );
        assert_eq!(fake.requests.lock().len(), 1, "{bad}");
    }

    // The request went out, then the connection closed without an answer.
    let (base, count) = broken_vendor(b"").await;
    assert!(matches!(
        openai(&base).with_retry(fast_retries(3)).send(&hi()).await,
        Err(ModelError::MaybeBilled(_))
    ));
    assert_eq!(count.load(std::sync::atomic::Ordering::SeqCst), 1);
    // Nothing listening: never billed.
    assert!(matches!(
        openai(&closed_port().await)
            .with_retry(fast_retries(0))
            .send(&hi())
            .await,
        Err(ModelError::Transport(_))
    ));
}

#[tokio::test]
async fn cancel_stops_retries_and_slow_answers() {
    let fake =
        FakeVendor::start_replies(vec![Reply::new(429, json!({})).header("retry-after", "30")])
            .await;
    let cancel = CancellationToken::new();
    let c = OpenAiCompatClient::new(
        NativeVendor::Openai,
        fake.base_url.clone(),
        KEY.into(),
        cancel.clone(),
    )
    .with_retry(fast_retries(3));
    let started = Instant::now();
    let canceller = cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(200)).await;
        canceller.cancel();
    });
    assert_eq!(
        c.send(&hi()).await.unwrap_err(),
        ModelError::RateLimited {
            retry_after_ms: Some(30_000)
        }
    );
    assert!(started.elapsed() < Duration::from_secs(5));
    assert_eq!(fake.requests.lock().len(), 1);

    let fake = FakeVendor::start(vec![(
        200,
        fixture("openai_stop"),
        Some(Duration::from_secs(30)),
    )])
    .await;
    let cancel = CancellationToken::new();
    let c = OpenAiCompatClient::new(
        NativeVendor::Openai,
        fake.base_url.clone(),
        KEY.into(),
        cancel.clone(),
    );
    let started = Instant::now();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(200)).await;
        cancel.cancel();
    });
    assert!(matches!(c.send(&hi()).await, Err(ModelError::Transport(_))));
    assert!(started.elapsed() < Duration::from_secs(5));
}

#[tokio::test]
async fn missing_usage_is_charged_an_estimate() {
    let mut reply = fixture("openai_stop");
    reply.as_object_mut().unwrap().remove("usage");
    let fake = FakeVendor::start(vec![(200, reply, None)]).await;
    let r = openai(&fake.base_url).send(&hi()).await.unwrap();
    let sent = fake.requests.lock()[0].body.to_string().len() as u64;
    assert_eq!(r.usage.input, sent / 3);
    assert!(r.usage.input > 0);
    assert_eq!(r.usage.output, 16_000);

    let fake = FakeVendor::start(vec![(200, fixture("openai_stop"), None)]).await;
    let u = openai(&fake.base_url).send(&hi()).await.unwrap().usage;
    assert_eq!((u.input, u.cache_read, u.output), (900, 0, 40));
}

#[tokio::test]
async fn key_and_turn_secrets_never_leak() {
    let echo = format!("Incorrect API key provided: {KEY} (Authorization: Bearer {KEY})");
    let fake = FakeVendor::start(vec![(
        401,
        json!({"error": {"message": echo, "type": "invalid_request_error"}}),
        None,
    )])
    .await;
    let c = openai(&fake.base_url);
    let err = c.send(&hi()).await.unwrap_err();
    let shown = format!("{err} {err:?}");
    assert!(!shown.contains(KEY), "{shown}");
    assert!(shown.contains("[redacted]"), "{shown}");
    let dbg = format!("{c:?}");
    assert!(!dbg.contains(KEY), "{dbg}");
    assert!(dbg.contains("Openai"), "{dbg}");

    let fake = FakeVendor::start(vec![(
        400,
        json!({"error": {"message": "saw hook-secret-123456 in body"}}),
        None,
    )])
    .await;
    let c = openai(&fake.base_url).with_secrets(["hook-secret-123456"]);
    assert_eq!(
        c.send(&hi()).await.unwrap_err(),
        ModelError::BadRequest("saw [redacted] in body".into())
    );
}

#[tokio::test]
async fn redirects_are_refused() {
    let elsewhere = FakeVendor::start(vec![(200, fixture("openai_stop"), None)]).await;
    let fake = FakeVendor::start_replies(vec![Reply::new(302, json!({})).header(
        "location",
        &format!("{}/chat/completions", elsewhere.base_url),
    )])
    .await;
    let err = openai(&fake.base_url)
        .with_retry(fast_retries(3))
        .send(&hi())
        .await
        .unwrap_err();
    assert!(
        matches!(&err, ModelError::BadRequest(m) if m.contains("redirect")),
        "{err:?}"
    );
    assert_eq!(fake.requests.lock().len(), 1);
    assert!(
        elsewhere.requests.lock().is_empty(),
        "the redirect was followed"
    );
}

#[tokio::test]
async fn usage_without_both_counts_is_estimated() {
    for drop in ["prompt_tokens", "completion_tokens"] {
        let mut reply = fixture("openai_stop");
        reply["usage"].as_object_mut().unwrap().remove(drop);
        let fake = FakeVendor::start(vec![(200, reply, None)]).await;
        let u = openai(&fake.base_url).send(&hi()).await.unwrap().usage;
        let sent = fake.requests.lock()[0].body.to_string().len() as u64;
        assert_eq!((u.input, u.output), (sent / 3, 16_000), "{drop}");
    }
}
