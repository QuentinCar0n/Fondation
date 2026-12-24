//! Toasts about the machine and its providers: a provider updated since the last launch
//! (`ProviderUpdateToasts.swift`), requests that take too long (`SlowRequestWatch` of
//! `Toasts.swift`).

use std::collections::HashMap;

/// First probe after the start, then between two (ms). Only while the app is in front.
pub const SLOW_FIRST_MS: u32 = 3_000;
pub const SLOW_EVERY_MS: u32 = 20_000;
/// A request is slow from here (ms), and given up after this.
pub const SLOW_MS: u32 = 2_000;
pub const BUSY_MS: u32 = 10_000;

/// A provider as the machine lists it.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProviderRelease {
    pub instance_id: String,
    pub label: String,
    pub version: Option<String>,
    pub available: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DaemonToast {
    pub title: String,
    pub detail: Option<String>,
    /// An error, else a success.
    pub failed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProviderReleases {
    pub toasts: Vec<DaemonToast>,
    /// To keep for the next launch (`fondation.providerVersions`).
    pub versions: HashMap<String, String>,
}

/// "A", "A and B", "A, B, and C".
fn list(names: &[&str]) -> String {
    match names {
        [] => String::new(),
        [one] => (*one).into(),
        [a, b] => format!("{a} and {b}"),
        [first @ .., last] => format!("{}, and {last}", first.join(", ")),
    }
}

/// `before`: the versions of the launch before, by instance. One not seen before says nothing.
#[uniffi::export]
pub fn provider_releases(
    providers: Vec<ProviderRelease>,
    before: HashMap<String, String>,
) -> ProviderReleases {
    let known = |p: &&ProviderRelease| before.contains_key(&p.instance_id);
    let is_new = |p: &&ProviderRelease| {
        p.available && p.version.is_some() && p.version.as_ref() != before.get(&p.instance_id)
    };
    let updated: Vec<_> = providers.iter().filter(known).filter(is_new).collect();
    let mut toasts = Vec::new();
    let text = |title, detail: &str| DaemonToast {
        title,
        detail: Some(detail.into()),
        failed: false,
    };
    match updated[..] {
        [] => {}
        [p] => toasts.push(text(
            format!(
                "{} updated: {}",
                p.label,
                p.version.as_deref().unwrap_or("")
            ),
            "New sessions will use the updated provider.",
        )),
        ref several => {
            let names: Vec<_> = several.iter().map(|p| p.label.as_str()).collect();
            toasts.push(text(
                format!("{} updated", list(&names)),
                "New sessions will use the updated providers.",
            ));
        }
    }
    for p in providers.iter().filter(known).filter(|p| !p.available) {
        let name = match &p.version {
            Some(v) => format!("{} {v}", p.label),
            None => p.label.clone(),
        };
        toasts.push(DaemonToast {
            title: format!("{name} update failed"),
            detail: None,
            failed: true,
        });
    }
    let mut versions = before;
    for p in providers {
        if let Some(v) = p.version {
            versions.insert(p.instance_id, v);
        }
    }
    ProviderReleases { toasts, versions }
}

/// How long a probe took.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ProbeTime {
    /// "api/health".
    pub path: String,
    pub ms: u32,
    /// Given up: the machine took the request and did not answer.
    pub timed_out: bool,
}

/// What to show of the probes. A toast that is on screen and not here leaves.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SlowRequests {
    /// "Fondation on Desk was too busy to answer."; closes by itself after a while.
    pub busy: Option<DaemonToast>,
    /// "Some requests are slow"; stays until they are not.
    pub slow: Option<DaemonToast>,
    /// "GET /api/shell  2,340 ms", behind "Show requests".
    pub requests: Vec<String>,
}

/// `host`: the name of the machine. `slow_ms`, `busy_ms`: the constants, or what a test sets.
#[uniffi::export]
pub fn slow_requests(
    probes: Vec<ProbeTime>,
    host: &str,
    slow_ms: u32,
    busy_ms: u32,
) -> SlowRequests {
    let requests: Vec<_> = probes
        .iter()
        .filter(|p| p.ms >= slow_ms)
        .map(|p| format!("GET /{}  {} ms", p.path, p.ms))
        .collect();
    let toast = |title: String, detail: String| DaemonToast {
        title,
        detail: Some(detail),
        failed: false,
    };
    let busy = probes.iter().any(|p| p.timed_out).then(|| {
        toast(
            format!("Fondation on {host} was too busy to answer."),
            format!(
                "Its requests are taking longer than {} seconds.",
                busy_ms / 1000
            ),
        )
    });
    let slow = (busy.is_none() && !requests.is_empty()).then(|| {
        toast(
            "Some requests are slow".into(),
            "The server is taking longer than usual to answer.".into(),
        )
    });
    SlowRequests {
        busy,
        slow,
        requests,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn provider(id: &str, version: Option<&str>, available: bool) -> ProviderRelease {
        ProviderRelease {
            instance_id: id.into(),
            label: id.to_uppercase(),
            version: version.map(Into::into),
            available,
        }
    }

    fn before(pairs: &[(&str, &str)]) -> HashMap<String, String> {
        pairs
            .iter()
            .map(|(a, b)| (a.to_string(), b.to_string()))
            .collect()
    }

    #[test]
    fn a_provider_with_another_version_was_updated() {
        let now = vec![
            provider("a", Some("2"), true),
            provider("b", Some("1"), true),
        ];
        let r = provider_releases(now, before(&[("a", "1"), ("b", "1"), ("gone", "9")]));
        assert_eq!(r.toasts.len(), 1);
        assert_eq!(r.toasts[0].title, "A updated: 2");
        assert_eq!(r.versions, before(&[("a", "2"), ("b", "1"), ("gone", "9")]));
        // The first launch only takes note.
        let first = provider_releases(vec![provider("a", Some("2"), true)], HashMap::new());
        assert!(first.toasts.is_empty() && first.versions.len() == 1);
    }

    #[test]
    fn several_updates_are_one_toast_and_each_failure_its_own() {
        let old = before(&[("a", "1"), ("b", "1"), ("c", "1"), ("d", "1"), ("e", "1")]);
        let r = provider_releases(
            vec![
                provider("a", Some("2"), true),
                provider("b", Some("2"), true),
                provider("c", Some("2"), true),
                provider("d", Some("3"), false),
                provider("e", None, false),
            ],
            old,
        );
        let titles: Vec<_> = r.toasts.iter().map(|t| t.title.as_str()).collect();
        assert_eq!(
            titles,
            [
                "A, B, and C updated",
                "D 3 update failed",
                "E update failed"
            ]
        );
        assert!(!r.toasts[0].failed && r.toasts[1].failed);
        assert_eq!(list(&["A", "B"]), "A and B");
    }

    #[test]
    fn a_machine_too_busy_hides_the_slow_requests() {
        let probe = |path: &str, ms, timed_out| ProbeTime {
            path: path.into(),
            ms,
            timed_out,
        };
        let fast = slow_requests(
            vec![probe("api/health", 12, false)],
            "Desk",
            SLOW_MS,
            BUSY_MS,
        );
        assert_eq!((fast.busy, fast.slow, fast.requests.len()), (None, None, 0));
        let slow = slow_requests(
            vec![probe("api/shell", 2_340, false)],
            "Desk",
            SLOW_MS,
            BUSY_MS,
        );
        assert_eq!(slow.requests, ["GET /api/shell  2340 ms"]);
        assert!(slow.slow.is_some() && slow.busy.is_none());
        let busy = slow_requests(
            vec![probe("api/shell", 10_001, true)],
            "Desk",
            SLOW_MS,
            BUSY_MS,
        );
        assert_eq!(
            busy.busy.unwrap().title,
            "Fondation on Desk was too busy to answer."
        );
        assert!(busy.slow.is_none());
    }
}
