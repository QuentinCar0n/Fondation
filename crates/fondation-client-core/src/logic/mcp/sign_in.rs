//! The sign-in to an MCP server (`FondationAPI+McpSignIn.swift`, `McpSignInCard`,
//! `MobileMcpSignIn.swift`): the notice of the thread, the sheet, the calls.

use std::sync::{Arc, Mutex, MutexGuard};

use serde::Deserialize;
use serde_json::{Value, json};

use crate::logic::plan::CallPlan;
use crate::logic::state::{DeviceState, StateError};
use crate::logic::swift::{self, str_of};

/// The state of one server.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize, uniffi::Record)]
pub struct McpSignInState {
    pub name: String,
    /// `signed-in`, `signed-out`, `no-sign-in`, `unreachable`.
    pub sign_in: String,
    /// `turned-off`, `runs-locally`, `insecure-address`, `uses-headers`.
    pub unavailable: Option<String>,
    pub signed_in_at_ms: Option<i64>,
}

/// The answer of `McpCall::States`; none: keep the ones on screen.
#[uniffi::export]
pub fn mcp_sign_in_states(json: String) -> Option<Vec<McpSignInState>> {
    #[derive(Deserialize)]
    struct Servers {
        servers: Vec<McpSignInState>,
    }
    serde_json::from_str::<Servers>(&json)
        .ok()
        .map(|s| s.servers)
}

/// The answer of `McpCall::Check`.
#[uniffi::export]
pub fn mcp_sign_in_state(status: u16, body: String) -> Option<McpSignInState> {
    (status == 200).then(|| serde_json::from_str(&body).ok())?
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum McpCall {
    States,
    /// "Check again": asks the server, and renews its token.
    Check {
        server: String,
    },
    /// Revokes the tokens and forgets them. Read `States` afterwards.
    SignOut {
        server: String,
    },
    /// The settings of every server, for `mcp_turn_off_plan`.
    Servers,
}

fn oauth(what: &str, body: Value) -> CallPlan {
    CallPlan::post(format!("/api/mcp-oauth/{what}"), body).seconds(30)
}

#[uniffi::export]
pub fn mcp_plan(call: McpCall) -> CallPlan {
    match call {
        McpCall::States => CallPlan::get("/api/mcp-oauth/servers").seconds(30),
        McpCall::Check { server } => oauth("check", json!({ "server": server })),
        McpCall::SignOut { server } => oauth("sign-out", json!({ "server": server })),
        McpCall::Servers => CallPlan::get("/api/mcp-servers"),
    }
}

/// "Turn off Linear": the settings of the server, unchanged but off. `servers_json`: the answer
/// of `McpCall::Servers`. None for a server Fondation does not give to the agents.
#[uniffi::export]
pub fn mcp_turn_off_plan(servers_json: String, server: String) -> Option<CallPlan> {
    let v: Value = serde_json::from_str(&servers_json).ok()?;
    let mut own = v
        .as_array()?
        .iter()
        .find(|s| s["name"] == server.as_str())?
        .clone();
    own.as_object_mut()?.insert("enabled".into(), json!(false));
    Some(CallPlan::post("/api/mcp-servers", own))
}

/// Why a call failed; none when it worked.
#[uniffi::export]
pub fn mcp_error_text(status: u16, body: String) -> Option<String> {
    match status {
        200 => None,
        0 => Some("Couldn't reach this environment.".into()),
        _ => {
            let o = swift::json_object(&body).unwrap_or_default();
            let detail = str_of(&o, "detail").unwrap_or("Something went wrong. Try again.");
            Some(detail.into())
        }
    }
}

// ---- The notice in a thread ----

const DONE: &str = "fondation.mcp.signin.done";
const MUTED: &str = "fondation.mcp.signin.muted";

fn listed(state: &DeviceState, key: &str, server: &str) -> bool {
    let list = state.pref(key);
    let list = list.as_ref().and_then(Value::as_str).unwrap_or("");
    !server.is_empty() && list.split('\n').any(|s| s == server)
}

fn add(state: &DeviceState, key: &str, server: &str) -> Result<(), StateError> {
    if server.is_empty() || listed(state, key, server) {
        return Ok(());
    }
    let list = state.pref(key);
    let list = list.as_ref().and_then(Value::as_str).unwrap_or("");
    let sep = if list.is_empty() { "" } else { "\n" };
    state.set_pref(key, json!(format!("{list}{sep}{server}")))
}

/// A sign-in worked: the notices of this server on this device say so.
#[uniffi::export]
pub fn mark_mcp_signed_in(state: &DeviceState, server: String) -> Result<(), StateError> {
    add(state, DONE, &server)
}

/// "Don't ask again".
#[uniffi::export]
pub fn mute_mcp_sign_in(state: &DeviceState, server: String) -> Result<(), StateError> {
    add(state, MUTED, &server)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum McpNoticeState {
    /// Opens the sheet.
    Asks,
    SignedIn,
    TurnedOff,
    /// Hidden on a phone; a quiet line on a desktop.
    Muted,
}

/// The notice "a server needs a sign-in" (`TimelineCard::McpSignIn`).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct McpNotice {
    pub state: McpNoticeState,
    /// "Sign in to Linear".
    pub title: String,
    /// The row of a phone: what the agent wanted, else "Linear needs a sign-in".
    pub label: String,
    /// At its right: "Sign in", "Signed in", "Turned off".
    pub status: String,
    /// The line of a desktop once it asks nothing: "Signed in to Linear".
    pub line: String,
    pub spoken: String,
    pub hint: String,
}

/// `live`: the state of the server, when it was read (else ask `McpCall::Check`). `turned_off`:
/// it was turned off from this notice, or its settings say it is off.
#[uniffi::export]
pub fn mcp_notice(
    state: &DeviceState,
    server: String,
    summary: Option<String>,
    live: Option<McpSignInState>,
    turned_off: bool,
) -> McpNotice {
    use McpNoticeState::*;
    let is = |field: fn(&McpSignInState) -> Option<&str>, value| {
        live.as_ref().and_then(field) == Some(value)
    };
    let kind = if is(|s| Some(&s.sign_in), "signed-in") || listed(state, DONE, &server) {
        SignedIn
    } else if turned_off || is(|s| s.unavailable.as_deref(), "turned-off") {
        TurnedOff
    } else if listed(state, MUTED, &server) {
        Muted
    } else {
        Asks
    };
    let title = format!("Sign in to {server}");
    let label = summary.filter(|s| !s.is_empty());
    let label = label.unwrap_or_else(|| format!("{server} needs a sign-in"));
    let (status, line, spoken) = match kind {
        SignedIn => (
            "Signed in",
            format!("Signed in to {server}"),
            format!("{label}, signed in"),
        ),
        TurnedOff => (
            "Turned off",
            format!("{server} is turned off"),
            format!("{label}, turned off"),
        ),
        Asks | Muted => (
            "Sign in",
            format!("{server} needs a sign-in in Fondation"),
            title.clone(),
        ),
    };
    McpNotice {
        state: kind,
        title,
        label,
        status: status.into(),
        line,
        spoken,
        hint: match kind {
            Asks | Muted => "Opens the sign-in. Long press to copy.",
            _ => "Long press to copy.",
        }
        .into(),
    }
}

// ---- The sheet ----

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, uniffi::Enum)]
pub enum McpSheetPhase {
    #[default]
    Idle,
    /// "Starting the sign-in…".
    Starting,
    /// The page can be opened, and its address pasted.
    Ready,
    /// "Finishing…".
    Finishing,
    Done,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct McpSheetView {
    pub phase: McpSheetPhase,
    /// The page to open in the browser, and to copy.
    pub page_url: Option<String>,
    pub error: Option<String>,
    /// Nothing started: "Try again" in the place of "Finish sign-in".
    pub try_again: bool,
}

/// One opening of the sheet "Sign in to <server>".
#[derive(uniffi::Object)]
pub struct McpSignInSheet {
    server: String,
    view: Mutex<McpSheetView>,
}

impl McpSignInSheet {
    fn lock(&self) -> MutexGuard<'_, McpSheetView> {
        self.view.lock().unwrap_or_else(|p| p.into_inner())
    }
}

#[uniffi::export]
impl McpSignInSheet {
    #[uniffi::constructor]
    pub fn new(server: String) -> Arc<Self> {
        Arc::new(Self {
            server,
            view: Mutex::default(),
        })
    }

    pub fn view(&self) -> McpSheetView {
        self.lock().clone()
    }

    /// A desktop calls it when the sheet opens, a phone at the first "Open sign-in page". None
    /// when a call is under way, or the page is known already: open it again.
    pub fn start(&self) -> Option<CallPlan> {
        let mut v = self.lock();
        if v.phase != McpSheetPhase::Idle {
            return None;
        }
        *v = McpSheetView {
            phase: McpSheetPhase::Starting,
            ..Default::default()
        };
        Some(oauth("sign-in/start", json!({ "server": self.server })))
    }

    /// The answer of `start`. The page to open, or none and `view` says why.
    pub fn started(&self, status: u16, body: String) -> Option<String> {
        let o = swift::json_object(&body).unwrap_or_default();
        // The page opens in the browser: only a web page may.
        let page = str_of(&o, "authorization_url").and_then(super::app::web_url);
        let error = mcp_error_text(status, body);
        let mut v = self.lock();
        *v = match (error, page) {
            (None, Some(url)) => McpSheetView {
                phase: McpSheetPhase::Ready,
                page_url: Some(url),
                ..Default::default()
            },
            (error, _) => McpSheetView {
                error: Some(error.unwrap_or_else(|| {
                    format!("Couldn't find how to sign in to {}.", self.server)
                })),
                try_again: true,
                ..Default::default()
            },
        };
        v.page_url.clone()
    }

    /// The browser did not open.
    pub fn page_not_opened(&self) {
        self.lock().error = Some("Could not open the sign-in page.".into());
    }

    /// `address`: the page the browser ended on. None: empty, or not the moment.
    pub fn finish(&self, address: String) -> Option<CallPlan> {
        let address = swift::trim(&address);
        let mut v = self.lock();
        if v.phase != McpSheetPhase::Ready || address.is_empty() {
            return None;
        }
        v.phase = McpSheetPhase::Finishing;
        v.error = None;
        let body = json!({ "server": self.server, "callback_url": address });
        Some(oauth("sign-in/complete", body))
    }

    /// The answer of `finish`. True: call `mark_mcp_signed_in`, read `McpCall::States` and close.
    /// False: the address can be corrected and sent again.
    pub fn finished(&self, status: u16, body: String) -> bool {
        let error = mcp_error_text(status, body);
        let mut v = self.lock();
        let done = error.is_none();
        v.phase = if done {
            McpSheetPhase::Done
        } else {
            McpSheetPhase::Ready
        };
        v.error = error.map(|e| match e.as_str() {
            "" => "The sign-in couldn't continue. Try again.".into(),
            _ => e,
        });
        done
    }
}
