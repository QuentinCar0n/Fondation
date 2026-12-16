//! `TelegramApi` (P3 Task 3) against the fake Bot API server on 127.0.0.1.

mod support;

use fondation_bots::channels::telegram_api::{TelegramApi, TgError};
use serde_json::json;
use support::fake_telegram::FakeTelegram;
use support::fake_vendor::{FakeVendor, Reply};
use tokio::net::TcpListener;

#[tokio::test]
async fn get_updates_sends_offset_timeout_and_allowed_updates() {
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "T0K3N".into());
    let id = tg.push_text(7, "private", "hello");
    let ups = api.get_updates(None, 1).await.unwrap();
    assert_eq!(ups[0].update_id, id);
    let msg = ups[0].message.as_ref().unwrap();
    assert_eq!(msg.text.as_deref(), Some("hello"));
    assert_eq!(msg.chat.kind, "private");
    assert_eq!(msg.from.as_ref().unwrap().id, 7);
    let call = &tg.get_updates_calls()[0];
    assert_eq!(call["timeout"], 1);
    assert_eq!(call["limit"], 100);
    assert_eq!(call["allowed_updates"], json!(["message"]));
    assert!(call.get("offset").is_none(), "no offset sent when None");

    // An offset confirms the older updates, which are never returned again.
    let next = tg.push_text(7, "private", "again");
    let ups = api.get_updates(Some(id + 1), 1).await.unwrap();
    assert_eq!(ups.len(), 1);
    assert_eq!(ups[0].update_id, next);
    assert_eq!(tg.get_updates_calls()[1]["offset"], id + 1);
}

#[tokio::test]
async fn negative_offset_keeps_only_the_last_update() {
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "T0K3N".into());
    tg.push_text(7, "private", "old 1");
    tg.push_text(7, "private", "old 2");
    let last = tg.push_text(7, "private", "last");
    let ups = api.get_updates(Some(-1), 0).await.unwrap();
    assert_eq!(ups.len(), 1);
    assert_eq!(ups[0].update_id, last);
}

#[tokio::test]
async fn empty_queue_long_polls_then_returns_nothing() {
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "T0K3N".into());
    let started = std::time::Instant::now();
    let ups = api.get_updates(None, 1).await.unwrap();
    assert!(ups.is_empty());
    assert!(started.elapsed() >= std::time::Duration::from_millis(900));
}

#[tokio::test]
async fn photo_and_unknown_fields_parse_without_text() {
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "T0K3N".into());
    let photo = tg.push_photo(7);
    let group = tg.push_text(7, "group", "hi all");
    let ups = api.get_updates(None, 0).await.unwrap();
    assert_eq!(ups.len(), 2);
    assert_eq!(ups[0].update_id, photo);
    assert_eq!(ups[0].message.as_ref().unwrap().text, None);
    assert_eq!(ups[1].update_id, group);
    assert_eq!(ups[1].message.as_ref().unwrap().chat.kind, "group");
}

#[tokio::test]
async fn malformed_update_keeps_its_id_so_the_cursor_moves_on() {
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "T0K3N".into());
    let bad = tg.push_raw(json!({"message": {"message_id": "not a number", "chat": 5}}));
    let good = tg.push_text(7, "private", "fine");
    let ups = api.get_updates(None, 0).await.unwrap();
    assert_eq!(ups.len(), 2);
    assert_eq!(ups[0].update_id, bad);
    assert!(ups[0].message.is_none());
    assert_eq!(ups[1].update_id, good);
    assert_eq!(
        ups[1].message.as_ref().unwrap().text.as_deref(),
        Some("fine")
    );
}

#[tokio::test]
async fn get_me_and_send_message() {
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "T0K3N".into());
    let me = api.get_me().await.unwrap();
    assert_eq!(me.username.as_deref(), Some("fake_bot"));
    api.send_message(7, "report *not* markdown").await.unwrap();
    assert_eq!(tg.sent(), vec![(7, "report *not* markdown".to_string())]);
    let body = tg.last_body("sendMessage").unwrap();
    assert!(body.get("parse_mode").is_none(), "plain text only");

    // The fake enforces the Bot API limits, which checks the splitting upstream.
    let err = api.send_message(7, "").await.unwrap_err();
    assert!(matches!(err, TgError::Api { code: 400, .. }), "{err:?}");
    let too_long = "\u{1F600}".repeat(2049); // 4098 UTF-16 units
    let err = api.send_message(7, &too_long).await.unwrap_err();
    assert!(matches!(err, TgError::Api { code: 400, .. }), "{err:?}");
    assert_eq!(tg.sent().len(), 1);
}

#[tokio::test]
async fn unauthorized_conflict_and_rate_limit_map_to_errors() {
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "T0K3N".into());

    tg.fail_next(
        "getMe",
        401,
        json!({"ok": false, "error_code": 401, "description": "Unauthorized"}),
    );
    assert_eq!(api.get_me().await.unwrap_err(), TgError::Unauthorized);

    let webhook = "Conflict: can't use getUpdates method while webhook is active";
    tg.fail_next(
        "getUpdates",
        409,
        json!({"ok": false, "error_code": 409, "description": webhook}),
    );
    assert_eq!(
        api.get_updates(None, 0).await.unwrap_err(),
        TgError::Conflict(webhook.into())
    );

    tg.fail_next(
        "sendMessage",
        429,
        json!({"ok": false, "error_code": 429, "description": "Too Many Requests",
               "parameters": {"retry_after": 3}}),
    );
    assert_eq!(
        api.send_message(7, "hi").await.unwrap_err(),
        TgError::RateLimited {
            retry_after_secs: 3
        }
    );

    tg.fail_next(
        "sendMessage",
        400,
        json!({"ok": false, "error_code": 400, "description": "Bad Request: chat not found"}),
    );
    assert_eq!(
        api.send_message(7, "hi").await.unwrap_err(),
        TgError::Api {
            code: 400,
            description: "Bad Request: chat not found".into()
        }
    );
    // The failures are spent: the next calls succeed.
    api.get_me().await.unwrap();
    api.send_message(7, "hi").await.unwrap();
}

#[tokio::test]
async fn wrong_token_is_unauthorized() {
    // Telegram answers 404 to a token it does not know at all.
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "OTHER".into());
    assert_eq!(api.get_me().await.unwrap_err(), TgError::Unauthorized);
}

#[tokio::test]
async fn network_error_never_contains_token() {
    let closed = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", closed.local_addr().unwrap());
    drop(closed);
    let err = TelegramApi::new(&url, "SECRET123:ABC".into())
        .get_me()
        .await
        .unwrap_err();
    assert!(matches!(err, TgError::Network(_)));
    assert!(!err.to_string().contains("SECRET123"));
    assert!(!format!("{err:?}").contains("SECRET123"));
    assert!(!err.to_string().contains("ABC"));
}

#[tokio::test]
async fn api_error_text_never_contains_token() {
    let tg = FakeTelegram::start("SECRET123:ABCDEF").await;
    let api = TelegramApi::new(&tg.url, "SECRET123:ABCDEF".into());
    tg.fail_next(
        "getMe",
        400,
        json!({"ok": false, "error_code": 400,
               "description": "Bad Request: /botSECRET123:ABCDEF/getMe and ABCDEF"}),
    );
    let err = api.get_me().await.unwrap_err();
    assert!(matches!(err, TgError::Api { code: 400, .. }), "{err:?}");
    for text in [err.to_string(), format!("{err:?}")] {
        assert!(!text.contains("SECRET123"), "{text}");
        assert!(!text.contains("ABCDEF"), "{text}");
    }
    tg.fail_next(
        "getUpdates",
        409,
        json!({"ok": false, "error_code": 409, "description": "Conflict SECRET123:ABCDEF"}),
    );
    let err = api.get_updates(None, 0).await.unwrap_err();
    assert!(!format!("{err} {err:?}").contains("ABCDEF"));
}

#[tokio::test]
async fn debug_never_shows_the_token() {
    let api = TelegramApi::new("https://api.telegram.org", "SECRET123:ABCDEF".into());
    let text = format!("{api:?}");
    assert!(!text.contains("SECRET123"), "{text}");
    assert!(!text.contains("ABCDEF"), "{text}");
}

#[tokio::test]
async fn redirect_is_never_followed() {
    // A redirect would resend the token in the path to wherever it points.
    let tg = FakeTelegram::start("T0K3N").await;
    let target = format!("{}/botT0K3N/getMe", tg.url);
    let vendor =
        FakeVendor::start_replies(vec![Reply::new(307, json!({})).header("location", &target)])
            .await;
    let api = TelegramApi::new(&vendor.base_url, "T0K3N".into());
    let err = api.get_me().await.unwrap_err();
    assert!(matches!(err, TgError::Api { code: 307, .. }), "{err:?}");
    assert!(tg.methods().is_empty(), "the redirect target was called");
}

#[tokio::test]
async fn only_telegram_own_404_means_the_token() {
    // Telegram's envelope with error_code 404: the token is unknown.
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "T0K3N".into());
    tg.fail_next(
        "getMe",
        404,
        json!({"ok": false, "error_code": 404, "description": "Not Found"}),
    );
    assert_eq!(api.get_me().await.unwrap_err(), TgError::Unauthorized);

    // A JSON 404 without Telegram's error_code is not the token either.
    tg.fail_next("getMe", 404, json!({"ok": false}));
    let err = api.get_me().await.unwrap_err();
    assert!(matches!(err, TgError::Api { code: 404, .. }), "{err:?}");

    // A proxy page or an empty 404 never stops the bot: generic error, retried.
    let html: &'static [u8] = b"HTTP/1.1 404 Not Found\r\ncontent-type: text/html\r\n\
content-length: 22\r\nconnection: close\r\n\r\n<html>not found</html>";
    let empty: &'static [u8] =
        b"HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n";
    for raw in [html, empty] {
        let (url, _) = support::fake_vendor::broken_vendor(raw).await;
        let err = TelegramApi::new(&url, "T0K3N".into())
            .get_me()
            .await
            .unwrap_err();
        assert_eq!(
            err,
            TgError::Api {
                code: 404,
                description: "Unreadable answer from Telegram.".into()
            }
        );
    }
}

#[tokio::test]
async fn error_without_description_gets_fixed_text() {
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "T0K3N".into());
    for body in [
        json!({"ok": false, "error_code": 500}),
        json!({"ok": false, "error_code": 500, "description": "  "}),
    ] {
        tg.fail_next("sendMessage", 500, body);
        let err = api.send_message(7, "hi").await.unwrap_err();
        assert_eq!(
            err.to_string(),
            "Telegram error 500: No description from Telegram."
        );
    }
    // A redirect envelope without description, too.
    let vendor = FakeVendor::start_replies(vec![
        Reply::new(302, json!({"ok": false})).header("location", "http://127.0.0.1:9/"),
    ])
    .await;
    let err = TelegramApi::new(&vendor.base_url, "T0K3N".into())
        .get_me()
        .await
        .unwrap_err();
    assert!(!err.to_string().trim_end().ends_with(':'), "{err}");
}

#[tokio::test]
async fn oversized_answers_stop_with_a_fixed_error() {
    let too_large = TgError::Network("The answer from Telegram was too large.".into());
    // getMe and sendMessage read at most 1 MiB.
    let pad = "x".repeat(1024 * 1024 + 10);
    let vendor = FakeVendor::start(vec![(
        200,
        json!({"ok": true, "result": {"id": 1, "pad": pad}}),
        None,
    )])
    .await;
    let api = TelegramApi::new(&vendor.base_url, "T0K3N".into());
    assert_eq!(api.get_me().await.unwrap_err(), too_large);
    assert_eq!(api.send_message(7, "hi").await.unwrap_err(), too_large);

    // getUpdates reads up to 8 MiB: 2 MiB passes, 9 MiB does not.
    let tg = FakeTelegram::start("T0K3N").await;
    let big = "y".repeat(2 * 1024 * 1024);
    let id = tg.push_text(7, "private", &big);
    let ups = TelegramApi::new(&tg.url, "T0K3N".into())
        .get_updates(None, 0)
        .await
        .unwrap();
    assert_eq!(ups[0].update_id, id);
    let huge = "z".repeat(9 * 1024 * 1024);
    let vendor = FakeVendor::start(vec![(
        200,
        json!({"ok": true, "result": [{"update_id": 1, "pad": huge}]}),
        None,
    )])
    .await;
    let err = TelegramApi::new(&vendor.base_url, "T0K3N".into())
        .get_updates(None, 0)
        .await
        .unwrap_err();
    assert_eq!(err, too_large);
}

#[tokio::test]
async fn missing_is_bot_counts_as_a_bot() {
    let tg = FakeTelegram::start("T0K3N").await;
    let api = TelegramApi::new(&tg.url, "T0K3N".into());
    tg.push_raw(json!({"message": {
        "message_id": 1, "date": 0, "text": "hi",
        "from": {"id": 7, "first_name": "No flag"},
        "chat": {"id": 7, "type": "private"},
    }}));
    let human = tg.push_text(8, "private", "hello");
    let ups = api.get_updates(None, 0).await.unwrap();
    assert!(
        ups[0]
            .message
            .as_ref()
            .unwrap()
            .from
            .as_ref()
            .unwrap()
            .is_bot
    );
    assert_eq!(ups[1].update_id, human);
    assert!(
        !ups[1]
            .message
            .as_ref()
            .unwrap()
            .from
            .as_ref()
            .unwrap()
            .is_bot
    );
}
