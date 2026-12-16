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
    )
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
}
