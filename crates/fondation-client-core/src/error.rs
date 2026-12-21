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
    fn server_string_error() {
        assert!(
            matches!(error_from_response(403, &json!({"error":"nope"})), ClientError::Server { code: 403, ref detail } if detail == "nope")
        );
    }
}
