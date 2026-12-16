//! Per-bot turn limits: action budget, turn clock that excludes paused time, and the
//! line written in the report when a limit stops a turn.

use crate::model::BotLimits;
use crate::policy::RefuseReason;
use parking_lot::Mutex;
use std::time::Duration;
use tokio::time::Instant;

/// Model requests of one native turn at most (decision 10), counted per client call. Fixed,
/// not a `BotLimits` field; its report label is `max_model_requests_per_turn`.
pub const MAX_MODEL_REQUESTS_PER_TURN: u32 = 400;

/// `Err(LimitReached("max_actions_per_turn"))` once the turn has used its action budget.
pub fn action_budget(limits: &BotLimits, actions_so_far: u32) -> Result<(), RefuseReason> {
    if actions_so_far >= limits.max_actions_per_turn {
        return Err(RefuseReason::LimitReached("max_actions_per_turn".into()));
    }
    Ok(())
}

#[derive(Debug)]
struct ClockState {
    start: Instant,
    paused_total: Duration,
    pause_depth: u32,
    paused_at: Option<Instant>,
}

/// Turn duration that excludes time spent paused (approval cards, user takeover).
/// Pauses nest: time counts again only once every `pause` has its `resume`.
#[derive(Debug)]
pub struct TurnClock {
    state: Mutex<ClockState>,
}

impl Default for TurnClock {
    fn default() -> Self {
        Self::new()
    }
}

impl TurnClock {
    pub fn new() -> Self {
        Self {
            state: Mutex::new(ClockState {
                start: Instant::now(),
                paused_total: Duration::ZERO,
                pause_depth: 0,
                paused_at: None,
            }),
        }
    }

    pub fn pause(&self) {
        let mut s = self.state.lock();
        if s.pause_depth == 0 {
            s.paused_at = Some(Instant::now());
        }
        s.pause_depth = s.pause_depth.saturating_add(1);
    }

    /// A resume without a matching pause is ignored.
    pub fn resume(&self) {
        let mut s = self.state.lock();
        if s.pause_depth == 0 {
            return;
        }
        s.pause_depth -= 1;
        if s.pause_depth == 0
            && let Some(at) = s.paused_at.take()
        {
            s.paused_total += at.elapsed();
        }
    }

    pub fn active_elapsed(&self) -> Duration {
        let s = self.state.lock();
        let now = Instant::now();
        let current_pause = s.paused_at.map_or(Duration::ZERO, |at| now - at);
        (now - s.start).saturating_sub(s.paused_total + current_pause)
    }
}

/// Report line for the limit named by its `BotLimits` field, with the bot's own values.
pub fn limit_report(which: &str, limits: &BotLimits) -> String {
    match which {
        "max_turn_secs" => {
            let secs = limits.max_turn_secs;
            let span = if secs.is_multiple_of(60) {
                format!("{} min", secs / 60)
            } else {
                format!("{secs} s")
            };
            format!("Limit reached: turn duration ({span})")
        }
        "max_actions_per_turn" => format!(
            "Limit reached: actions per turn ({})",
            limits.max_actions_per_turn
        ),
        "max_cost_usd_per_day" => format!(
            "Limit reached: daily cost (${:.2})",
            limits.max_cost_usd_per_day
        ),
        "max_model_requests_per_turn" => {
            format!("Limit reached: model requests per turn ({MAX_MODEL_REQUESTS_PER_TURN})")
        }
        other => format!("Limit reached: {other}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn action_budget_stops_at_limit() {
        let l = BotLimits {
            max_actions_per_turn: 300,
            ..Default::default()
        };
        assert!(action_budget(&l, 0).is_ok());
        assert!(action_budget(&l, 299).is_ok());
        assert!(matches!(
            action_budget(&l, 300),
            Err(RefuseReason::LimitReached(ref k)) if k == "max_actions_per_turn"
        ));
        assert!(action_budget(&l, 301).is_err());
        let zero = BotLimits {
            max_actions_per_turn: 0,
            ..Default::default()
        };
        assert!(action_budget(&zero, 0).is_err());
    }

    #[tokio::test(start_paused = true)]
    async fn turn_clock_excludes_paused_time() {
        let c = TurnClock::new();
        tokio::time::advance(Duration::from_secs(10)).await;
        c.pause();
        tokio::time::advance(Duration::from_secs(100)).await;
        c.resume();
        tokio::time::advance(Duration::from_secs(5)).await;
        assert_eq!(c.active_elapsed().as_secs(), 15);
    }

    #[tokio::test(start_paused = true)]
    async fn turn_clock_counts_nested_pauses_once() {
        let c = TurnClock::new();
        tokio::time::advance(Duration::from_secs(10)).await;
        c.pause();
        tokio::time::advance(Duration::from_secs(20)).await;
        c.pause();
        tokio::time::advance(Duration::from_secs(30)).await;
        c.resume();
        // Still paused by the outer pause: time keeps being excluded.
        tokio::time::advance(Duration::from_secs(40)).await;
        assert_eq!(c.active_elapsed().as_secs(), 10);
        c.resume();
        tokio::time::advance(Duration::from_secs(7)).await;
        assert_eq!(c.active_elapsed().as_secs(), 17);
        // An unbalanced resume does not turn paused time back into active time.
        c.resume();
        tokio::time::advance(Duration::from_secs(3)).await;
        assert_eq!(c.active_elapsed().as_secs(), 20);
        c.pause();
        tokio::time::advance(Duration::from_secs(50)).await;
        assert_eq!(c.active_elapsed().as_secs(), 20);
    }

    #[test]
    fn limit_report_uses_bot_values() {
        let d = BotLimits::default();
        assert_eq!(
            limit_report("max_turn_secs", &d),
            "Limit reached: turn duration (30 min)"
        );
        assert_eq!(
            limit_report("max_actions_per_turn", &d),
            "Limit reached: actions per turn (300)"
        );
        assert_eq!(
            limit_report("max_cost_usd_per_day", &d),
            "Limit reached: daily cost ($5.00)"
        );
        assert_eq!(
            limit_report("max_model_requests_per_turn", &d),
            "Limit reached: model requests per turn (400)"
        );
        let custom = BotLimits {
            max_turn_secs: 600,
            max_actions_per_turn: 42,
            max_cost_usd_per_day: 12.5,
        };
        assert_eq!(
            limit_report("max_turn_secs", &custom),
            "Limit reached: turn duration (10 min)"
        );
        assert_eq!(
            limit_report("max_actions_per_turn", &custom),
            "Limit reached: actions per turn (42)"
        );
        assert_eq!(
            limit_report("max_cost_usd_per_day", &custom),
            "Limit reached: daily cost ($12.50)"
        );
        let odd = BotLimits {
            max_turn_secs: 90,
            ..Default::default()
        };
        assert_eq!(
            limit_report("max_turn_secs", &odd),
            "Limit reached: turn duration (90 s)"
        );
        assert_eq!(limit_report("other", &d), "Limit reached: other");
    }
}
