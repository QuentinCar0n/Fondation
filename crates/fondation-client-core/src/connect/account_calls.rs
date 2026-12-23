//! The account service as the account screens use it: typed answers, and refusals that keep the
//! words and the trace id of the service (`AccountAPI.swift`, `AccountFailureAlert`).

use reqwest::Method;
use serde_json::Value;

use super::account::{AccountAuth, AccountSession, account_error, require_secure_url};
use super::certs::{self, DeviceKeys};
use crate::error::ClientError;

pub(super) const UNREACHABLE: &str = "The account service is unreachable.";

/// Why an account call did not work, with a text for the user.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum AccountError {
    /// The service refused. `code` is its own word (`not_authorized`, `host_limit`...).
    #[error("{text}")]
    Refused {
        status: u16,
        code: String,
        text: String,
        /// `X-Request-Id`, for support.
        trace_id: Option<String>,
    },
    #[error("The account service is unreachable.")]
    Unreachable,
    /// No session, or the service ended it: sign in again.
    #[error("Sign in again.")]
    SignedOut,
    #[error("This account's root device changed. Sign out and check your devices.")]
    RootChanged,
    /// The keys of a device or a machine do not match what the user was shown. Nothing was sent.
    #[error("{text}")]
    KeyMismatch { text: String },
    /// A malformed argument, or a secure store that did not keep a value.
    #[error("{text}")]
    Invalid { text: String },
}

impl From<ClientError> for AccountError {
    fn from(e: ClientError) -> Self {
        match e {
            ClientError::Unauthorized | ClientError::Revoked => AccountError::SignedOut,
            ClientError::RootChanged => AccountError::RootChanged,
            ClientError::Server { code, detail } => AccountError::Refused {
                status: code,
                code: format!("http_{code}"),
                text: if detail.is_empty() {
                    UNREACHABLE.into()
                } else {
                    detail
                },
                trace_id: None,
            },
            ClientError::InvalidState { detail } | ClientError::Trust { detail } => {
                AccountError::Invalid { text: detail }
            }
            _ => AccountError::Unreachable,
        }
    }
}

impl AccountError {
    pub(super) fn mismatch(message: &str) -> Self {
        AccountError::KeyMismatch {
            text: message.into(),
        }
    }
}

/// `{"error":{"code","message"}}`, or the same fields flat.
fn refusal(status: u16, body: &Value, trace_id: Option<String>) -> AccountError {
    let inner = body.get("error").filter(|e| e.is_object()).unwrap_or(body);
    let word = |k: &str| inner[k].as_str().filter(|t| !t.is_empty());
    AccountError::Refused {
        status,
        code: word("code").map_or_else(|| format!("http_{status}"), Into::into),
        text: word("message").unwrap_or(UNREACHABLE).into(),
        trace_id,
    }
}

impl AccountAuth {
    /// One request. A 401 stays a `ClientError::Unauthorized` for the caller to refresh.
    async fn ask_once(
        &self,
        service_url: &str,
        method: Method,
        path: &str,
        token: Option<&str>,
        body: Option<&Value>,
    ) -> Result<Result<Value, AccountError>, ClientError> {
        require_secure_url(service_url)?;
        let url = format!("{}/{path}", service_url.trim_end_matches('/'));
        let mut req = self.http().request(method, url);
        if let Some(t) = token {
            req = req.bearer_auth(t);
        }
        if let Some(b) = body {
            req = req.json(b);
        }
        let net = |e: reqwest::Error| ClientError::network(&e.without_url().to_string());
        let resp = req.send().await.map_err(net)?;
        let status = resp.status();
        let trace = resp
            .headers()
            .get("x-request-id")
            .and_then(|v| v.to_str().ok())
            .map(str::to_string);
        let bytes = resp.bytes().await.map_err(net)?;
        let parsed: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
        if status == reqwest::StatusCode::UNAUTHORIZED && token.is_some() {
            return Err(account_error(401, &parsed));
        }
        if !status.is_success() {
            return Ok(Err(refusal(status.as_u16(), &parsed, trace)));
        }
        Ok(Ok(parsed))
    }

    /// A call without a session (`/v1/auth/...`).
    pub(super) async fn ask_open(
        &self,
        service_url: &str,
        method: Method,
        path: &str,
        body: Option<&Value>,
    ) -> Result<Value, AccountError> {
        self.ask_once(service_url, method, path, None, body).await?
    }

    /// A call of the signed-in account: one refresh and one retry after a 401.
    pub(super) async fn ask(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
    ) -> Result<Value, AccountError> {
        let s = self.valid_session(false).await?;
        let first = self
            .ask_once(
                &s.service_url,
                method.clone(),
                path,
                Some(&s.access_token),
                body.as_ref(),
            )
            .await;
        match first {
            Err(ClientError::Unauthorized) => {
                let fresh = self.session_after_refusal(&s.access_token).await?;
                if fresh.account_id != s.account_id {
                    return Err(AccountError::SignedOut);
                }
                self.ask_once(
                    &fresh.service_url,
                    method,
                    path,
                    Some(&fresh.access_token),
                    body.as_ref(),
                )
                .await?
            }
            other => other?,
        }
    }

    /// The device keys of a signed-in device. They are never made here: only a sign-in does it.
    pub(super) async fn signing_keys(
        &self,
    ) -> Result<(AccountSession, std::sync::Arc<DeviceKeys>), AccountError> {
        let s = self.valid_session(false).await?;
        let keys = self.stored_keys().await?;
        if keys.device_id() != s.device_id {
            return Err(AccountError::mismatch(
                "The saved device identity does not match this session. Sign out and sign in again.",
            ));
        }
        Ok((s, keys))
    }
}

/// Noise and signing public keys of a record of the service.
pub(super) struct PublicKeys {
    pub noise: Vec<u8>,
    pub sign: Vec<u8>,
}

impl PublicKeys {
    pub fn of(record: &Value) -> Option<Self> {
        let key = |k: &str| certs::unb64(record[k].as_str()?).filter(|b| b.len() == 32);
        Some(PublicKeys {
            noise: key("noise_pub")?,
            sign: key("sign_pub")?,
        })
    }

    pub fn code(&self) -> String {
        certs::approval_code(&self.sign, &self.noise)
    }
}

/// `2026-12-23T10:11:12.345Z` in Unix milliseconds.
pub(super) fn time_ms(v: &Value) -> Option<i64> {
    let s = v.as_str()?;
    let b = s.as_bytes();
    if b.len() < 20 || b[4] != b'-' || b[7] != b'-' || b[13] != b':' || b[16] != b':' {
        return None;
    }
    let num = |r: std::ops::Range<usize>| s.get(r)?.parse::<i64>().ok();
    let (y, m, d) = (num(0..4)?, num(5..7)?, num(8..10)?);
    let (h, min, sec) = (num(11..13)?, num(14..16)?, num(17..19)?);
    if !(1..=12).contains(&m) || !(1..=31).contains(&d) || h > 23 || min > 59 || sec > 60 {
        return None;
    }
    let rest = s.get(19..)?;
    let digits = rest
        .strip_prefix('.')
        .map_or(0, |f| f.bytes().take_while(u8::is_ascii_digit).count());
    let fraction = rest.get(1..1 + digits).unwrap_or("");
    let ms = format!("{fraction:0<3}")[..3].parse::<i64>().ok()?;
    let zone = &rest[if digits > 0 { digits + 1 } else { 0 }..];
    let offset_min = match zone.as_bytes() {
        [b'Z' | b'z'] => 0,
        [sign @ (b'+' | b'-'), _, _, b':', _, _] => {
            let min =
                zone.get(1..3)?.parse::<i64>().ok()? * 60 + zone.get(4..6)?.parse::<i64>().ok()?;
            if *sign == b'-' { -min } else { min }
        }
        _ => return None,
    };
    // Days since 1970-01-01 (Howard Hinnant, days_from_civil).
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468;
    Some(((days * 24 + h) * 60 + min - offset_min) * 60_000 + sec * 1000 + ms)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn service_dates_are_read() {
        for (text, ms) in [
            ("1970-01-01T00:00:00Z", 0),
            ("2026-12-23T10:11:12Z", 1_798_020_672_000),
            ("2026-12-23T10:11:12.345678Z", 1_798_020_672_345),
            ("2026-12-23T10:11:12.5Z", 1_798_020_672_500),
            ("2026-12-23T12:11:12+02:00", 1_798_020_672_000),
            ("2024-02-29T00:00:00Z", 1_709_164_800_000),
        ] {
            assert_eq!(time_ms(&json!(text)), Some(ms), "{text}");
        }
        for bad in [
            "",
            "yesterday",
            "2026-12-23",
            "2026-13-23T10:11:12Z",
            "2026-12-23T10:11:12",
        ] {
            assert_eq!(time_ms(&json!(bad)), None, "{bad}");
        }
        assert_eq!(time_ms(&Value::Null), None);
    }

    #[test]
    fn refusals_keep_the_words_and_the_trace() {
        let e = refusal(
            409,
            &json!({"error":{"code":"host_limit","message":"All 5 host spaces are in use."}}),
            Some("req-1".into()),
        );
        assert_eq!(
            e,
            AccountError::Refused {
                status: 409,
                code: "host_limit".into(),
                text: "All 5 host spaces are in use.".into(),
                trace_id: Some("req-1".into()),
            }
        );
        let AccountError::Refused { code, text, .. } = refusal(502, &Value::Null, None) else {
            panic!()
        };
        assert_eq!((code.as_str(), text.as_str()), ("http_502", UNREACHABLE));
    }
}
