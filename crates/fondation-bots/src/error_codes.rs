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
pub const BAD_TELEGRAM_TOKEN: &str = "bad_telegram_token";
pub const TELEGRAM_TOKEN_IN_USE: &str = "telegram_token_in_use";
pub const SENDER_IN_USE: &str = "sender_in_use";
pub const CHANNEL_FAILED: &str = "channel_failed";
/// A message, queued message, goal, plan answer or compaction aimed at the team room thread
/// (or an earlier room thread): the room is read-only for the human.
pub const ROOM_READ_ONLY: &str = "room_read_only";
/// VM routes (P4): the Fondation Computer Helper did not answer.
pub const HELPER_UNAVAILABLE: &str = "helper_unavailable";
pub const VM_NOT_FOUND: &str = "vm_not_found";
pub const VM_IN_USE: &str = "vm_in_use";
pub const VM_NOT_READY: &str = "vm_not_ready";
pub const VM_NOT_RUNNING: &str = "vm_not_running";
pub const VM_BUSY: &str = "vm_busy";
pub const VM_LIMIT: &str = "vm_limit";
pub const VM_FAILED: &str = "vm_failed";
pub const GUEST_UNAVAILABLE: &str = "guest_unavailable";
pub const GUEST_OUTDATED: &str = "guest_outdated";
pub const UNSUPPORTED_HOST: &str = "unsupported_host";

/// Every code, with the status it comes with.
pub const ALL: [(&str, u16); 32] = [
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
    (BAD_TELEGRAM_TOKEN, 400),
    (TELEGRAM_TOKEN_IN_USE, 409),
    (SENDER_IN_USE, 409),
    (CHANNEL_FAILED, 502),
    (ROOM_READ_ONLY, 409),
    (HELPER_UNAVAILABLE, 503),
    (VM_NOT_FOUND, 404),
    (VM_IN_USE, 409),
    (VM_NOT_READY, 409),
    (VM_NOT_RUNNING, 409),
    (VM_BUSY, 409),
    (VM_LIMIT, 409),
    (VM_FAILED, 409),
    (GUEST_UNAVAILABLE, 409),
    (GUEST_OUTDATED, 409),
    (UNSUPPORTED_HOST, 409),
];

/// Stable `lastErrorCode` of a channel status (`statusCodes` in `docs/bots/error-codes.json`),
/// set and cleared together with `lastError`. The text is for people; the apps decide on this.
pub mod status {
    /// The helper cannot read the Messages history: Full Disk Access is off for it.
    pub const FULL_DISK_ACCESS: &str = "full_disk_access";
    /// Fondation is not allowed to control Messages (Automation).
    pub const AUTOMATION_MESSAGES: &str = "automation_messages";
    /// The helper refused this daemon, or named another missing permission.
    pub const HELPER_REFUSED: &str = "helper_refused";
    /// The helper is not running, refused the token, or did not answer.
    pub const HELPER_UNAVAILABLE: &str = "helper_unavailable";
    /// Telegram refused the stored token.
    pub const TOKEN_REFUSED: &str = "token_refused";
    /// The last reply could not be sent, or may not have been.
    pub const REPLY_FAILED: &str = "reply_failed";
    /// The Messages history was recreated: only new messages are read from now on (a note).
    pub const HISTORY_CHANGED: &str = "history_changed";
    /// Any other failure: Telegram, the helper, Messages or the daemon's store.
    pub const CHANNEL_FAILED: &str = "channel_failed";

    pub const ALL: [&str; 8] = [
        FULL_DISK_ACCESS,
        AUTOMATION_MESSAGES,
        HELPER_REFUSED,
        HELPER_UNAVAILABLE,
        TOKEN_REFUSED,
        REPLY_FAILED,
        HISTORY_CHANGED,
        CHANNEL_FAILED,
    ];
}

/// Whether `(code, status)` is a pair of the contract.
pub fn is_contract(code: &str, status: u16) -> bool {
    ALL.contains(&(code, status))
}

/// The generic code of a refusal that has no code of its own, with the status sent with it:
/// 404, 409 and 413 keep theirs, any other 5xx is sent as 500 `internal` and any other status
/// as 400 `bad_request`, so the pair always stays one of the contract.
pub fn generic(status: u16) -> (&'static str, u16) {
    match status {
        404 => (NOT_FOUND, 404),
        409 => (CONFLICT, 409),
        413 => (TOO_LARGE, 413),
        500..=599 => (INTERNAL, 500),
        _ => (BAD_REQUEST, 400),
    }
}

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

    /// The `swift` field matches the codes `NativeRefusal.init?(code:)` names in FondationKit,
    /// so a drift fails here even where the Swift tests do not run.
    #[test]
    fn swift_names_match_the_apps() {
        let doc: serde_json::Value =
            serde_json::from_str(include_str!("../../../docs/bots/error-codes.json")).unwrap();
        let mut contract: Vec<(String, String)> = doc["codes"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|c| {
                let swift = c["swift"].as_str()?;
                Some((c["code"].as_str().unwrap().to_string(), swift.to_string()))
            })
            .collect();
        let mut apps = swift_code_cases(include_str!(
            "../../../apple/Packages/FondationKit/Sources/FondationKit/FondationAPI+BotsNative.swift"
        ));
        contract.sort();
        apps.sort();
        assert!(!apps.is_empty());
        assert_eq!(apps, contract);
    }

    /// `(code, case)` pairs of the `case "a", "b": self = .name` lines of `init?(code:)`.
    fn swift_code_cases(src: &str) -> Vec<(String, String)> {
        let start = src
            .find("init?(code: String)")
            .expect("NativeRefusal.init?(code:)");
        let body = &src[start..];
        let body = &body[..body.find("default:").expect("default case")];
        let mut out = Vec::new();
        for line in body.lines() {
            let Some((codes, case)) = line.trim().split_once(": self = .") else {
                continue;
            };
            let codes = codes.trim_start_matches("case ");
            for code in codes.split(',') {
                let code = code.trim().trim_matches('"');
                out.push((code.to_string(), case.trim().to_string()));
            }
        }
        out
    }

    #[test]
    fn status_codes_match_the_shared_contract() {
        let doc: serde_json::Value =
            serde_json::from_str(include_str!("../../../docs/bots/error-codes.json")).unwrap();
        let mut contract: Vec<String> = doc["statusCodes"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| c["code"].as_str().unwrap().to_string())
            .collect();
        let mut ours: Vec<String> = status::ALL.iter().map(|c| c.to_string()).collect();
        contract.sort();
        ours.sort();
        assert_eq!(ours, contract);
    }

    /// Every status a route may send maps to a contract pair.
    #[test]
    fn generic_codes_are_contract_pairs() {
        for status in 400..=599u16 {
            let (code, sent) = generic(status);
            assert!(is_contract(code, sent), "{status} gives {code} {sent}");
        }
        assert_eq!(generic(404), (NOT_FOUND, 404));
        assert_eq!(generic(409), (CONFLICT, 409));
        assert_eq!(generic(413), (TOO_LARGE, 413));
        assert_eq!(generic(422), (BAD_REQUEST, 400));
        assert_eq!(generic(503), (INTERNAL, 500));
    }
}
