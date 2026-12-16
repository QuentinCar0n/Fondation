//! Stable `code` of the bots routes' error JSON: `{"error": "<text>", "code": "<code>"}`. The
//! text is for people and may change; the apps match on the code. The list is the contract in
//! `docs/bots/error-codes.json`, checked here and by the FondationKit tests.

use crate::engine_native::{INVALID_SECRET_ID_ERROR, MODEL_VENDOR_ERROR, UNPRICED_MODEL_ERROR};

pub const INVALID_SECRET_ID: &str = INVALID_SECRET_ID_ERROR;
pub const MODEL_VENDOR_MISMATCH: &str = MODEL_VENDOR_ERROR;
pub const UNPRICED_MODEL: &str = UNPRICED_MODEL_ERROR;
pub const BAD_KEY: &str = "bad_key";
pub const BAD_KEY_BODY: &str = "bad_key_body";
pub const UNKNOWN_VENDOR: &str = "unknown_vendor";
pub const VAULT_UNAVAILABLE: &str = "vault_unavailable";
pub const ENGINE_UNAVAILABLE: &str = "engine_unavailable";
pub const LOCAL_TOKEN_REQUIRED: &str = "local_token_required";
pub const OPERATE_REQUIRED: &str = "operate_required";
pub const NOT_FOUND: &str = "not_found";
pub const INVALID_BOT_ID: &str = "invalid_bot_id";
pub const BAD_REQUEST: &str = "bad_request";
pub const CONFLICT: &str = "conflict";
pub const TOO_LARGE: &str = "too_large";
pub const INTERNAL: &str = "internal";

/// Every code, with the status it comes with.
pub const ALL: [(&str, u16); 16] = [
    (INVALID_SECRET_ID, 400),
    (MODEL_VENDOR_MISMATCH, 400),
    (UNPRICED_MODEL, 400),
    (BAD_KEY, 400),
    (BAD_KEY_BODY, 400),
    (UNKNOWN_VENDOR, 404),
    (VAULT_UNAVAILABLE, 503),
    (ENGINE_UNAVAILABLE, 400),
    (LOCAL_TOKEN_REQUIRED, 401),
    (OPERATE_REQUIRED, 403),
    (NOT_FOUND, 404),
    (INVALID_BOT_ID, 400),
    (BAD_REQUEST, 400),
    (CONFLICT, 409),
    (TOO_LARGE, 413),
    (INTERNAL, 500),
];

/// The error JSON of a bots route.
pub fn body(code: &str, error: &str) -> serde_json::Value {
    serde_json::json!({ "error": error, "code": code })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codes_match_the_shared_contract() {
        let doc: serde_json::Value =
            serde_json::from_str(include_str!("../../../docs/bots/error-codes.json")).unwrap();
        let mut contract: Vec<(String, u16)> = doc["codes"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| {
                (
                    c["code"].as_str().unwrap().to_string(),
                    c["status"].as_u64().unwrap() as u16,
                )
            })
            .collect();
        let mut ours: Vec<(String, u16)> = ALL.iter().map(|(c, s)| (c.to_string(), *s)).collect();
        contract.sort();
        ours.sort();
        assert_eq!(ours, contract);
    }
}
