//! Circuit breaker of an out-of-process extension: too many failures in a short window stop
//! it (`state: "tripped"`) until the user turns it off and on again.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

/// Result of recording a failure.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Trip {
    Ok,
    Tripped,
}

/// Trips after `max` failures within `window`.
#[derive(Debug, Clone)]
pub struct Breaker {
    window: Duration,
    max: u32,
    failures: VecDeque<Instant>,
}

impl Default for Breaker {
    /// Three failures in five minutes.
    fn default() -> Self {
        Self::new(Duration::from_secs(5 * 60), 3)
    }
}

impl Breaker {
    pub fn new(window: Duration, max: u32) -> Self {
        Self {
            window,
            max,
            failures: VecDeque::new(),
        }
    }

    /// Records a failure at `now`. Failures older than the window are forgotten.
    pub fn record_failure(&mut self, now: Instant) -> Trip {
        while let Some(first) = self.failures.front() {
            if now.saturating_duration_since(*first) > self.window {
                self.failures.pop_front();
            } else {
                break;
            }
        }
        self.failures.push_back(now);
        if self.failures.len() as u32 >= self.max {
            Trip::Tripped
        } else {
            Trip::Ok
        }
    }

    /// Forgets every failure (the user restarted the extension).
    pub fn reset(&mut self) {
        self.failures.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn three_failures_in_five_minutes_trip() {
        let mut b = Breaker::default();
        let t = Instant::now();
        assert_eq!(b.record_failure(t), Trip::Ok);
        assert_eq!(b.record_failure(t + Duration::from_secs(60)), Trip::Ok);
        assert_eq!(
            b.record_failure(t + Duration::from_secs(240)),
            Trip::Tripped
        );
    }

    #[test]
    fn failures_spread_over_six_minutes_do_not_trip() {
        let mut b = Breaker::default();
        let t = Instant::now();
        assert_eq!(b.record_failure(t), Trip::Ok);
        assert_eq!(b.record_failure(t + Duration::from_secs(180)), Trip::Ok);
        assert_eq!(b.record_failure(t + Duration::from_secs(360)), Trip::Ok);
    }

    #[test]
    fn reset_clears() {
        let mut b = Breaker::default();
        let t = Instant::now();
        b.record_failure(t);
        b.record_failure(t);
        b.reset();
        assert_eq!(b.record_failure(t), Trip::Ok);
    }
}
