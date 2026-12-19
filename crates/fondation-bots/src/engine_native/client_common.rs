//! What the Anthropic and OpenAI-compatible clients share: the HTTP call with its status
//! mapping, the retries of 429, 529 and 5xx (plan decision 10), cancellation, key redaction and
//! the usage estimate of a reply without `usage`.

use std::future::Future;
use std::time::Duration;

use reqwest::header::HeaderValue;
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use super::cost::Usage;
use super::redact::{REDACTED, Redactor};
use super::wire::{ModelError, ModelReply};

/// Whole-request timeout (a long thinking turn can take minutes).
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(600);
/// Longest provider message kept in an error, after redaction.
pub const MAX_ERROR_CHARS: usize = 300;

/// Retries of 429, 529 and 5xx answers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RetryPolicy {
    pub max_retries: u32,
    /// Cap of any wait, `retry-after` included.
    pub max_wait: Duration,
    /// First wait without `retry-after`; doubled at each retry.
    pub base_delay: Duration,
}

impl Default for RetryPolicy {
    fn default() -> Self {
        Self {
            max_retries: 3,
            max_wait: Duration::from_secs(60),
            base_delay: Duration::from_secs(1),
        }
    }
}

pub(crate) fn http_client() -> reqwest::Client {
    // No redirect is followed: reqwest drops `Authorization` on one but would resend
    // `x-api-key` to wherever the vendor points. No fallback client either: a default one
    // follows redirects and has no time-out. A build failure (no TLS backend) panics inside the
    // turn's job, which ends the turn as `engine_panicked`.
    reqwest::Client::builder()
        .timeout(REQUEST_TIMEOUT)
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .expect("the vendor HTTP client builds (fixed settings)")
}

/// A header value marked sensitive (never printed by reqwest or hyper).
pub(crate) fn secret_header(value: &str) -> Result<HeaderValue, ModelError> {
    let mut v = HeaderValue::from_str(value)
        .map_err(|_| ModelError::Unauthorized("the API key is not a valid header value".into()))?;
    v.set_sensitive(true);
    Ok(v)
}

/// POSTs `body` and returns the JSON of a 200 answer; any other status becomes a
/// [`ModelError`] whose message is the provider's, redacted. A failure once the request may
/// have reached the vendor (no reply after the connection, a 200 unread or not JSON) is
/// [`ModelError::MaybeBilled`].
pub(crate) async fn post_json(
    http: &reqwest::Client,
    url: &str,
    headers: Vec<(&'static str, HeaderValue)>,
    body: &Value,
    redactor: &Redactor,
) -> Result<Value, ModelError> {
    let text_of = |e: reqwest::Error| redact_secret(&e.without_url().to_string(), redactor);
    let mut req = http.post(url).json(body);
    for (name, value) in headers {
        req = req.header(name, value);
    }
    // Only a request that never left (no connection, or not built) is surely not billed; a
    // timeout or a cut after the connection may come once the vendor has worked.
    let resp = req.send().await.map_err(|e| {
        if e.is_connect() || e.is_builder() {
            ModelError::Transport(text_of(e))
        } else {
            ModelError::MaybeBilled(text_of(e))
        }
    })?;
    let status = resp.status().as_u16();
    let retry_after_ms = resp
        .headers()
        .get("retry-after")
        .and_then(|v| v.to_str().ok())
        .and_then(parse_retry_after_ms);
    if status == 200 {
        let text = resp
            .text()
            .await
            .map_err(|e| ModelError::MaybeBilled(text_of(e)))?;
        return serde_json::from_str(&text)
            .map_err(|_| ModelError::MaybeBilled("the reply is not JSON".into()));
    }
    // Any other status is judged on its code; an unreadable error body only loses the message.
    let text = resp.text().await.unwrap_or_default();
    let message = || {
        let v = serde_json::from_str::<Value>(&text).ok();
        let m = v
            .as_ref()
            .and_then(|v| {
                v["error"]["message"]
                    .as_str()
                    .or_else(|| v["error"].as_str())
                    .or_else(|| v["message"].as_str())
            })
            .map(str::to_string)
            .unwrap_or_else(|| format!("HTTP {status}"));
        redact_secret(&m, redactor)
    };
    Err(match status {
        300..=399 => ModelError::BadRequest(format!("redirect refused (HTTP {status})")),
        401 | 403 => ModelError::Unauthorized(message()),
        429 => ModelError::RateLimited { retry_after_ms },
        529 => ModelError::Overloaded(retry_after_ms),
        500..=599 => ModelError::Server(status),
        _ => ModelError::BadRequest(message()),
    })
}

/// A 200 reply the client cannot use (`parse_reply` refused it): the vendor billed it anyway.
pub(crate) fn unusable_reply(e: ModelError) -> ModelError {
    match e {
        ModelError::Decode(m) => ModelError::MaybeBilled(m),
        other => ModelError::MaybeBilled(other.to_string()),
    }
}

/// Runs `once` until it succeeds, fails for good, or `cancel` fires. A cancelled turn abandons
/// the request in flight (`Transport("turn cancelled")`) or the wait (the last error).
pub(crate) async fn send_with_retries<F, Fut>(
    vendor: &'static str,
    retry: &RetryPolicy,
    cancel: &CancellationToken,
    mut once: F,
) -> Result<ModelReply, ModelError>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<ModelReply, ModelError>>,
{
    let mut attempt = 0;
    loop {
        let result = cancellable(cancel, once())
            .await
            .unwrap_or_else(|| Err(ModelError::Transport("turn cancelled".into())));
        let err = match result {
            Ok(reply) => return Ok(reply),
            Err(e) if is_retryable(&e) && attempt < retry.max_retries => e,
            Err(e) => return Err(e),
        };
        let delay = retry_delay(&err, attempt, retry);
        tracing::warn!(
            vendor,
            attempt = attempt + 1,
            delay_ms = delay.as_millis() as u64,
            error = %err,
            "bot_model_retry"
        );
        if cancellable(cancel, tokio::time::sleep(delay))
            .await
            .is_none()
        {
            return Err(err);
        }
        attempt += 1;
    }
}

/// `None` when `cancel` fires first (checked first, so a cancelled token never starts `fut`).
pub(crate) async fn cancellable<T>(
    cancel: &CancellationToken,
    fut: impl Future<Output = T>,
) -> Option<T> {
    tokio::select! {
        biased;
        _ = cancel.cancelled() => None,
        v = fut => Some(v),
    }
}

pub fn is_retryable(e: &ModelError) -> bool {
    matches!(
        e,
        ModelError::RateLimited { .. } | ModelError::Overloaded(_) | ModelError::Server(_)
    )
}

/// `retry-after` when the vendor gave it, else `base_delay` doubled per attempt; never more
/// than `max_wait`.
pub fn retry_delay(err: &ModelError, attempt: u32, policy: &RetryPolicy) -> Duration {
    let hinted = match err {
        ModelError::RateLimited { retry_after_ms } | ModelError::Overloaded(retry_after_ms) => {
            *retry_after_ms
        }
        _ => None,
    };
    let delay = match hinted {
        Some(ms) => Duration::from_millis(ms),
        None => policy
            .base_delay
            .saturating_mul(2u32.saturating_pow(attempt.min(16))),
    };
    delay.min(policy.max_wait)
}

/// `retry-after` in seconds (integer or decimal) to milliseconds; an HTTP date is ignored.
pub fn parse_retry_after_ms(v: &str) -> Option<u64> {
    let secs: f64 = v.trim().parse().ok()?;
    (secs.is_finite() && secs >= 0.0).then(|| (secs * 1000.0).round() as u64)
}

/// Masks the turn's secrets (every form the Task 4 [`Redactor`] knows: raw, base64,
/// percent-encoded, line-folded) and any word starting with `sk-` followed by 8 or more key
/// characters, then truncates. Provider error bodies can echo request headers.
pub fn redact_secret(text: &str, redactor: &Redactor) -> String {
    let text = redactor.redact(text);
    let key_char = |c: char| c.is_ascii_alphanumeric() || c == '-' || c == '_';
    let mut out = String::with_capacity(text.len());
    let mut rest: &str = &text;
    while let Some(at) = rest.find("sk-") {
        let anchored = rest[..at].chars().next_back().is_none_or(|c| !key_char(c))
            && (at > 0 || out.chars().next_back().is_none_or(|c| !key_char(c)));
        let tail = &rest[at..];
        let len = tail.find(|c: char| !key_char(c)).unwrap_or(tail.len());
        out.push_str(&rest[..at]);
        if anchored && len >= 3 + 8 {
            out.push_str(REDACTED);
        } else {
            out.push_str(&tail[..len]);
        }
        rest = &tail[len..];
    }
    out.push_str(rest);
    if out.chars().count() > MAX_ERROR_CHARS {
        out = out.chars().take(MAX_ERROR_CHARS).collect::<String>() + "...";
    }
    out
}

/// True when `usage` is an object with both counts as integers (`input_tokens` and
/// `output_tokens`, or `prompt_tokens` and `completion_tokens`); otherwise the reply is
/// charged [`estimated_usage`].
pub(crate) fn has_counts(usage: &Value, input_key: &str, output_key: &str) -> bool {
    usage[input_key].is_u64() && usage[output_key].is_u64()
}

/// Usage charged for a reply without `usage`: prompt tokens estimated at one per 3 bytes of
/// the request body, output at the requested maximum. Never 0, so the cap still counts it.
pub(crate) fn estimated_usage(
    vendor: &'static str,
    model: &str,
    body: &Value,
    max_tokens: u32,
) -> Usage {
    tracing::warn!(vendor, model, "bot_model_usage_missing");
    Usage {
        input: (body.to_string().len() / 3) as u64,
        output: u64::from(max_tokens),
        ..Usage::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine as _;

    #[test]
    fn retry_after_parses_seconds() {
        assert_eq!(parse_retry_after_ms("7"), Some(7000));
        assert_eq!(parse_retry_after_ms(" 1.5 "), Some(1500));
        assert_eq!(parse_retry_after_ms("0"), Some(0));
        assert_eq!(parse_retry_after_ms("-1"), None);
        assert_eq!(parse_retry_after_ms("Wed, 21 Oct 2026 07:28:00 GMT"), None);
    }

    #[test]
    fn retry_delay_honors_the_hint_and_the_cap() {
        let p = RetryPolicy::default();
        let rl = |ms| ModelError::RateLimited {
            retry_after_ms: Some(ms),
        };
        assert_eq!(retry_delay(&rl(7000), 0, &p), Duration::from_secs(7));
        assert_eq!(retry_delay(&rl(120_000), 0, &p), Duration::from_secs(60));
        assert_eq!(
            retry_delay(&ModelError::Overloaded(Some(90_000)), 1, &p),
            Duration::from_secs(60)
        );
        assert_eq!(
            retry_delay(&ModelError::Server(500), 0, &p),
            Duration::from_secs(1)
        );
        assert_eq!(
            retry_delay(&ModelError::Server(500), 2, &p),
            Duration::from_secs(4)
        );
        assert_eq!(
            retry_delay(&ModelError::Server(500), 30, &p),
            Duration::from_secs(60)
        );
        assert!(is_retryable(&ModelError::Server(502)));
        assert!(is_retryable(&ModelError::Overloaded(None)));
        assert!(!is_retryable(&ModelError::Unauthorized("x".into())));
        assert!(!is_retryable(&ModelError::BadRequest("x".into())));
        assert!(!is_retryable(&ModelError::Transport("x".into())));
    }

    #[test]
    fn redaction_uses_the_turn_secrets_and_anchored_key_shapes() {
        let key = "sk-ant-api03-abcdefghij";
        let r = Redactor::new([key, "vault-secret-value"]);
        assert_eq!(
            redact_secret(&format!("bad key {key}!"), &r),
            "bad key [redacted]!"
        );
        // Encoded forms of the key and the turn's other secrets.
        let b64 = base64::engine::general_purpose::STANDARD.encode(key);
        assert!(!redact_secret(&format!("echo {b64}"), &r).contains(&b64[..12]));
        assert_eq!(
            redact_secret("got vault-secret-value", &r),
            "got [redacted]"
        );
        // An `sk-` word elsewhere is masked; inside a word it is not.
        let none = Redactor::new(["other"]);
        assert_eq!(
            redact_secret("Bearer sk-proj-0123456789abc rest", &none),
            "Bearer [redacted] rest"
        );
        assert_eq!(redact_secret("sk-proj-0123456789abc", &none), "[redacted]");
        assert_eq!(
            redact_secret("mask-0123456789abcdef", &none),
            "mask-0123456789abcdef"
        );
        assert_eq!(redact_secret("task-list", &r), "task-list");
        assert_eq!(redact_secret("sk-short", &r), "sk-short");
        let long = "x".repeat(1000);
        assert_eq!(
            redact_secret(&long, &r).chars().count(),
            MAX_ERROR_CHARS + 3
        );
    }

    #[test]
    fn key_headers_are_sensitive() {
        assert!(secret_header("Bearer sk-x").unwrap().is_sensitive());
        assert!(matches!(
            secret_header("bad\nvalue"),
            Err(ModelError::Unauthorized(_))
        ));
    }

    #[test]
    fn missing_usage_is_estimated_not_zero() {
        let body = serde_json::json!({"model": "m", "messages": ["x".repeat(300)]});
        let u = estimated_usage("anthropic", "m", &body, 16_000);
        assert_eq!(u.input, (body.to_string().len() / 3) as u64);
        assert!(u.input >= 100);
        assert_eq!(u.output, 16_000);
    }

    #[tokio::test]
    async fn a_cancelled_token_never_starts_the_future() {
        let cancel = CancellationToken::new();
        cancel.cancel();
        let started = std::sync::atomic::AtomicBool::new(false);
        let r = cancellable(&cancel, async {
            started.store(true, std::sync::atomic::Ordering::SeqCst);
        })
        .await;
        assert!(r.is_none());
        assert!(!started.load(std::sync::atomic::Ordering::SeqCst));
    }
}
