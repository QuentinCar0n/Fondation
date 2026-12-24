//! The state of the connection as every screen says it (`ConnectionPresence.swift`,
//! `ConnectionTrouble`): nothing for a short drop, then one line, then a card.

use crate::logic::machine_words::words;
use std::sync::{Arc, Mutex, MutexGuard};

/// A drop shorter than this never shows.
const GRACE_MS: i64 = 3_000;
/// After this long down, the line becomes the offline card.
const OFFLINE_AFTER_MS: i64 = 20_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectionLevel {
    Calm,
    Reconnecting,
    Offline,
}

/// What to show now.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ConnectionWords {
    pub level: ConnectionLevel,
    /// `Reconnecting to Studio`, `Studio is offline`, `This phone is offline`; `None` when calm.
    pub title: Option<String>,
    /// `Reconnecting` or `Offline`, for a small pill.
    pub short: Option<String>,
    /// Time down, `0:12`.
    pub clock: String,
    /// Ask again then: the level changes by itself (Unix ms).
    pub next_change_ms: Option<i64>,
}

struct Link {
    down_since: Option<i64>,
    device_online: bool,
    ever_connected: bool,
}

/// Follows one connection.
#[derive(uniffi::Object)]
pub struct ConnectionPresence {
    link: Mutex<Link>,
    offline_after: i64,
}

impl ConnectionPresence {
    fn link(&self) -> MutexGuard<'_, Link> {
        self.link.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn with_offline_after(offline_after: i64) -> Self {
        ConnectionPresence {
            link: Mutex::new(Link {
                down_since: None,
                device_online: true,
                ever_connected: false,
            }),
            offline_after,
        }
    }
}

#[uniffi::export]
impl ConnectionPresence {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::with_offline_after(OFFLINE_AFTER_MS))
    }

    /// The latest state. `device_online` false: the device has no network at all. `lost_at_ms`:
    /// when the connection itself saw the drop, if known; the grace counts from there.
    pub fn update(
        &self,
        connected: bool,
        device_online: bool,
        now_ms: i64,
        lost_at_ms: Option<i64>,
    ) {
        let mut l = self.link();
        l.device_online = device_online;
        if connected {
            l.down_since = None;
            l.ever_connected = true;
        } else if l.down_since.is_none() {
            l.down_since = Some(lost_at_ms.unwrap_or(now_ms).min(now_ms));
        }
    }

    /// `machine`: its name, never an address (`machine_display_name`). `device`: `phone`,
    /// `tablet` or `PC`.
    pub fn words(&self, now_ms: i64, machine: String, device: String) -> ConnectionWords {
        let l = self.link();
        let elapsed = l.down_since.map_or(0, |t| (now_ms - t).max(0));
        let level = if l.down_since.is_none() || elapsed < GRACE_MS {
            ConnectionLevel::Calm
        } else if !l.device_online || elapsed >= self.offline_after {
            ConnectionLevel::Offline
        } else {
            ConnectionLevel::Reconnecting
        };
        let (title, short) = match level {
            ConnectionLevel::Calm => (None, None),
            ConnectionLevel::Reconnecting => {
                let verb = if l.ever_connected {
                    "Reconnecting"
                } else {
                    "Connecting"
                };
                (Some(format!("{verb} to {machine}")), Some("Reconnecting"))
            }
            ConnectionLevel::Offline if l.device_online => {
                (Some(format!("{machine} is offline")), Some("Offline"))
            }
            ConnectionLevel::Offline => {
                (Some(format!("This {device} is offline")), Some("Offline"))
            }
        };
        let s = elapsed / 1000;
        ConnectionWords {
            level,
            title,
            short: short.map(Into::into),
            clock: format!("{}:{:02}", s / 60, s % 60),
            next_change_ms: l.down_since.and_then(|t| {
                [GRACE_MS, self.offline_after]
                    .into_iter()
                    .map(|edge| t + edge)
                    .find(|at| *at > now_ms)
            }),
        }
    }
}

/// Why the machine cannot be reached.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectionTrouble {
    NoNetwork,
    MachineUnreachable { machine: String },
    RelayDown,
    NotRunning { machine: String },
    Other { text: String },
}

/// From what the app knows: the network, the last failure of the Connect tunnel and the last
/// error of a request. `None`: nothing explains it yet.
#[uniffi::export]
pub fn classify_connection_trouble(
    machine: String,
    network_available: bool,
    relay_failure: Option<String>,
    request_error: Option<String>,
) -> Option<ConnectionTrouble> {
    use ConnectionTrouble as T;
    if !network_available {
        return Some(T::NoNetwork);
    }
    let known = |text: Option<String>| {
        text.filter(|t| !t.is_empty())
            .map(|t| (t.to_lowercase(), t))
    };
    let has = |t: &str, words: &[&str]| words.iter().any(|w| t.contains(w));
    if let Some((r, text)) = known(relay_failure) {
        return Some(if r.contains("not reachable") {
            T::MachineUnreachable { machine }
        } else if has(&r, &["relay is offline", "relay login", "rate limit"]) {
            T::RelayDown
        } else {
            T::Other { text }
        });
    }
    let (e, text) = known(request_error)?;
    Some(
        if has(
            &e,
            &["could not connect to the server", "connection refused"],
        ) {
            T::NotRunning { machine }
        } else if has(&e, &["offline", "network connection was lost"]) {
            T::NoNetwork
        } else if e.contains("timed out") {
            T::MachineUnreachable { machine }
        } else {
            T::Other { text }
        },
    )
}

/// The line under the offline title.
#[uniffi::export]
pub fn connection_cause(trouble: Option<ConnectionTrouble>, device_online: bool) -> String {
    use ConnectionTrouble as T;
    let trouble = if device_online {
        trouble
    } else {
        Some(T::NoNetwork)
    };
    match trouble {
        None => "The app keeps retrying. Messages you send now wait on this device.".into(),
        Some(T::NoNetwork) => "This device is offline. Check Wi-Fi or cellular data.".into(),
        Some(T::MachineUnreachable { machine }) => {
            format!("{machine} may be asleep or offline. Wake it, or check that Fondation is open.")
        }
        Some(T::RelayDown) => "Fondation Connect is not answering. The app keeps retrying.".into(),
        Some(T::NotRunning { machine }) => {
            format!("Fondation is not running on {machine}, or it is asleep.")
        }
        Some(T::Other { text }) => text,
    }
}

/// The name of a machine: its label as saved, but never a loopback address. `relay_name`: the
/// account machine behind the Connect port.
#[uniffi::export]
pub fn machine_display_name(label: String, relay_name: Option<String>) -> String {
    let l = label.to_lowercase();
    let loopback = ["127.0.0.1", "localhost", "[::1]", "::1"]
        .iter()
        .any(|p| l.starts_with(p))
        || l.contains("://127.0.0.1")
        || l.contains("://localhost");
    if !loopback {
        return label;
    }
    relay_name
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| words("your Mac"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ConnectionLevel::*;

    const T0: i64 = 1_000_000_000;

    fn at(p: &ConnectionPresence, ms: i64) -> ConnectionWords {
        p.words(T0 + ms, "Mac".into(), "phone".into())
    }
    fn dropped() -> Arc<ConnectionPresence> {
        let p = ConnectionPresence::new();
        p.update(true, true, T0, None);
        p.update(false, true, T0, None);
        p
    }

    #[test]
    fn calm_while_connected() {
        let p = ConnectionPresence::new();
        p.update(true, true, T0, None);
        let w = at(&p, 100_000);
        assert_eq!(
            (w.level, w.title, w.short, w.next_change_ms),
            (Calm, None, None, None)
        );
    }

    #[test]
    fn short_drop_stays_calm() {
        let p = dropped();
        assert_eq!(at(&p, 2_900).level, Calm);
        p.update(true, true, T0 + 2_500, None);
        assert_eq!(at(&p, 10_000).level, Calm);
    }

    #[test]
    fn calm_then_reconnecting_then_offline() {
        let p = dropped();
        let levels = [1_000, 3_000, 19_900, 20_000].map(|t| at(&p, t).level);
        assert_eq!(levels, [Calm, Reconnecting, Reconnecting, Offline]);
        let w = at(&p, 5_000);
        assert_eq!(
            (w.title.as_deref(), w.short.as_deref()),
            (Some("Reconnecting to Mac"), Some("Reconnecting"))
        );
        let w = at(&p, 25_000);
        assert_eq!(
            (w.title.as_deref(), w.short.as_deref()),
            (Some("Mac is offline"), Some("Offline"))
        );
    }

    #[test]
    fn repeated_down_updates_keep_the_first_drop_time() {
        let p = ConnectionPresence::new();
        p.update(false, true, T0, None);
        p.update(false, true, T0 + 10_000, None);
        assert_eq!(at(&p, 12_000).clock, "0:12");
        assert_eq!(at(&p, 75_900).clock, "1:15");
        assert_eq!(at(&p, -3_000).clock, "0:00");
    }

    #[test]
    fn grace_counts_from_the_store_drop() {
        let p = ConnectionPresence::new();
        p.update(true, true, T0, None);
        p.update(false, true, T0 + 2_000, Some(T0));
        assert_eq!(at(&p, 3_000).level, Reconnecting);
        // A date in the future counts as now.
        let p = ConnectionPresence::new();
        p.update(false, true, T0, Some(T0 + 60_000));
        assert_eq!(at(&p, 3_000).level, Reconnecting);
    }

    #[test]
    fn device_without_network_goes_offline_after_grace() {
        let p = dropped();
        p.update(false, false, T0, None);
        assert_eq!((at(&p, 1_000).level, at(&p, 3_000).level), (Calm, Offline));
        assert_eq!(
            at(&p, 3_000).title.as_deref(),
            Some("This phone is offline")
        );
        // The machine still answers: nothing to say.
        p.update(true, false, T0, None);
        assert_eq!(at(&p, 30_000).level, Calm);
    }

    #[test]
    fn first_attempt_says_connecting() {
        let p = ConnectionPresence::new();
        p.update(false, true, T0, None);
        assert_eq!(at(&p, 4_000).title.as_deref(), Some("Connecting to Mac"));
        assert_eq!(at(&p, 21_000).title.as_deref(), Some("Mac is offline"));
        p.update(true, true, T0 + 31_000, None);
        p.update(false, true, T0 + 40_000, None);
        assert_eq!(
            (at(&p, 41_000).level, at(&p, 43_000).level),
            (Calm, Reconnecting)
        );
    }

    #[test]
    fn next_change_walks_the_edges() {
        let p = dropped();
        let next = [0, 3_000, 20_000].map(|t| at(&p, t).next_change_ms);
        assert_eq!(next, [Some(T0 + 3_000), Some(T0 + 20_000), None]);
        let p = ConnectionPresence::with_offline_after(5_000);
        p.update(false, true, T0, None);
        assert_eq!(
            (at(&p, 4_000).level, at(&p, 5_000).level),
            (Reconnecting, Offline)
        );
    }

    /// Written from `ConnectionTrouble`.
    #[test]
    fn the_cause_says_what_to_check() {
        let c = |net, relay: Option<&str>, error: Option<&str>| {
            classify_connection_trouble(
                "Studio".into(),
                net,
                relay.map(Into::into),
                error.map(Into::into),
            )
        };
        use ConnectionTrouble::*;
        let machine = || "Studio".to_string();
        assert_eq!(c(false, Some("x"), None), Some(NoNetwork));
        assert_eq!(
            c(true, Some("Host not reachable"), None),
            Some(MachineUnreachable { machine: machine() })
        );
        assert_eq!(
            c(true, Some("Rate limit hit"), Some("offline")),
            Some(RelayDown)
        );
        assert_eq!(
            c(true, Some("Odd"), None),
            Some(Other { text: "Odd".into() })
        );
        assert_eq!(
            c(true, Some(""), Some("Connection refused")),
            Some(NotRunning { machine: machine() })
        );
        assert_eq!(
            c(true, None, Some("The request timed out.")),
            Some(MachineUnreachable { machine: machine() })
        );
        assert_eq!(
            c(true, None, Some("The network connection was lost.")),
            Some(NoNetwork)
        );
        assert_eq!(c(true, None, None), None);
        assert!(connection_cause(None, false).contains("offline"));
        assert!(connection_cause(None, true).starts_with("The app keeps retrying."));
        assert_eq!(
            connection_cause(Some(Other { text: "Odd".into() }), true),
            "Odd"
        );
    }

    #[test]
    fn machine_name_is_never_an_address() {
        let name = |l: &str, r: Option<&str>| machine_display_name(l.into(), r.map(Into::into));
        assert_eq!(name("MacBook Pro", None), "MacBook Pro");
        assert_eq!(name("127.0.0.1", Some("Studio")), "Studio");
        assert_eq!(name("127.0.0.1:4100", Some("")), "your Mac");
        assert_eq!(name("http://LOCALHOST:3773", None), "your Mac");
    }
}
