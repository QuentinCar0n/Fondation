//! `/api/bots/{id}/channels` routes (P3): a bot's Telegram and iMessage settings, their status,
//! and a test message.
//!
//! | Route | Answer |
//! |---|---|
//! | `GET /api/bots/{id}/channels` | 200 [`BotChannelsView`] |
//! | `PUT /api/bots/{id}/channels/telegram` | 200 view; 400; 409 token of another bot |
//! | `DELETE /api/bots/{id}/channels/telegram` | 200 view |
//! | `PUT /api/bots/{id}/channels/imessage` | 200 view; 400; 409 sender of another bot |
//! | `DELETE /api/bots/{id}/channels/imessage` | 200 view |
//! | `POST /api/bots/{id}/channels/{kind}/test` | 204; 400; 502 send failed |
//!
//! Every route needs the daemon's API token (`fondation-remote`'s bots gate): the view lists
//! the allowed senders and the writes store a token. No answer, error or log carries the
//! Telegram token, a message text or a sender (the 409 names the other bot, never the
//! sender). Vault failures answer 503 `vault_unavailable`. The daemon computes the vault name
//! of the token itself (`telegram_secret_name`): a client never chooses it.

use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Path as AxPath, State};
use axum::http::StatusCode;
use axum::routing::{get, post, put};
use axum::{Json, Router};
use serde_json::Value;

use super::hub::{BotChannelsView, CANCELLED_TEXT, IMessageInput, TelegramInput, VAULT_TEXT};
use super::{ChannelError, ChannelKind, imessage};
use crate::BotsRuntime;
use crate::api::{ApiErr, ApiResult, api_err, bad, load_bot, not_found, refuse};
use crate::coded::Coded;
use crate::error_codes as codes;

/// Largest body of a channel route.
const MAX_BODY_BYTES: usize = 64 * 1024;
/// Most allowed senders per channel.
pub const MAX_SENDERS: usize = 50;

pub const BAD_TOKEN_TEXT: &str = "This is not a bot token from @BotFather. It looks like 123456789:AA... (digits, a colon, then 30 to 50 letters, digits, _ or -).";
const TOO_MANY_SENDERS_TEXT: &str = "A channel allows at most 50 senders.";
const BAD_USER_ID_TEXT: &str = "A Telegram user id is a positive number.";
const BAD_TEST_BODY_TEXT: &str = "The body must be empty or {\"to\": \"<sender>\"}.";
const NOT_ALLOWED_TEXT: &str = "This sender is not on the bot's list.";

/// The channel routes, merged into `bots_router`.
pub fn channel_routes() -> Router<BotsRuntime> {
    Router::new()
        .route("/api/bots/{id}/channels", get(get_channels))
        .route(
            "/api/bots/{id}/channels/telegram",
            put(put_telegram).delete(delete_telegram),
        )
        .route(
            "/api/bots/{id}/channels/imessage",
            put(put_imessage).delete(delete_imessage),
        )
        .route("/api/bots/{id}/channels/{kind}/test", post(test_channel))
        .layer(DefaultBodyLimit::max(MAX_BODY_BYTES))
}

/// Whether `token` has the shape of a Bot API token: digits, `:`, then 30 to 50 characters of
/// `[A-Za-z0-9_-]`. Checked before anything is sent to Telegram or stored.
pub fn valid_telegram_token(token: &str) -> bool {
    let Some((id, secret)) = token.split_once(':') else {
        return false;
    };
    (1..=20).contains(&id.len())
        && id.bytes().all(|b| b.is_ascii_digit())
        && (30..=50).contains(&secret.len())
        && secret
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// A hub error as the bots error JSON. Every text is the hub's fixed text (or names another
/// bot), never the token, a sender or a message.
fn channel_err(kind: ChannelKind, e: ChannelError) -> ApiErr {
    match e {
        e @ ChannelError::SenderTaken(_) => {
            refuse(StatusCode::CONFLICT, codes::SENDER_IN_USE, e.to_string())
        }
        e @ ChannelError::TokenTaken(_) => refuse(
            StatusCode::CONFLICT,
            codes::TELEGRAM_TOKEN_IN_USE,
            e.to_string(),
        ),
        ChannelError::UnknownBot => not_found(),
        ChannelError::Config(t) => bad(t),
        ChannelError::NotAllowed => bad(NOT_ALLOWED_TEXT),
        ChannelError::Local(t) if t == VAULT_TEXT => {
            refuse(StatusCode::SERVICE_UNAVAILABLE, codes::VAULT_UNAVAILABLE, t)
        }
        ChannelError::Local(t) if t == CANCELLED_TEXT => api_err(StatusCode::CONFLICT, t),
        ChannelError::Local(t) => api_err(StatusCode::INTERNAL_SERVER_ERROR, t),
        e @ (ChannelError::Remote(_)
        | ChannelError::PermissionMissing(_)
        | ChannelError::HelperUnavailable) => {
            tracing::warn!(channel = kind.label(), "bots_channel_route_failed");
            refuse(
                StatusCode::BAD_GATEWAY,
                codes::CHANNEL_FAILED,
                imessage::status_text(&e),
            )
        }
    }
}

fn check_sender_count(n: usize) -> ApiResult<()> {
    if n > MAX_SENDERS {
        return Err(bad(TOO_MANY_SENDERS_TEXT));
    }
    Ok(())
}

async fn get_channels(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Json<BotChannelsView>> {
    load_bot(&rt, &id)?;
    Ok(Json(rt.channels.view(&id)))
}

async fn put_telegram(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(Json(mut input)): Coded<Json<TelegramInput>>,
) -> ApiResult<Json<BotChannelsView>> {
    let bot = load_bot(&rt, &id)?;
    input.token = input
        .token
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty());
    if input
        .token
        .as_deref()
        .is_some_and(|t| !valid_telegram_token(t))
    {
        tracing::info!(bot_id = %id, "bots_telegram_token_malformed");
        return Err(refuse(
            StatusCode::BAD_REQUEST,
            codes::BAD_TELEGRAM_TOKEN,
            BAD_TOKEN_TEXT,
        ));
    }
    check_sender_count(input.allowed_user_ids.len())?;
    if input.allowed_user_ids.iter().any(|&u| u <= 0) {
        return Err(bad(BAD_USER_ID_TEXT));
    }
    rt.channels
        .configure_telegram(&bot, input)
        .await
        .map(Json)
        .map_err(|e| channel_err(ChannelKind::Telegram, e))
}

async fn put_imessage(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
    Coded(Json(input)): Coded<Json<IMessageInput>>,
) -> ApiResult<Json<BotChannelsView>> {
    let bot = load_bot(&rt, &id)?;
    check_sender_count(input.allowed_handles.len())?;
    rt.channels
        .configure_imessage(&bot, input)
        .await
        .map(Json)
        .map_err(|e| channel_err(ChannelKind::Imessage, e))
}

async fn delete_telegram(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Json<BotChannelsView>> {
    load_bot(&rt, &id)?;
    Ok(Json(rt.channels.disable(&id, ChannelKind::Telegram).await))
}

async fn delete_imessage(
    State(rt): State<BotsRuntime>,
    Coded(AxPath(id)): Coded<AxPath<String>>,
) -> ApiResult<Json<BotChannelsView>> {
    load_bot(&rt, &id)?;
    Ok(Json(rt.channels.disable(&id, ChannelKind::Imessage).await))
}

fn parse_kind(kind: &str) -> Option<ChannelKind> {
    match kind {
        "telegram" => Some(ChannelKind::Telegram),
        "imessage" => Some(ChannelKind::Imessage),
        _ => None,
    }
}

/// `to` of a test body: absent, null, a string or a number. The body is never quoted back.
fn test_target(body: &[u8]) -> ApiResult<Option<String>> {
    if body.iter().all(u8::is_ascii_whitespace) {
        return Ok(None);
    }
    let v: Value = serde_json::from_slice(body).map_err(|_| bad(BAD_TEST_BODY_TEXT))?;
    let Value::Object(map) = v else {
        return Err(bad(BAD_TEST_BODY_TEXT));
    };
    match map.get("to") {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        Some(Value::Number(n)) => Ok(Some(n.to_string())),
        Some(_) => Err(bad(BAD_TEST_BODY_TEXT)),
    }
}

async fn test_channel(
    State(rt): State<BotsRuntime>,
    Coded(AxPath((id, kind))): Coded<AxPath<(String, String)>>,
    body: Bytes,
) -> ApiResult<StatusCode> {
    let bot = load_bot(&rt, &id)?;
    let kind = parse_kind(&kind).ok_or_else(not_found)?;
    let to = test_target(&body)?;
    rt.channels
        .send_test(&bot, kind, to)
        .await
        .map_err(|e| channel_err(kind, e))?;
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::channels::MissingPermission;

    #[test]
    fn token_format() {
        let ok = format!("123456789:{}", "A".repeat(35));
        assert!(valid_telegram_token(&ok));
        assert!(valid_telegram_token(&format!("7:{}", "a_-9".repeat(10))));
        for bad in [
            String::new(),
            "123456789".to_string(),
            format!(":{}", "A".repeat(35)),
            format!("12a:{}", "A".repeat(35)),
            format!("123:{}", "A".repeat(29)),
            format!("123:{}", "A".repeat(51)),
            format!("123:{} ", "A".repeat(35)),
            format!("123:{}/x", "A".repeat(35)),
            format!("123:{}:B", "A".repeat(35)),
            format!("{}:{}", "1".repeat(21), "A".repeat(35)),
        ] {
            assert!(!valid_telegram_token(&bad), "{bad}");
        }
    }

    #[test]
    fn test_body_forms() {
        assert_eq!(test_target(b"").unwrap(), None);
        assert_eq!(test_target(b"  ").unwrap(), None);
        assert_eq!(test_target(b"{}").unwrap(), None);
        assert_eq!(test_target(br#"{"to":"7"}"#).unwrap(), Some("7".into()));
        assert_eq!(test_target(br#"{"to":7}"#).unwrap(), Some("7".into()));
        let (s, Json(v)) = test_target(br#"{"to":"secret-ish"#).unwrap_err();
        assert_eq!(s, StatusCode::BAD_REQUEST);
        assert!(!v.to_string().contains("secret-ish"));
        assert!(test_target(br#"[1]"#).is_err());
        assert!(test_target(br#"{"to":[1]}"#).is_err());
    }

    #[test]
    fn every_error_maps_to_a_contract_pair() {
        let cases = [
            (
                ChannelError::SenderTaken("Ops".into()),
                409,
                codes::SENDER_IN_USE,
            ),
            (
                ChannelError::TokenTaken("Ops".into()),
                409,
                codes::TELEGRAM_TOKEN_IN_USE,
            ),
            (ChannelError::UnknownBot, 404, codes::NOT_FOUND),
            (ChannelError::Config("x".into()), 400, codes::BAD_REQUEST),
            (ChannelError::NotAllowed, 400, codes::BAD_REQUEST),
            (
                ChannelError::Local(VAULT_TEXT.into()),
                503,
                codes::VAULT_UNAVAILABLE,
            ),
            (
                ChannelError::Local(CANCELLED_TEXT.into()),
                409,
                codes::CONFLICT,
            ),
            (ChannelError::Local("x".into()), 500, codes::INTERNAL),
            (ChannelError::Remote("x".into()), 502, codes::CHANNEL_FAILED),
            (
                ChannelError::PermissionMissing(MissingPermission::FullDiskAccess),
                502,
                codes::CHANNEL_FAILED,
            ),
            (ChannelError::HelperUnavailable, 502, codes::CHANNEL_FAILED),
        ];
        for (e, status, code) in cases {
            let (s, Json(v)) = channel_err(ChannelKind::Telegram, e);
            assert_eq!(s.as_u16(), status, "{v}");
            assert_eq!(v["code"], code);
            assert!(codes::is_contract(code, status));
        }
    }
}
