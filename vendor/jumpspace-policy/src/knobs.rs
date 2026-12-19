//! Per session encoder knobs, ported from the pure structs at the top of the
//! Mac host's `HEVCEncoder.swift`: the refinement QP boost (`FrameQPBoost`),
//! the rate knobs (`BitrateKnob`) and the LTR ack queue (`LtrAckQueue`).
//!
//! The encoder session itself stays platform code: each knob talks to it
//! through a `set` closure the caller passes in, which applies one property
//! and returns its status (`0` for success, like `noErr`).

/// Status of a session property set: `0` is success (`noErr`), anything
/// else a refusal (`OSStatus` on the Mac).
pub type Status = i32;

/// The success status (`noErr`).
pub const NO_ERR: Status = 0;

/// The most lenient `MaxAllowedFrameQP` (HEVC's top QP). Same value as
/// `RefinePolicy.maxQP` on the Swift side.
pub const MAX_QP: i32 = 51;

/// What [`FrameQpBoost::prepare`] did for one frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct QpBoostOutcome {
    /// This frame carries the boost.
    pub boosted: bool,
    /// The status of a refused set (reported once, the boost is off afterwards).
    pub rejected: Option<Status>,
}

/// The `MaxAllowedFrameQP` boost of a refinement burst's first frame (ruling
/// R10). `prepare` runs right before every frame submission: a boost set for
/// the previous frame is restored to the value read at session creation
/// first, whatever came of that frame (output, drop or failure), then the new
/// frame's boost is set when asked. A rejected set turns the boost off for the
/// session; a default that could not be read leaves it off from the start.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FrameQpBoost {
    default_value: Option<i32>,
    disabled: bool,
    applied: bool,
}

impl FrameQpBoost {
    /// `default_value`: `MaxAllowedFrameQP` read back at session creation
    /// (-1 on the probe Mac), `None` when it could not be read.
    pub fn new(default_value: Option<i32>) -> Self {
        FrameQpBoost {
            default_value,
            disabled: default_value.is_none(),
            applied: false,
        }
    }

    /// `MaxAllowedFrameQP` read back at session creation.
    pub fn default_value(&self) -> Option<i32> {
        self.default_value
    }

    /// Whether the boost is off for the session.
    pub fn disabled(&self) -> bool {
        self.disabled
    }

    /// `set` sets `MaxAllowedFrameQP` on the session and returns its status.
    /// `boost_qp`: the boost this frame asks for, `None` for none.
    pub fn prepare(
        &mut self,
        boost_qp: Option<i32>,
        mut set: impl FnMut(i32) -> Status,
    ) -> QpBoostOutcome {
        let mut rejected = None;
        if self.applied {
            if let Some(default_value) = self.default_value {
                self.applied = false;
                let status = set(default_value);
                if status != NO_ERR {
                    self.disabled = true;
                    rejected = Some(status);
                    // The cap must not stay on: the most lenient bound instead.
                    let _ = set(MAX_QP);
                }
            }
        }
        let boost_qp = match boost_qp {
            Some(qp) if !self.disabled => qp,
            _ => {
                return QpBoostOutcome {
                    boosted: false,
                    rejected,
                }
            }
        };
        let status = set(boost_qp);
        if status != NO_ERR {
            self.disabled = true;
            return QpBoostOutcome {
                boosted: false,
                rejected: Some(status),
            };
        }
        self.applied = true;
        QpBoostOutcome {
            boosted: true,
            rejected,
        }
    }
}

/// One rate property [`BitrateKnob::apply`] sets on the session.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum RateProperty {
    /// `AverageBitRate`, bits per second.
    AverageBitRate(i64),
    /// `DataRateLimits`: `bytes` allowed per `seconds`.
    DataRateLimits { bytes: f64, seconds: f64 },
}

/// The rate knobs of a session (plan E-A3): `AverageBitRate`, and
/// `DataRateLimits` as a 0.25 s window of 1.25 times the rate, as long as the
/// session accepts it (a refused key is dropped for the session, not sent
/// again with every change). The same value twice touches nothing: the rate
/// control is not reset for a no-op.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BitrateKnob {
    bitrate: Option<i64>,
    data_rate_limits_accepted: Option<bool>,
}

impl BitrateKnob {
    /// Seconds of the `DataRateLimits` window.
    pub const WINDOW: f64 = 0.25;
    pub const HEADROOM: f64 = 1.25;

    pub fn new() -> Self {
        Self::default()
    }

    /// The last rate set, `None` before the first.
    pub fn bitrate(&self) -> Option<i64> {
        self.bitrate
    }

    /// `None` until the first set; then whether the session took `DataRateLimits`.
    pub fn data_rate_limits_accepted(&self) -> Option<bool> {
        self.data_rate_limits_accepted
    }

    /// `[bytes, seconds]`: the bytes allowed per `WINDOW` at `HEADROOM` times `bps`.
    pub fn data_rate_limits(bps: i64) -> [f64; 2] {
        [
            bps as f64 * Self::HEADROOM / 8.0 * Self::WINDOW,
            Self::WINDOW,
        ]
    }

    /// Sets the rate through `set` (one property; returns the status).
    /// Returns whether `DataRateLimits` was tried for the first time (with
    /// its verdict in `data_rate_limits_accepted`), `None` when nothing changed.
    pub fn apply(&mut self, bps: i64, mut set: impl FnMut(RateProperty) -> Status) -> Option<bool> {
        if Some(bps) == self.bitrate {
            return None;
        }
        self.bitrate = Some(bps);
        let _ = set(RateProperty::AverageBitRate(bps));
        if self.data_rate_limits_accepted == Some(false) {
            return Some(false);
        }
        let [bytes, seconds] = Self::data_rate_limits(bps);
        let status = set(RateProperty::DataRateLimits { bytes, seconds });
        let first = self.data_rate_limits_accepted.is_none();
        if first {
            self.data_rate_limits_accepted = Some(status == NO_ERR);
        } else if status != NO_ERR {
            self.data_rate_limits_accepted = Some(false);
        }
        Some(first)
    }
}

/// LTR acks the client sent (`HostEvent.ltrAcked`, plan E-I2, `ltrAckStream`):
/// kept per tile until the next submit, which hands them to the encoder in
/// `AcknowledgedLTRTokens` without `ForceLTRRefresh`, so the encoder may
/// predict from frames the client is known to hold. Only tokens this
/// encoder set issued are kept (an ack for an older set's token is dropped),
/// each once, at most `MAX_PENDING` (the newest).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LtrAckQueue {
    issued: Vec<u32>,
    pending: Vec<u32>,
}

impl LtrAckQueue {
    pub const MAX_ISSUED: usize = 64;
    pub const MAX_PENDING: usize = 8;

    pub fn new() -> Self {
        Self::default()
    }

    /// The acks waiting for the next submit, oldest first.
    pub fn pending(&self) -> &[u32] {
        &self.pending
    }

    /// A frame of this set carried `token` (`RequireLTRAcknowledgementToken`).
    pub fn issued(&mut self, token: u32) {
        if self.issued.contains(&token) {
            return;
        }
        self.issued.push(token);
        if self.issued.len() > Self::MAX_ISSUED {
            let excess = self.issued.len() - Self::MAX_ISSUED;
            self.issued.drain(..excess);
        }
    }

    /// The client acked `token`. False when this set never issued it, or it
    /// is already pending.
    pub fn acked(&mut self, token: u32) -> bool {
        if !self.issued.contains(&token) || self.pending.contains(&token) {
            return false;
        }
        self.pending.push(token);
        if self.pending.len() > Self::MAX_PENDING {
            let excess = self.pending.len() - Self::MAX_PENDING;
            self.pending.drain(..excess);
        }
        true
    }

    /// The acks for the next submit; empty afterwards.
    pub fn drain(&mut self) -> Vec<u32> {
        std::mem::take(&mut self.pending)
    }

    /// The acks for the next submit, appended to `out` (cleared first) so
    /// the caller can reuse its buffer; empty afterwards. Keeps the queue's
    /// capacity.
    pub fn drain_into(&mut self, out: &mut Vec<u32>) {
        out.clear();
        out.append(&mut self.pending);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // From RefinePolicyTests.swift (the FrameQPBoost tests live there).

    #[test]
    fn boost_qp_is_restored_before_the_next_encode_even_when_the_boosted_frame_is_dropped() {
        // Fake session seam: records the property sets and the frame submissions.
        let mut events: Vec<String> = Vec::new();
        let mut boost = FrameQpBoost::new(Some(-1));
        let mut submit = |events: &mut Vec<String>, frame: i32, boost_qp: Option<i32>| -> bool {
            let r = boost.prepare(boost_qp, |value| {
                events.push(format!("qp {value}"));
                NO_ERR
            });
            assert_eq!(r.rejected, None);
            events.push(format!("encode {frame}"));
            r.boosted
        };
        assert!(submit(&mut events, 1, Some(21)));
        events.push("dropped 1".into()); // The encoder outputs no sample for the boosted frame.
        assert!(!submit(&mut events, 2, None));
        assert!(!submit(&mut events, 3, None));
        assert_eq!(
            events,
            [
                "qp 21",
                "encode 1",
                "dropped 1",
                "qp -1",
                "encode 2",
                "encode 3"
            ]
        );
    }

    #[test]
    fn rejected_boost_is_reported_once_and_turns_the_boost_off() {
        let mut sets = 0;
        let mut boost = FrameQpBoost::new(Some(-1));
        let first = boost.prepare(Some(21), |_| {
            sets += 1;
            -12900
        });
        assert_eq!(first.rejected, Some(-12900));
        assert!(!first.boosted);
        assert!(boost.disabled());
        let second = boost.prepare(Some(21), |_| {
            sets += 1;
            NO_ERR
        });
        assert_eq!(second.rejected, None);
        assert!(!second.boosted);
        assert_eq!(sets, 1, "no more sets once off");

        let mut unreadable = FrameQpBoost::new(None);
        assert!(
            unreadable.disabled(),
            "no default read back: nothing to restore, no boost"
        );
        assert!(!unreadable.prepare(Some(21), |_| NO_ERR).boosted);
    }

    /// Not in the Swift suite: a refused restore reports once and leaves
    /// the cap at the most lenient bound.
    #[test]
    fn refused_restore_sets_the_lenient_bound() {
        let mut boost = FrameQpBoost::new(Some(-1));
        let mut sets = Vec::new();
        assert!(
            boost
                .prepare(Some(21), |v| {
                    sets.push(v);
                    NO_ERR
                })
                .boosted
        );
        let r = boost.prepare(Some(25), |v| {
            sets.push(v);
            if v == -1 {
                -12900
            } else {
                NO_ERR
            }
        });
        assert_eq!(
            r,
            QpBoostOutcome {
                boosted: false,
                rejected: Some(-12900)
            }
        );
        assert_eq!(sets, [21, -1, MAX_QP]);
    }

    fn key(p: &RateProperty) -> &'static str {
        match p {
            RateProperty::AverageBitRate(_) => "AverageBitRate",
            RateProperty::DataRateLimits { .. } => "DataRateLimits",
        }
    }

    /// The same bitrate twice touches nothing; a refused `DataRateLimits`
    /// is dropped for the session; the window is 0.25 s at 1.25 times the rate.
    #[test]
    fn set_bitrate_same_value_does_not_touch_the_session() {
        let mut knob = BitrateKnob::new();
        let mut sets: Vec<&'static str> = Vec::new();
        let accept = |knob: &mut BitrateKnob, bps: i64, sets: &mut Vec<&'static str>| {
            knob.apply(bps, |p| {
                sets.push(key(&p));
                NO_ERR
            })
        };
        assert_eq!(
            accept(&mut knob, 8_000_000, &mut sets),
            Some(true),
            "first try of DataRateLimits"
        );
        assert_eq!(sets.len(), 2);
        assert_eq!(knob.data_rate_limits_accepted(), Some(true));
        assert_eq!(
            accept(&mut knob, 8_000_000, &mut sets),
            None,
            "same value: no set"
        );
        assert_eq!(sets.len(), 2);
        assert_eq!(accept(&mut knob, 9_000_000, &mut sets), Some(false));
        assert_eq!(sets.len(), 4);
        assert_eq!(BitrateKnob::data_rate_limits(8_000_000), [312_500.0, 0.25]);

        let mut refused = BitrateKnob::new();
        let mut refused_sets: Vec<&'static str> = Vec::new();
        let mut refuse_limits = |p: RateProperty| {
            refused_sets.push(key(&p));
            if matches!(p, RateProperty::DataRateLimits { .. }) {
                -12900
            } else {
                NO_ERR
            }
        };
        assert_eq!(refused.apply(8_000_000, &mut refuse_limits), Some(true));
        assert_eq!(refused.data_rate_limits_accepted(), Some(false));
        assert_eq!(refused.apply(9_000_000, &mut refuse_limits), Some(false));
        assert_eq!(
            refused_sets,
            ["AverageBitRate", "DataRateLimits", "AverageBitRate"],
            "the refused key is not sent again"
        );
    }

    /// The pure half of the Swift test (the `frameOptions` and real session
    /// halves are VideoToolbox code and stay on the Mac).
    #[test]
    fn ack_tokens_go_on_the_next_submit_without_force_refresh() {
        let mut queue = LtrAckQueue::new();
        queue.issued(5);
        queue.issued(6);
        assert!(queue.acked(5));
        assert!(!queue.acked(5), "pending once");
        assert!(!queue.acked(7), "never issued by this set");
        assert_eq!(queue.drain(), [5]);
        assert_eq!(queue.drain(), Vec::<u32>::new(), "taken by one submit");
        for token in 100..120 {
            queue.issued(token);
        }
        for token in 100..120 {
            queue.acked(token);
        }
        assert_eq!(
            queue.drain(),
            (112..120).collect::<Vec<u32>>(),
            "the newest MAX_PENDING"
        );

        // drain_into: same content, buffer reused.
        queue.acked(119);
        let mut out = vec![1, 2, 3];
        queue.drain_into(&mut out);
        assert_eq!(out, [119]);
        assert!(queue.pending().is_empty());
    }

    /// Not in the Swift suite: only the newest `MAX_ISSUED` tokens are known.
    #[test]
    fn oldest_issued_tokens_are_forgotten() {
        let mut queue = LtrAckQueue::new();
        for token in 0..(LtrAckQueue::MAX_ISSUED as u32 + 1) {
            queue.issued(token);
        }
        assert!(!queue.acked(0));
        assert!(queue.acked(1));
    }
}
