//! What the app says when the machine refused a command or never got it
//! (`FondationAPI+ActionFailure.swift`).

use crate::logic::machine_words::words;
use serde_json::Value;

use super::swift;

pub(crate) const GENERIC: &str = "An error occurred.";
const ROOM_READ_ONLY: &str = "The team room is read-only. Write to a bot in its own thread.";

/// What the composer shows when `/api/dispatch` did not take a message; `None` when it did.
/// Status 0: no answer. A JSON body is never shown as it is.
#[uniffi::export]
pub fn dispatch_failure_text(status: u16, body: String) -> Option<String> {
    match status {
        200..300 => return None,
        0 | 500.. => return Some("Message not sent. The connection to the host was lost.".into()),
        _ => {}
    }
    let text = match serde_json::from_str::<Value>(&body) {
        Ok(json) => {
            if json.get("code").and_then(Value::as_str) == Some("room_read_only") {
                return Some(ROOM_READ_ONLY.into());
            }
            let error = json.get("error").and_then(Value::as_str);
            swift::trim(error.unwrap_or_default()).to_string()
        }
        Err(_) => swift::trim(&body).to_string(),
    };
    Some(if text.is_empty() {
        GENERIC.into()
    } else {
        text
    })
}

/// What to check, in words, for another command the machine did not take.
#[uniffi::export]
pub fn action_failure_text(status: u16, body: String) -> String {
    match status {
        0 => words(
            "Your Mac can't be reached. Check that it's awake and that this device is online.",
        ),
        401 | 403 => {
            "This device isn't allowed to do that any more. Pair it again in Settings.".into()
        }
        500.. => words("Your Mac ran into a problem. Try again in a moment."),
        _ => dispatch_failure_text(status, body).unwrap_or_else(|| "Something went wrong.".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn message(status: u16, body: &str) -> Option<String> {
        dispatch_failure_text(status, body.into())
    }
    fn is(status: u16, body: &str, text: &str) {
        assert_eq!(
            message(status, body).as_deref(),
            Some(text),
            "{status} {body}"
        );
    }

    #[test]
    fn accepted_commands_show_nothing() {
        assert_eq!(message(200, ""), None);
        assert_eq!(message(202, "{}"), None);
    }

    #[test]
    fn lost_connection_and_server_errors_say_not_sent() {
        for (status, body) in [(0, ""), (503, "busy")] {
            is(
                status,
                body,
                "Message not sent. The connection to the host was lost.",
            );
        }
    }

    #[test]
    fn every_refusal_shows_the_daemons_reason() {
        for status in [400, 401, 403, 404, 409, 422] {
            is(
                status,
                "  This thread is working. Interrupt it first.\n",
                "This thread is working. Interrupt it first.",
            );
            is(status, "", GENERIC);
        }
    }

    #[test]
    fn json_bodies_show_their_error_or_the_generic_text() {
        is(
            409,
            r#"{"error":"This thread is working.","code":"busy"}"#,
            "This thread is working.",
        );
        is(
            401,
            r#"{"error":"  Needs the API token.\n","code":"x"}"#,
            "Needs the API token.",
        );
        is(422, r#"{"error":"x","code":5}"#, "x");
        for body in [
            r#"{"error":"","code":"x"}"#,
            r#"{"message":"nope"}"#,
            r#"{"error":{"detail":"nope"}}"#,
            r#"["nope"]"#,
        ] {
            is(422, body, GENERIC);
        }
    }

    #[test]
    fn room_read_only_is_decided_on_the_code() {
        is(
            409,
            r#"{"error":"whatever","code":"room_read_only"}"#,
            ROOM_READ_ONLY,
        );
        is(
            409,
            r#"{"error":"The team room is read-only","code":"other"}"#,
            "The team room is read-only",
        );
    }

    #[test]
    fn actions_say_what_to_check() {
        assert!(action_failure_text(0, String::new()).starts_with("Your Mac can't be reached."));
        assert!(action_failure_text(403, "x".into()).ends_with("Pair it again in Settings."));
        assert!(action_failure_text(500, "x".into()).ends_with("Try again in a moment."));
        assert_eq!(
            action_failure_text(429, "Stopped after 5 failed attempts.".into()),
            "Stopped after 5 failed attempts."
        );
        assert_eq!(
            action_failure_text(200, String::new()),
            "Something went wrong."
        );
    }
}
