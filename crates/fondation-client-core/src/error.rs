use serde_json::Value;

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum ClientError {
    #[error("network error: {detail}")]
    Network { detail: String },
    #[error("unauthorized")]
    Unauthorized,
    #[error("this device was revoked")]
    Revoked,
    /// The daemon speaks a protocol version this client does not understand (the state is
    /// `Incompatible`). Every call that needs the daemon answers this until the client is
    /// attached again, ideally after an update of the app or of the daemon.
    #[error("protocol version {got} is not supported")]
    ProtocolMismatch { got: u32 },
    /// The call does not fit the state of the client: nothing attached yet, no pairing waiting
    /// for approval, a secure store that did not keep a value, or a pinned account root that
    /// belongs to another account. Nothing was sent; fix the state and call again.
    #[error("invalid state: {detail}")]
    InvalidState { detail: String },
    /// A certificate chain or account root problem other than `RootChanged`: the machine's
    /// certificate does not chain to the account root, or the root does not verify. Nothing is
    /// trusted and retrying does not help.
    #[error("trust error: {detail}")]
    Trust { detail: String },
    /// `create_thread` made the thread but its first message was not sent. Retry with
    /// `send_message(thread_id, text, SendOptions { run_id, idempotency_key, .. })` using the
    /// values here: the daemon dedupes it if the first attempt did land.
    #[error("thread {thread_id} was created but its first message failed: {detail}")]
    PartialCreate {
        thread_id: String,
        run_id: String,
        idempotency_key: String,
        detail: String,
    },
    /// `open_thread`: the thread was dropped from the client while its page loaded (another
    /// daemon was attached, or 32 other threads were used). Open it again.
    #[error("thread closed while it loaded")]
    ThreadClosed,
    /// The account service names another root device than the one pinned on this install: the
    /// service (or something in front of it) may be impersonating the account. Nothing is
    /// trusted: call `account_sign_out()`, then sign in again (which pins the root anew). Also
    /// the reason a Connect tunnel ends as `Revoked` when its token refresh finds the change.
    #[error("the account root changed")]
    RootChanged,
    #[error("server error {code}: {detail}")]
    Server { code: u16, detail: String },
    /// The app cancelled the call (`Transfer::cancel`). Nothing is left on disk.
    #[error("cancelled")]
    Cancelled,
}

impl ClientError {
    /// A malformed argument of a call: nothing was sent.
    pub(crate) fn bad_argument(detail: &str) -> Self {
        ClientError::Server {
            code: 400,
            detail: detail.to_string(),
        }
    }

    pub(crate) fn network(detail: &str) -> Self {
        ClientError::Network {
            detail: detail.to_string(),
        }
    }

    pub(crate) fn invalid_state(detail: &str) -> Self {
        ClientError::InvalidState {
            detail: detail.to_string(),
        }
    }
}

/// Longest plain text answer kept as the detail of an error, in characters.
const MAX_TEXT_DETAIL: usize = 2000;

/// `error_from_response` on the bytes of the answer. Many handlers refuse with plain text (and
/// the Apple apps show it): it becomes the detail when the body is not JSON.
pub(crate) fn error_from_bytes(status: u16, bytes: &[u8]) -> ClientError {
    match serde_json::from_slice::<Value>(bytes) {
        Ok(Value::String(text)) => text_error(status, &text),
        Ok(body) => error_from_response(status, &body),
        Err(_) => text_error(status, &String::from_utf8_lossy(bytes)),
    }
}

fn text_error(status: u16, text: &str) -> ClientError {
    match error_from_response(status, &Value::Null) {
        ClientError::Server { code, .. } => ClientError::Server {
            code,
            detail: text.trim().chars().take(MAX_TEXT_DETAIL).collect(),
        },
        other => other,
    }
}

/// Maps an HTTP error response to a `ClientError`.
///
/// The daemon's local guard answers `{"error": "<text>", "code": "client_revoked"}`;
/// other handlers answer `{"error": {"kind": .., "message": ..}}`. Both are read.
pub(crate) fn error_from_response(status: u16, body: &Value) -> ClientError {
    let code = body
        .get("code")
        .and_then(Value::as_str)
        .or_else(|| body.pointer("/error/code").and_then(Value::as_str));
    if status == 401 {
        return if code == Some("client_revoked") {
            ClientError::Revoked
        } else {
            ClientError::Unauthorized
        };
    }
    let message = body
        .pointer("/error/message")
        .and_then(Value::as_str)
        .or_else(|| body.get("error").and_then(Value::as_str))
        .unwrap_or_default()
        .to_string();
    ClientError::Server {
        code: status,
        detail: message,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn revoked_401() {
        let body = json!({"error":"This device was removed from the Mac. Pair it again.","code":"client_revoked"});
        assert!(matches!(
            error_from_response(401, &body),
            ClientError::Revoked
        ));
    }
    #[test]
    fn revoked_401_nested_code() {
        assert!(matches!(
            error_from_response(401, &json!({"error":{"code":"client_revoked"}})),
            ClientError::Revoked
        ));
    }
    #[test]
    fn plain_401() {
        assert!(matches!(
            error_from_response(401, &json!({})),
            ClientError::Unauthorized
        ));
    }
    #[test]
    fn server_500() {
        assert!(
            matches!(error_from_response(500, &json!({"error":{"message":"boom"}})), ClientError::Server { code: 500, ref detail } if detail == "boom")
        );
    }
    #[test]
    fn plain_text_becomes_the_detail() {
        assert!(
            matches!(error_from_bytes(409, b" thread is busy\n"), ClientError::Server { code: 409, ref detail } if detail == "thread is busy")
        );
        assert!(
            matches!(error_from_bytes(404, b""), ClientError::Server { code: 404, ref detail } if detail.is_empty())
        );
        assert!(matches!(
            error_from_bytes(401, b"no"),
            ClientError::Unauthorized
        ));
        assert!(matches!(
            error_from_bytes(401, br#"{"code":"client_revoked"}"#),
            ClientError::Revoked
        ));
    }
    #[test]
    fn server_string_error() {
        assert!(
            matches!(error_from_response(403, &json!({"error":"nope"})), ClientError::Server { code: 403, ref detail } if detail == "nope")
        );
    }
}
