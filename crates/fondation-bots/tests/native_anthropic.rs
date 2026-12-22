//! Anthropic Messages client against a fake vendor on 127.0.0.1 (no real call).

mod support;

use std::time::{Duration, Instant};

use fondation_bots::NativeVendor;
use fondation_bots::computer::mcp::COMPUTER_USE_SUPPORTED;
use fondation_bots::engine_native::anthropic::{AnthropicClient, RetryPolicy};
use fondation_bots::engine_native::tools::catalog_for;
use fondation_bots::engine_native::wire::{
    ConvItem, ModelClient, ModelError, ModelRequest, ReplyBlock, StopKind, ToolCall, ToolOutput,
};
use serde_json::json;
use support::fake_vendor::{FakeVendor, Reply, broken_vendor, closed_port, fixture};
use tokio_util::sync::CancellationToken;

const KEY: &str = "sk-ant-test-0000";

fn req_with(conversation: Vec<ConvItem>) -> ModelRequest {
    ModelRequest {
        model: "claude-opus-5-5".into(),
        system: "You are Scout.".into(),
        catalog: catalog_for(NativeVendor::Anthropic),
        conversation,
    }
}

fn hi() -> ModelRequest {
    req_with(vec![ConvItem::User("hi".into())])
}

fn fast_retries(max_retries: u32) -> RetryPolicy {
    RetryPolicy {
        max_retries,
        max_wait: Duration::from_secs(60),
        base_delay: Duration::from_millis(5),
    }
}

/// The request on the wire; on Windows without the computer toolset and its tools.
#[tokio::test]
async fn sends_documented_request_shape() {
    let fake = FakeVendor::start(vec![(200, fixture("anthropic_end_turn"), None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
    c.send(&hi()).await.unwrap();
    let r = &fake.requests.lock()[0];
    assert_eq!(r.path, "/v1/messages");
    assert_eq!(r.headers["x-api-key"], KEY);
    assert_eq!(r.headers["anthropic-version"], "2026-10-21");
    assert_eq!(r.headers["anthropic-beta"], "context-management-2025-06-27");
    assert!(!r.headers.contains_key("authorization"));
    let tools = r.body["tools"].as_array().unwrap();
    let local = [
        "shell",
        "read_file",
        "write_file",
        "bot_list",
        "bot_send",
        "loop_add",
        "loop_list",
        "loop_done",
        "loop_snooze",
        "memory_suggest",
    ];
    let named = if COMPUTER_USE_SUPPORTED {
        assert_eq!(tools[0]["type"], "computer_toolset_20260801");
        assert!(tools[0].get("name").is_none());
        assert_eq!(tools[0]["configs"]["zoom"]["enabled"], false);
        assert_eq!(tools[0]["configs"]["hold_key"]["enabled"], false);
        assert_eq!(tools[0]["configs"].as_object().unwrap().len(), 8);
        &tools[1..]
    } else {
        assert!(tools.iter().all(|t| t.get("type").is_none()), "{tools:?}");
        &tools[..]
    };
    let names: Vec<_> = named.iter().map(|t| t["name"].as_str().unwrap()).collect();
    if COMPUTER_USE_SUPPORTED {
        let computer = [
            "ax_tree",
            "app_list",
            "ax_press",
            "ax_set_value",
            "app_open",
            "window_focus",
        ];
        let data = [
            "mail_list",
            "mail_read",
            "calendar_events",
            "reminders_list",
        ];
        assert_eq!(names, [&computer[..], &local[..], &data[..]].concat());
    } else {
        assert_eq!(names, local);
    }
    assert!(named[0]["input_schema"].is_object() && named[0]["description"].is_string());
    assert_eq!(r.body["model"], "claude-opus-5-5");
    assert_eq!(r.body["max_tokens"], 16000);
    assert_eq!(r.body["thinking"], json!({"type": "adaptive"}));
    assert_eq!(r.body["output_config"], json!({"effort": "medium"}));
    assert_eq!(
        r.body["context_management"],
        json!({"edits": [{"type": "clear_tool_uses_20250919"}]})
    );
    assert_eq!(
        r.body["system"],
        json!([{"type": "text", "text": "You are Scout.", "cache_control": {"type": "ephemeral"}}])
    );
    assert_eq!(
        r.body["messages"],
        json!([{"role": "user", "content": [{"type": "text", "text": "hi"}]}])
    );
    assert!(r.body.get("stream").is_none() || r.body["stream"] == false);
    assert!(r.body.get("fallbacks").is_none());
    assert!(!r.body.to_string().contains(KEY));
}

#[tokio::test]
async fn parses_toolset_calls_thinking_and_usage() {
    let fake = FakeVendor::start(vec![(200, fixture("anthropic_tool_use"), None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
    let reply = c.send(&hi()).await.unwrap();
    assert_eq!(reply.stop, StopKind::ToolUse);
    assert_eq!(reply.blocks.len(), 5);
    let content = fixture("anthropic_tool_use")["content"].clone();
    assert_eq!(reply.blocks[0], ReplyBlock::Thinking(content[0].clone()));
    assert_eq!(
        reply.blocks[1],
        ReplyBlock::Text("Let me look at the screen first.".into())
    );
    assert_eq!(
        reply.blocks[2],
        ReplyBlock::ToolUse(ToolCall {
            id: "toolu_test_01".into(),
            name: "screenshot".into(),
            input: json!({}),
            toolset: Some("computer".into()),
        })
    );
    assert_eq!(
        reply.blocks[3],
        ReplyBlock::ToolUse(ToolCall {
            id: "toolu_test_02".into(),
            name: "left_click".into(),
            input: json!({"coordinate": [640, 400]}),
            toolset: Some("computer".into()),
        })
    );
    assert_eq!(
        reply.blocks[4],
        ReplyBlock::ToolUse(ToolCall {
            id: "toolu_test_03".into(),
            name: "shell".into(),
            input: json!({"command": "ls work"}),
            toolset: None,
        })
    );
    let u = reply.usage;
    assert_eq!(
        (u.input, u.output, u.cache_read, u.cache_write, u.reasoning),
        (2100, 310, 1800, 250, 0)
    );
    assert_eq!(
        reply.assistant,
        json!({"role": "assistant", "content": content})
    );
}

#[tokio::test]
async fn tool_results_echo_toolset_name_and_image() {
    let fake = FakeVendor::start(vec![(200, fixture("anthropic_end_turn"), None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
    let content = fixture("anthropic_tool_use")["content"].clone();
    let req = req_with(vec![
        ConvItem::User("hi".into()),
        ConvItem::Assistant(content.clone()),
        ConvItem::ToolResults(vec![
            ToolOutput {
                call_id: "toolu_test_01".into(),
                toolset: Some("computer".into()),
                text: "Screen captured.".into(),
                image_jpeg_b64: Some("/9j/AAAA".into()),
                is_error: false,
            },
            ToolOutput {
                call_id: "toolu_test_03".into(),
                toolset: None,
                text: "exit 0".into(),
                image_jpeg_b64: None,
                is_error: false,
            },
        ]),
    ]);
    c.send(&req).await.unwrap();
    let body = fake.requests.lock()[0].body.clone();
    let msgs = body["messages"].as_array().unwrap();
    assert_eq!(msgs.len(), 3);
    // The assistant turn goes back unchanged, thinking signature included.
    assert_eq!(msgs[1], json!({"role": "assistant", "content": content}));
    let last = &msgs[2];
    assert_eq!(last["role"], "user");
    let b0 = &last["content"][0];
    assert_eq!(b0["type"], "tool_result");
    assert_eq!(b0["tool_use_id"], "toolu_test_01");
    assert_eq!(b0["toolset_name"], "computer");
    assert_eq!(b0["is_error"], false);
    assert_eq!(
        b0["content"][0],
        json!({"type": "text", "text": "Screen captured."})
    );
    assert_eq!(
        b0["content"][1],
        json!({"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": "/9j/AAAA"}})
    );
    let b1 = &last["content"][1];
    assert_eq!(b1["tool_use_id"], "toolu_test_03");
    assert!(b1.get("toolset_name").is_none());
    assert_eq!(b1["content"].as_array().unwrap().len(), 1);

    // A full assistant message (ModelReply::assistant) goes back unchanged too.
    let full = json!({"role": "assistant", "content": content});
    c.send(&req_with(vec![
        ConvItem::User("hi".into()),
        ConvItem::Assistant(full.clone()),
    ]))
    .await
    .unwrap();
    assert_eq!(fake.requests.lock()[1].body["messages"][1], full);
}

#[tokio::test]
async fn refusal_and_errors_map() {
    let fake = FakeVendor::start(vec![(200, fixture("anthropic_refusal"), None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
    assert_eq!(
        c.send(&hi()).await.unwrap().stop,
        StopKind::Refusal(Some("cyber".into()))
    );

    let fake = FakeVendor::start(vec![(401, fixture("anthropic_401"), None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new())
        .with_retry(fast_retries(3));
    assert!(matches!(
        c.send(&hi()).await,
        Err(ModelError::Unauthorized(_))
    ));
    assert_eq!(fake.requests.lock().len(), 1, "401 is not retried");

    let fake = FakeVendor::start(vec![(403, fixture("anthropic_401"), None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
    assert!(matches!(
        c.send(&hi()).await,
        Err(ModelError::Unauthorized(_))
    ));

    let fake = FakeVendor::start(vec![(529, fixture("anthropic_529"), None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new())
        .with_retry(fast_retries(0));
    assert!(matches!(
        c.send(&hi()).await,
        Err(ModelError::Overloaded(None))
    ));

    let fake = FakeVendor::start_replies(vec![
        Reply::new(
            429,
            json!({"type": "error", "error": {"type": "rate_limit_error", "message": "slow down"}}),
        )
        .header("retry-after", "7"),
    ])
    .await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new())
        .with_retry(fast_retries(0));
    assert_eq!(
        c.send(&hi()).await.unwrap_err(),
        ModelError::RateLimited {
            retry_after_ms: Some(7000)
        }
    );

    let fake = FakeVendor::start(vec![(503, json!({}), None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new())
        .with_retry(fast_retries(0));
    assert_eq!(c.send(&hi()).await.unwrap_err(), ModelError::Server(503));

    let fake = FakeVendor::start(vec![(
        400,
        json!({"type": "error", "error": {"type": "invalid_request_error", "message": "max_tokens: too large"}}),
        None,
    )])
    .await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
    assert_eq!(
        c.send(&hi()).await.unwrap_err(),
        ModelError::BadRequest("max_tokens: too large".into())
    );
    assert_eq!(fake.requests.lock().len(), 1, "400 is not retried");

    // A 200 the client cannot read may still be billed by the vendor.
    let fake = FakeVendor::start(vec![(200, json!({"not": "a message"}), None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new())
        .with_retry(fast_retries(3));
    assert!(matches!(
        c.send(&hi()).await,
        Err(ModelError::MaybeBilled(_))
    ));
    assert_eq!(
        fake.requests.lock().len(),
        1,
        "a maybe billed request is not retried"
    );
}

#[tokio::test]
async fn failures_after_the_request_went_out_may_be_billed() {
    let cases: [(&[u8], &str); 3] = [
        // 200 whose body is cut short.
        (
            b"HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 500\r\n\r\n{\"type\":",
            "cut body",
        ),
        // 200 that is not JSON.
        (
            b"HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\ncontent-length: 9\r\n\r\nnot json!",
            "not JSON",
        ),
        // The request was read, then the connection closed without an answer.
        (b"", "no answer"),
    ];
    for (answer, what) in cases {
        let (base, count) = broken_vendor(answer).await;
        let c = AnthropicClient::new(base, KEY.into(), CancellationToken::new())
            .with_retry(fast_retries(3));
        let err = c.send(&hi()).await.unwrap_err();
        assert!(matches!(err, ModelError::MaybeBilled(_)), "{what}: {err:?}");
        assert!(!format!("{err} {err:?}").contains(KEY), "{what}");
        assert_eq!(count.load(std::sync::atomic::Ordering::SeqCst), 1, "{what}");
    }
    // Nothing listening: the request never left, nothing is billed.
    let c = AnthropicClient::new(closed_port().await, KEY.into(), CancellationToken::new())
        .with_retry(fast_retries(0));
    assert!(matches!(c.send(&hi()).await, Err(ModelError::Transport(_))));
}

#[tokio::test]
async fn retries_429_529_and_5xx_then_succeeds() {
    let fake = FakeVendor::start_replies(vec![
        Reply::new(529, fixture("anthropic_529")),
        Reply::new(429, json!({})).header("retry-after", "0"),
        Reply::new(500, json!({})),
        Reply::new(200, fixture("anthropic_end_turn")),
    ])
    .await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new())
        .with_retry(fast_retries(3));
    let reply = c.send(&hi()).await.unwrap();
    assert_eq!(reply.stop, StopKind::EndTurn);
    assert_eq!(fake.requests.lock().len(), 4);
}

#[tokio::test]
async fn gives_up_after_three_retries() {
    let fake =
        FakeVendor::start_replies(vec![Reply::new(429, json!({})).header("retry-after", "0")])
            .await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new())
        .with_retry(fast_retries(3));
    assert_eq!(
        c.send(&hi()).await.unwrap_err(),
        ModelError::RateLimited {
            retry_after_ms: Some(0)
        }
    );
    assert_eq!(fake.requests.lock().len(), 4, "one try and three retries");
}

#[tokio::test]
async fn cancel_stops_retries_at_once() {
    let fake =
        FakeVendor::start_replies(vec![Reply::new(429, json!({})).header("retry-after", "30")])
            .await;
    let cancel = CancellationToken::new();
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), cancel.clone())
        .with_retry(fast_retries(3));
    let started = Instant::now();
    let canceller = tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(200)).await;
        cancel.cancel();
    });
    let err = c.send(&hi()).await.unwrap_err();
    canceller.await.unwrap();
    assert_eq!(
        err,
        ModelError::RateLimited {
            retry_after_ms: Some(30_000)
        }
    );
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "{:?}",
        started.elapsed()
    );
    assert_eq!(fake.requests.lock().len(), 1);

    // A slow answer is abandoned once the turn is cancelled.
    let fake = FakeVendor::start(vec![(
        200,
        fixture("anthropic_end_turn"),
        Some(Duration::from_secs(30)),
    )])
    .await;
    let cancel = CancellationToken::new();
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), cancel.clone());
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
    let mut reply = fixture("anthropic_end_turn");
    reply.as_object_mut().unwrap().remove("usage");
    let fake = FakeVendor::start(vec![(200, reply, None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
    let r = c.send(&hi()).await.unwrap();
    let sent = fake.requests.lock()[0].body.to_string().len() as u64;
    assert_eq!(r.usage.input, sent / 3);
    assert!(r.usage.input > 0);
    assert_eq!(r.usage.output, 16_000);
    // A reply with usage keeps its numbers.
    let fake = FakeVendor::start(vec![(200, fixture("anthropic_end_turn"), None)]).await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
    let u = c.send(&hi()).await.unwrap().usage;
    assert_eq!((u.input, u.output, u.cache_write), (1200, 40, 900));
}

#[tokio::test]
async fn turn_secrets_are_redacted_too() {
    let fake = FakeVendor::start(vec![(
        400,
        json!({"type": "error", "error": {"type": "invalid_request_error", "message": "saw hook-secret-123456 in body"}}),
        None,
    )])
    .await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new())
        .with_secrets(["hook-secret-123456"]);
    assert_eq!(
        c.send(&hi()).await.unwrap_err(),
        ModelError::BadRequest("saw [redacted] in body".into())
    );
}

#[tokio::test]
async fn key_never_leaks_in_errors_or_debug() {
    // A vendor that echoes the request headers in its error body.
    let echo = format!("invalid x-api-key: {KEY} (Authorization: Bearer {KEY})");
    let fake = FakeVendor::start(vec![(
        401,
        json!({"type": "error", "error": {"type": "authentication_error", "message": echo}}),
        None,
    )])
    .await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
    let err = c.send(&hi()).await.unwrap_err();
    let shown = format!("{err} {err:?}");
    assert!(!shown.contains(KEY), "{shown}");
    assert!(!shown.contains("sk-ant-test"), "{shown}");
    assert!(shown.contains("[redacted]"), "{shown}");
    let dbg = format!("{c:?}");
    assert!(!dbg.contains(KEY), "{dbg}");

    let fake = FakeVendor::start(vec![(
        400,
        json!({"type": "error", "error": {"type": "invalid_request_error", "message": format!("bad header x-api-key={KEY}")}}),
        None,
    )])
    .await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
    let shown = c.send(&hi()).await.unwrap_err().to_string();
    assert!(!shown.contains(KEY), "{shown}");
}

#[tokio::test]
async fn redirects_are_refused_so_the_key_stays_home() {
    // reqwest drops Authorization on a redirect but would resend x-api-key.
    let elsewhere = FakeVendor::start(vec![(200, fixture("anthropic_end_turn"), None)]).await;
    let fake = FakeVendor::start_replies(vec![
        Reply::new(307, json!({}))
            .header("location", &format!("{}/v1/messages", elsewhere.base_url)),
    ])
    .await;
    let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new())
        .with_retry(fast_retries(3));
    let err = c.send(&hi()).await.unwrap_err();
    assert!(
        matches!(&err, ModelError::BadRequest(m) if m.contains("redirect")),
        "{err:?}"
    );
    assert_eq!(fake.requests.lock().len(), 1, "a redirect is not retried");
    assert!(
        elsewhere.requests.lock().is_empty(),
        "the redirect was followed"
    );
}

#[tokio::test]
async fn usage_without_both_counts_is_estimated() {
    for drop in ["input_tokens", "output_tokens"] {
        let mut reply = fixture("anthropic_end_turn");
        reply["usage"].as_object_mut().unwrap().remove(drop);
        let fake = FakeVendor::start(vec![(200, reply, None)]).await;
        let c = AnthropicClient::new(fake.base_url.clone(), KEY.into(), CancellationToken::new());
        let u = c.send(&hi()).await.unwrap().usage;
        let sent = fake.requests.lock()[0].body.to_string().len() as u64;
        assert_eq!((u.input, u.output), (sent / 3, 16_000), "{drop}");
    }
}
