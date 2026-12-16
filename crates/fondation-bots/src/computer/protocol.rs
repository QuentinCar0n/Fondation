use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::model::BotWorkspace;

pub const CONTROL_STATUS: &str = "status";
pub const CONTROL_SET_BANNER: &str = "set_banner";
pub const CONTROL_SET_STOPPED: &str = "set_stopped";
pub const CONTROL_NEVER_CAPTURE: &str = "never_capture";
pub const CONTROL_INSPECT: &str = "inspect";
/// No args. The user's input events so far answered an approval card: the helper clears its
/// takeover mark.
pub const CONTROL_ACK_USER_EVENTS: &str = "ack_user_events";
/// No args. The helper forgets every banner, its takeover mark and the banner's pending Resume
/// and Stop requests. The daemon sends it first whenever it resyncs a helper (daemon start,
/// helper reconnect or relaunch, new `bootId`), then `set_stopped` and one `set_banner` per
/// running turn.
pub const CONTROL_RESET_BANNERS: &str = "reset_banners";

/// iMessage channel (P3): reads new rows of `chat.db` through the helper's Full Disk Access.
/// Args `{"afterRowid": <i64 or null>, "limit": <n>}`. Not a `fondation-computer` tool: the
/// model never sees it, and the helper serves it outside the global stop and the policy.
pub const IMESSAGE_POLL: &str = "imessage_poll";
/// iMessage channel (P3): sends one text through Messages. Args `{"handle", "text"}`. Never
/// retried after a timeout: Messages may still send it.
pub const IMESSAGE_SEND: &str = "imessage_send";

/// Longest `type` text the daemon sends in one call. The helper types about one character per
/// 10 ms and the call times out after 60 s: 2000 characters stay well inside it.
pub const MAX_TYPE_CHARS: usize = 2000;

/// True for requests that are not tool calls (short timeout, no bot action).
pub fn is_control(tool: &str) -> bool {
    matches!(
        tool,
        CONTROL_STATUS
            | CONTROL_SET_BANNER
            | CONTROL_SET_STOPPED
            | CONTROL_NEVER_CAPTURE
            | CONTROL_INSPECT
            | CONTROL_ACK_USER_EVENTS
            | CONTROL_RESET_BANNERS
    )
}

/// Requests answered within the short timeout: control requests, `screenshot` and
/// `imessage_poll` (a read of `chat.db`). `imessage_send` keeps the long one: the helper gives
/// `osascript` 45 s, and the first send may wait on the Automation prompt.
pub fn is_short_request(tool: &str) -> bool {
    tool == "screenshot" || tool == IMESSAGE_POLL || is_control(tool)
}

/// Arguments the daemon refuses before sending them to the helper. `type` text is capped at
/// [`MAX_TYPE_CHARS`]: a longer one would outlast the call timeout, and the daemon would then
/// relaunch a helper that is only typing.
pub fn check_args(tool: &str, args: &Value) -> Result<(), HelperError> {
    if tool == "type"
        && let Some(text) = args.get("text").and_then(Value::as_str)
        && text.chars().count() > MAX_TYPE_CHARS
    {
        return Err(HelperError::InvalidArgs(format!(
            "text is longer than {MAX_TYPE_CHARS} characters; type it in several calls"
        )));
    }
    Ok(())
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HelperRequest {
    pub id: String,
    pub token: String,
    pub tool: String,
    pub args: Value,
    pub workspace: BotWorkspace,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HelperErrorBody {
    pub code: String,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HelperResponse {
    pub id: String,
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub screenshot_jpeg_b64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thumb_jpeg_b64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<HelperErrorBody>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum HelperError {
    #[error("permission missing: {0}")]
    PermissionMissing(String),
    #[error("helper unavailable: {0}")]
    HelperUnavailable(String),
    #[error("screen locked")]
    ScreenLocked,
    #[error("user took control")]
    UserTookControl,
    #[error("stopped")]
    Stopped,
    #[error("not found: {0}")]
    NotFound(String),
    #[error("invalid args: {0}")]
    InvalidArgs(String),
    /// The active app was not the one the daemon judged, before a step of the action.
    #[error("target changed: {0}")]
    TargetChanged(String),
    #[error("protocol error: {0}")]
    Protocol(String),
}

impl HelperError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::PermissionMissing(_) => "permission_missing",
            Self::HelperUnavailable(_) => "helper_unavailable",
            Self::ScreenLocked => "screen_locked",
            Self::UserTookControl => "user_took_control",
            Self::Stopped => "stopped",
            Self::NotFound(_) => "not_found",
            Self::InvalidArgs(_) => "invalid_args",
            Self::TargetChanged(_) => "target_changed",
            Self::Protocol(_) => "protocol_error",
        }
    }

    pub fn from_body(body: &HelperErrorBody) -> Self {
        let m = body.message.clone();
        match body.code.as_str() {
            "permission_missing" => Self::PermissionMissing(m),
            "helper_unavailable" => Self::HelperUnavailable(m),
            "screen_locked" => Self::ScreenLocked,
            "user_took_control" => Self::UserTookControl,
            "stopped" => Self::Stopped,
            "not_found" => Self::NotFound(m),
            "invalid_args" => Self::InvalidArgs(m),
            // The helper refused the token (another daemon rewrote `computer.token`): to the
            // bot the helper is out of reach, never an argument error.
            "unauthorized" => Self::HelperUnavailable(format!("unauthorized: {m}")),
            "target_changed" => Self::TargetChanged(m),
            other => Self::Protocol(format!("unknown helper error code {other}: {m}")),
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HelperStatus {
    pub running: bool,
    pub accessibility: bool,
    pub screen_recording: bool,
    /// Needed for actions (takeover detection). None from a helper that does not report it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input_monitoring: Option<bool>,
    pub version: String,
    pub screen_locked: bool,
    pub frontmost_app: Option<String>,
    pub takeover: bool,
    pub last_user_event_ms: Option<i64>,
    pub stopped: bool,
    pub resume_requested: bool,
    pub stop_requested: bool,
    /// Random id the helper picks at launch. A new value means a new helper process, which
    /// holds no banner nor stop state: the daemon resyncs it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub boot_id: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct InspectResult {
    pub frontmost_app: Option<String>,
    pub element_app: Option<String>,
    pub element_role: Option<String>,
    pub element_frame: Option<[f64; 4]>,
    pub focused_role: Option<String>,
    pub screen_size: Option<[f64; 2]>,
    /// Process of `frontmost_app`, sent back as `expectPid` with the action.
    pub frontmost_pid: Option<i64>,
    /// True when the focused element was read: either none has the focus, or its role (in
    /// `focused_role`) is known. Absent or false: the focus could not be read (fails closed).
    pub focus_known: Option<bool>,
    /// For `click`, `scroll` and `drag`: the app owning the topmost window under each point,
    /// in argument order (`null` when the owner has no bundle ID).
    pub point_apps: Option<Vec<Option<String>>>,
    /// Area the last capture shows, in global screen points `[x, y, w, h]`: element frames
    /// are placed on the card preview with it.
    pub capture_frame: Option<[f64; 4]>,
    /// True when a point of `click`, `scroll` or `drag` lands in the menu bar (owner Window
    /// Server, or a menu bar, status item or open menu window layer), or the `ax_press` /
    /// `ax_set_value` element has a menu role.
    pub menu_bar: Option<bool>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn unauthorized_is_helper_unavailable() {
        let e = HelperError::from_body(&HelperErrorBody {
            code: "unauthorized".into(),
            message: "bad token".into(),
        });
        assert!(matches!(e, HelperError::HelperUnavailable(_)), "{e:?}");
        assert_eq!(e.code(), "helper_unavailable");
    }

    #[test]
    fn type_text_is_capped() {
        let ok = "a".repeat(MAX_TYPE_CHARS);
        assert!(check_args("type", &json!({ "text": ok })).is_ok());
        // Counted in characters, not bytes.
        let accents = "\u{e9}".repeat(MAX_TYPE_CHARS);
        assert!(check_args("type", &json!({ "text": accents })).is_ok());
        let long = "a".repeat(MAX_TYPE_CHARS + 1);
        let err = check_args("type", &json!({ "text": long })).unwrap_err();
        assert_eq!(err.code(), "invalid_args");
        assert!(err.to_string().contains("2000 characters"), "{err}");
        assert!(check_args("key", &json!({ "keys": "a ".repeat(3000) })).is_ok());
    }

    #[test]
    fn imessage_poll_is_short_and_send_is_not() {
        assert!(is_short_request(IMESSAGE_POLL));
        assert!(is_short_request("screenshot"));
        assert!(is_short_request(CONTROL_STATUS));
        assert!(!is_short_request(IMESSAGE_SEND));
        assert!(!is_short_request("click"));
        // Neither is a control request: no bot action, but not a helper state change either.
        assert!(!is_control(IMESSAGE_POLL) && !is_control(IMESSAGE_SEND));
    }

    #[test]
    fn reset_banners_is_control_and_boot_id_is_read() {
        assert!(is_control(CONTROL_RESET_BANNERS));
        let st: HelperStatus = serde_json::from_value(json!({ "bootId": "b1" })).unwrap();
        assert_eq!(st.boot_id.as_deref(), Some("b1"));
        let old: HelperStatus = serde_json::from_value(json!({})).unwrap();
        assert_eq!(old.boot_id, None);
    }
}
