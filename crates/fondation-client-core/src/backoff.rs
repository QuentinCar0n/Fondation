//! Reconnect delays, the curve of `ReconnectBackoff.swift`: a short first retry, then
//! `base * 2^(failures - 1)` up to a cap (2 s when the host is offline), plus 0 to 25 % jitter.
//! During the 15 s after a working link was lost, tries stay at most 0.5 s apart: that is most
//! often a daemon that restarts.

use std::time::Duration;

use tokio::time::Instant;

const RESTART_WINDOW: Duration = Duration::from_secs(15);
const RESTART_RETRY: Duration = Duration::from_millis(500);
const HOST_OFFLINE_CAP: f64 = 2.0;

#[derive(Debug)]
pub(crate) struct Backoff {
    base: f64,
    cap: f64,
    first: f64,
    failures: u32,
    /// A link works now.
    up: bool,
    /// When the last working link was lost.
    lost_at: Option<Instant>,
}

impl Backoff {
    fn new(base: f64, cap: f64, first: f64) -> Self {
        Backoff {
            base,
            cap,
            first,
            failures: 0,
            up: false,
            lost_at: None,
        }
    }

    /// The event stream (`syncBackoff` of `FondationAPI.swift`).
    pub fn stream() -> Self {
        Self::new(0.4, 2.0, 0.02)
    }

    /// The relay tunnel (`AccountRelayTunnel.swift`).
    pub fn tunnel() -> Self {
        Self::new(1.0, 8.0, 0.3)
    }

    /// Delay before the next attempt. `random` is in `0.0..=1.0` and scales the jitter.
    pub fn next(&mut self, host_offline: bool, random: f64) -> Duration {
        self.failures = self.failures.saturating_add(1);
        let raw = if self.failures == 1 {
            self.first
        } else {
            let cap = if host_offline {
                HOST_OFFLINE_CAP
            } else {
                self.cap
            };
            (self.base * f64::from(1u32 << (self.failures - 1).min(16))).min(cap)
        };
        let jitter = 1.0 + 0.25 * random.clamp(0.0, 1.0);
        let delay = Duration::from_secs_f64(raw * jitter);
        restart_aware(delay, self.lost_at.map(|t| t.elapsed()))
    }

    /// Failures since the last working link.
    pub fn failures(&self) -> u32 {
        self.failures
    }

    pub fn reset(&mut self) {
        self.failures = 0;
    }

    /// The link works.
    pub fn link_up(&mut self) {
        self.up = true;
    }

    /// The link ended. Counts only for one that worked.
    pub fn link_lost(&mut self) {
        if std::mem::take(&mut self.up) {
            self.lost_at = Some(Instant::now());
        }
    }
}

/// `delay`, shortened while a working link was lost less than `RESTART_WINDOW` ago.
fn restart_aware(delay: Duration, since_lost: Option<Duration>) -> Duration {
    match since_lost {
        Some(d) if d < RESTART_WINDOW => delay.min(RESTART_RETRY),
        _ => delay,
    }
}

/// Jitter source: no need for a crypto-grade or seeded generator.
pub(crate) fn random_unit() -> f64 {
    use std::hash::{BuildHasher, Hasher};
    let bits = std::collections::hash_map::RandomState::new()
        .build_hasher()
        .finish();
    (bits >> 11) as f64 / (1u64 << 53) as f64
}

/// Written from `ReconnectBackoffTests.swift`.
#[cfg(test)]
mod tests {
    use super::*;

    fn ms(b: &mut Backoff, host_offline: bool, n: usize) -> Vec<u128> {
        (0..n)
            .map(|_| b.next(host_offline, 0.0).as_millis())
            .collect()
    }

    #[test]
    fn the_two_curves_without_jitter() {
        assert_eq!(
            ms(&mut Backoff::tunnel(), false, 6),
            [300, 2000, 4000, 8000, 8000, 8000]
        );
        assert_eq!(
            ms(&mut Backoff::stream(), false, 6),
            [20, 800, 1600, 2000, 2000, 2000]
        );
    }

    #[test]
    fn host_offline_caps_at_two_seconds() {
        assert_eq!(ms(&mut Backoff::tunnel(), true, 4), [300, 2000, 2000, 2000]);
    }

    #[test]
    fn jitter_adds_up_to_a_quarter() {
        let mut b = Backoff::tunnel();
        b.next(false, 0.0);
        assert_eq!(b.next(false, 5.0).as_millis(), 2500);
    }

    #[test]
    fn reset_starts_over_and_many_failures_do_not_overflow() {
        let mut b = Backoff::tunnel();
        ms(&mut b, false, 10_000);
        assert_eq!(ms(&mut b, false, 1), [8000]);
        b.reset();
        assert_eq!(ms(&mut b, false, 1), [300]);
    }

    #[tokio::test(start_paused = true)]
    async fn the_restart_window_keeps_tries_half_a_second_apart() {
        for mut b in [Backoff::stream(), Backoff::tunnel()] {
            // A link that never worked changes nothing.
            b.link_lost();
            b.next(false, 0.0);
            assert!(b.next(false, 0.0) > RESTART_RETRY);
            b.reset();
            b.link_up();
            b.link_lost();
            let first = b.next(false, 0.0);
            assert_eq!(first.as_secs_f64(), b.first, "a shorter delay is kept");
            assert!((0..8).all(|_| b.next(false, 1.0) == RESTART_RETRY));
            tokio::time::advance(RESTART_WINDOW).await;
            assert_eq!(b.next(false, 0.0).as_secs_f64(), b.cap);
        }
    }

    #[test]
    fn random_unit_is_in_range() {
        for _ in 0..100 {
            let r = random_unit();
            assert!((0.0..1.0).contains(&r));
        }
    }
}
