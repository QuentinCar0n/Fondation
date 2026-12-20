//! Reconnect delays, same curve as `ReconnectBackoff.swift`: 0.3 s first, then 1 s * 2^(n-2),
//! capped at 8 s (2 s when the host is offline), plus 0 to 25 % jitter.

use std::time::Duration;

#[derive(Debug, Default)]
pub(crate) struct Backoff {
    failures: u32,
}

impl Backoff {
    /// Delay before the next attempt. `random` is in `0.0..=1.0` and scales the jitter.
    pub fn next(&mut self, host_offline: bool, random: f64) -> Duration {
        self.failures = self.failures.saturating_add(1);
        let base = if self.failures == 1 {
            0.3
        } else {
            let exp = (self.failures - 2).min(10);
            f64::from(1u32 << exp)
        };
        let cap = if host_offline { 2.0 } else { 8.0 };
        let jitter = 1.0 + 0.25 * random.clamp(0.0, 1.0);
        Duration::from_secs_f64(base.min(cap) * jitter)
    }

    pub fn reset(&mut self) {
        self.failures = 0;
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

#[cfg(test)]
mod tests {
    use super::*;

    fn ms(d: Duration) -> u128 {
        d.as_millis()
    }

    #[test]
    fn curve_without_jitter() {
        let mut b = Backoff::default();
        let got: Vec<u128> = (0..6).map(|_| ms(b.next(false, 0.0))).collect();
        assert_eq!(got, [300, 1000, 2000, 4000, 8000, 8000]);
    }

    #[test]
    fn host_offline_caps_at_two_seconds() {
        let mut b = Backoff::default();
        for _ in 0..4 {
            b.next(false, 0.0);
        }
        assert_eq!(ms(b.next(true, 0.0)), 2000);
    }

    #[test]
    fn jitter_adds_up_to_a_quarter() {
        let mut b = Backoff::default();
        b.next(false, 0.0);
        assert_eq!(ms(b.next(false, 1.0)), 1250);
    }

    #[test]
    fn reset_starts_over() {
        let mut b = Backoff::default();
        for _ in 0..5 {
            b.next(false, 0.0);
        }
        b.reset();
        assert_eq!(ms(b.next(false, 0.0)), 300);
    }

    #[test]
    fn random_unit_is_in_range() {
        for _ in 0..100 {
            let r = random_unit();
            assert!((0.0..1.0).contains(&r));
        }
    }
}
