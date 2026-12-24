//! NETWORK: what the state of a connection means for the screens. The connection itself is in
//! `crate::transport`, `crate::stream` and `crate::connect`.

mod computers;
mod link_map;
mod long_poll;
mod relaunch;

pub use computers::*;
pub use link_map::*;
pub use long_poll::*;
pub use relaunch::*;

use super::shell::{DaemonFit, daemon_fit};
use super::swift;
use crate::logic::machine_words::words;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectionPhase {
    Connected,
    /// The first try, nothing to show yet.
    Connecting,
    /// Old content is on the screen.
    Reconnecting,
    Unavailable,
}

/// `stale`: the content comes from the copy on the device. It never counts as connected.
#[uniffi::export]
pub fn connection_phase(
    connected: bool,
    has_shell: bool,
    stale: bool,
    attempted: bool,
) -> ConnectionPhase {
    match (connected && !stale, has_shell, attempted) {
        (true, ..) => ConnectionPhase::Connected,
        (_, true, _) => ConnectionPhase::Reconnecting,
        (_, false, false) => ConnectionPhase::Connecting,
        (_, false, true) => ConnectionPhase::Unavailable,
    }
}

/// Where an environment is reached: its host and port, or "Fondation Connect" for a tunnel, whose
/// local port says nothing.
#[uniffi::export]
pub fn environment_route_label(endpoint: String) -> String {
    let host = endpoint
        .split_once("://")
        .map(|(_, rest)| rest.split(['/', '?', '#']).next().unwrap_or(""))
        .map(|place| place.rsplit('@').next().unwrap_or(place))
        .filter(|place| !place.is_empty())
        .unwrap_or(&endpoint);
    let local = ["127.0.0.1", "localhost", "[::1]", "::1"];
    if local.iter().any(|l| host.starts_with(l)) {
        "Fondation Connect".into()
    } else {
        host.into()
    }
}

/// "Update Fondation on Studio": this app and the machine cannot work together.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UpdateNotice {
    pub title: String,
    pub message: String,
    /// This app is the one to update, not the machine.
    pub this_app: bool,
}

/// `machine` and `version`: name and daemon version of the environment.
#[uniffi::export]
pub fn update_notice(
    protocol: u16,
    min_protocol: Option<u16>,
    machine: String,
    version: String,
) -> Option<UpdateNotice> {
    let machine = if machine.is_empty() {
        words("the Mac")
    } else {
        machine
    };
    match daemon_fit(protocol, min_protocol.unwrap_or(1)) {
        DaemonFit::DaemonTooOld => Some(UpdateNotice {
            title: format!("Update Fondation on {machine}"),
            message: format!(
                "{machine} runs Fondation {version}, too old for this app. Update Fondation on \
                 {machine}, then reconnect."
            ),
            this_app: false,
        }),
        DaemonFit::AppTooOld => Some(UpdateNotice {
            title: "Update this app".into(),
            message: format!(
                "{machine} runs Fondation {version}, which no longer works with this version of \
                 the app. Update this app, then reconnect."
            ),
            this_app: true,
        }),
        DaemonFit::Fits | DaemonFit::Differs => None,
    }
}

/// Why a request got no answer.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum RequestSilence {
    TimedOut,
    /// Refused, or the host was not found.
    NotRunning,
    NoNetwork,
    Other {
        cause: String,
    },
}

#[uniffi::export]
pub fn request_silence_text(silence: RequestSilence) -> String {
    let why = match &silence {
        RequestSilence::TimedOut => "timed out",
        RequestSilence::NotRunning => "Fondation is not running",
        RequestSilence::NoNetwork => "no network",
        RequestSilence::Other { cause } => cause,
    };
    format!("Could not reach the server ({why}).")
}

/// The text of a refusal: the machine's `error` or `message`, a plain body of 300 characters at
/// most, else the status.
#[uniffi::export]
pub fn request_refusal_text(status: u16, body: String) -> String {
    if status == 401 {
        return "The server refused this app's credentials. Pair this device again or restart \
                Fondation."
            .into();
    }
    daemon_error_text(&body).unwrap_or_else(|| format!("The server answered HTTP {status}."))
}

fn daemon_error_text(body: &str) -> Option<String> {
    if let Some(o) = swift::json_object(body) {
        let text = swift::str_of(&o, "error").or(swift::str_of(&o, "message"));
        if let Some(text) = text.filter(|t| !t.is_empty()) {
            return Some(text.into());
        }
    }
    let text = swift::trim(body);
    (!text.is_empty() && swift::count(text) <= 300).then(|| text.into())
}

/// What an app reads after each connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RefreshStep {
    /// These two together, without waiting for them before the next steps.
    ProvidersAndSettings,
    OpenThread,
    /// Files of the folder on screen, and git, of the active project.
    ActiveProject,
    /// `connection_scopes_plan`.
    ConnectionRights,
    SettledThreads,
    ArchivedThreadIds,
    /// Wait for `ProvidersAndSettings` here.
    WaitForProviders,
    RecentThreads,
    ModelCatalog,
}

/// The order of what is read once the shell is there. The active project is the one of the open
/// thread, else the first. `models_age_s`: since the models were read, none when they never were.
#[uniffi::export]
pub fn refresh_steps(
    has_open_thread: bool,
    has_project: bool,
    settled_was_loaded: bool,
    models_age_s: Option<u64>,
) -> Vec<RefreshStep> {
    use RefreshStep::*;
    [
        (ProvidersAndSettings, true),
        (OpenThread, has_open_thread),
        (ActiveProject, has_project),
        (ConnectionRights, true),
        (SettledThreads, settled_was_loaded),
        (ArchivedThreadIds, true),
        (WaitForProviders, true),
        (RecentThreads, true),
        (ModelCatalog, models_age_s.is_none_or(|s| s > 600)),
    ]
    .into_iter()
    .filter_map(|(step, needed)| needed.then_some(step))
    .collect()
}

/// Whether two addresses are the same machine: what is on the screen then stays through a
/// reconnection. Otherwise everything that belongs to the old one goes: the open thread and its
/// side chat, the lists, bots, outputs, live texts, and the retries under way.
/// `ports_of_this_computer`: true on a desktop, where the local daemon may come back on another
/// port; false on a phone, where each local port is the tunnel of another machine.
#[uniffi::export]
pub fn is_same_machine(a: String, b: String, ports_of_this_computer: bool) -> bool {
    let key = |url: &str| {
        let url = url.to_lowercase();
        let Some((scheme, rest)) = url.split_once("://").filter(|_| ports_of_this_computer) else {
            return url;
        };
        let at = rest.find(['/', '?', '#']).unwrap_or(rest.len());
        let (place, tail) = rest.split_at(at);
        let host = match place.strip_prefix('[') {
            Some(v6) => v6.split(']').next().unwrap_or(v6),
            None => place.split(':').next().unwrap_or(place),
        };
        match host {
            "127.0.0.1" | "localhost" | "::1" => format!("{scheme}://127.0.0.1{tail}"),
            _ => url,
        }
    };
    key(&a) == key(&b)
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::PROTOCOL_VERSION;

    #[test]
    fn a_stale_copy_is_never_connected() {
        use ConnectionPhase::*;
        assert_eq!(connection_phase(true, true, false, true), Connected);
        assert_eq!(connection_phase(true, true, true, true), Reconnecting);
        assert_eq!(connection_phase(false, false, false, false), Connecting);
        assert_eq!(connection_phase(false, true, true, false), Reconnecting);
        assert_eq!(connection_phase(false, false, false, true), Unavailable);
    }

    #[test]
    fn a_tunnel_hides_its_port() {
        for (endpoint, label) in [
            ("http://127.0.0.1:47001", "Fondation Connect"),
            ("http://localhost:1/x", "Fondation Connect"),
            ("http://[::1]:80", "Fondation Connect"),
            ("https://studio.ts.net:7433/api", "studio.ts.net:7433"),
            ("https://studio.ts.net", "studio.ts.net"),
            ("studio", "studio"),
        ] {
            assert_eq!(environment_route_label(endpoint.into()), label);
        }
    }

    #[test]
    fn compatibility_follows_both_ranges() {
        let notice =
            |protocol, min, name: &str| update_notice(protocol, min, name.into(), "9.9.0".into());
        assert_eq!(notice(PROTOCOL_VERSION, None, "Studio"), None);
        assert_eq!(notice(PROTOCOL_VERSION + 1, Some(1), "Studio"), None);
        let old = notice(0, None, "Studio").unwrap();
        assert_eq!(old.title, "Update Fondation on Studio");
        assert_eq!(
            old.message,
            "Studio runs Fondation 9.9.0, too old for this app. Update Fondation on Studio, then reconnect."
        );
        let new = notice(PROTOCOL_VERSION + 1, Some(PROTOCOL_VERSION + 1), "").unwrap();
        assert!(
            new.this_app
                && new
                    .message
                    .starts_with("the Mac runs Fondation 9.9.0, which")
        );
    }

    #[test]
    fn failures_say_their_reason() {
        let text = |status, body: &str| request_refusal_text(status, body.into());
        assert_eq!(text(409, r#"{"error":"busy"}"#), "busy");
        assert_eq!(text(409, r#"{"message":"later"}"#), "later");
        assert_eq!(text(500, " boom\n"), "boom");
        assert_eq!(text(500, &"x".repeat(301)), "The server answered HTTP 500.");
        assert_eq!(text(500, ""), "The server answered HTTP 500.");
        assert!(text(401, r#"{"error":"x"}"#).starts_with("The server refused this app's"));
        assert_eq!(
            request_silence_text(RequestSilence::NotRunning),
            "Could not reach the server (Fondation is not running)."
        );
        let cause = "TLS".to_string();
        assert_eq!(
            request_silence_text(RequestSilence::Other { cause }),
            "Could not reach the server (TLS)."
        );
    }

    #[test]
    fn a_connection_reads_what_is_needed() {
        use RefreshStep::*;
        let first = refresh_steps(false, false, false, None);
        assert_eq!(
            first,
            [
                ProvidersAndSettings,
                ConnectionRights,
                ArchivedThreadIds,
                WaitForProviders,
                RecentThreads,
                ModelCatalog
            ]
        );
        let again = refresh_steps(true, true, true, Some(600));
        assert_eq!(again.len(), 8);
        assert_eq!(again[1..3], [OpenThread, ActiveProject]);
        assert!(!again.contains(&ModelCatalog));
    }

    #[test]
    fn the_local_daemon_may_change_its_port() {
        let same = |a: &str, b: &str, desktop| is_same_machine(a.into(), b.into(), desktop);
        assert!(same("http://127.0.0.1:7433", "http://localhost:7434", true));
        assert!(!same(
            "http://127.0.0.1:7433",
            "http://127.0.0.1:7434",
            false
        ));
        assert!(same("http://[::1]:1", "http://127.0.0.1:2", true));
        assert!(!same("http://studio:1", "http://studio:2", true));
        assert!(same("http://Studio:1", "http://studio:1", false));
    }
}
