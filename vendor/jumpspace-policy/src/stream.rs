//! Stream level decisions: keyframe requests, send queue admission, tile
//! recovery, the encode time check of a tiled stream and the accounting of
//! capture surfaces (Swift `StreamPolicy.swift`, plus `CaptureStallCounter`
//! from `ScreenCapture.swift`, whose tests live with these).

use crate::governor::FrameRateGovernor;
use crate::SurfaceId;

// MARK: Keyframe requests

/// What a keyframe request does now.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyframeDecision {
    /// Inside the window: owed, served by `due` at the window end.
    Coalesced,
    /// Force a keyframe now; re-encode the last captured frame at once when
    /// `reencode_now`, else the next capture frame carries it (and `due`
    /// checks one frame interval later that it did).
    Force { reencode_now: bool },
}

/// When a keyframe request (NACK or IDR, ruling R4) forces one.
///
/// The client sends a NACK for every lost frame, so under loss requests come
/// in bursts. Forcing a keyframe for each would multiply the bitrate (a
/// keyframe is 10 to 50 deltas) and cause more loss. At most one keyframe is
/// forced per [`KeyframePolicy::MIN_INTERVAL`].
///
/// A request is never lost, though: one that falls inside the window, or
/// whose keyframe cannot be encoded at once, is owed. [`KeyframePolicy::deadline`]
/// says when to call [`KeyframePolicy::due`], which serves it unless a keyframe
/// went out after the request.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct KeyframePolicy {
    last_forced: Option<f64>,
    /// Earliest check time, and the keyframe count when the last owed request
    /// came: a keyframe emitted after that serves every owed request.
    owed: Option<(f64, u64)>,
}

impl KeyframePolicy {
    /// Seconds between two forced keyframes.
    pub const MIN_INTERVAL: f64 = 0.150;

    pub fn new() -> Self {
        Self::default()
    }

    /// When `due` should next be called, `None` when nothing is owed.
    pub fn deadline(&self) -> Option<f64> {
        self.owed.map(|(at, _)| at)
    }

    /// `keyframes_emitted` counts forced keyframes submitted to the encoder so
    /// far (counted when the force is consumed, before the asynchronous output).
    pub fn request(
        &mut self,
        now: f64,
        keyframes_emitted: u64,
        last_capture_at: Option<f64>,
        frame_interval: f64,
        keyframe_already_pending: bool,
    ) -> KeyframeDecision {
        if let Some(last_forced) = self.last_forced {
            if now - last_forced < Self::MIN_INTERVAL {
                self.owe(last_forced + Self::MIN_INTERVAL, keyframes_emitted);
                return KeyframeDecision::Coalesced;
            }
        }
        self.last_forced = Some(now);
        let reencode = Self::should_reencode_last(
            now,
            last_capture_at,
            frame_interval,
            keyframe_already_pending,
        );
        if !reencode {
            self.owe(now + frame_interval, keyframes_emitted);
        }
        KeyframeDecision::Force {
            reencode_now: reencode,
        }
    }

    /// Deferred check. True when an owed keyframe must be forced now and the
    /// last captured frame re-encoded: the deadline passed and no keyframe was
    /// emitted since the owed request.
    pub fn due(&mut self, now: f64, keyframes_emitted: u64) -> bool {
        let Some((at, since)) = self.owed else {
            return false;
        };
        if now < at {
            return false;
        }
        self.owed = None;
        if keyframes_emitted > since {
            return false;
        }
        self.last_forced = Some(now);
        true
    }

    fn owe(&mut self, at: f64, since: u64) {
        self.owed = Some(match self.owed {
            Some((owed_at, owed_since)) => (owed_at.min(at), owed_since.max(since)),
            None => (at, since),
        });
    }

    /// Whether to re-encode the last captured frame at once: only for a
    /// static screen, when no capture frame came within the last frame
    /// interval and no forced keyframe is already waiting for the next frame.
    pub fn should_reencode_last(
        now: f64,
        last_capture_at: Option<f64>,
        frame_interval: f64,
        keyframe_already_pending: bool,
    ) -> bool {
        match last_capture_at {
            Some(last) if !keyframe_already_pending => now - last >= frame_interval,
            _ => false,
        }
    }
}

// MARK: Send queue admission

/// Admission of encoded frames into the send queue. Keyframes count toward
/// the cap like deltas. Without LTR, after a drop every delta waits for a
/// keyframe, and one is asked for only once the queue has room for it. With
/// LTR (`deltas_wait_for_keyframe` false) the client sees the gap and
/// recovers the tile with `RecoverFrom`, so deltas keep flowing and no
/// keyframe is asked for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SendBacklog {
    pub cap: usize,
    pub deltas_wait_for_keyframe: bool,
    pending: usize,
    /// Keyframes admitted so far (diagnostics; `KeyframePolicy` counts at
    /// encode time).
    keyframes_admitted: usize,
    waiting_for_keyframe: bool,
    /// A keyframe was asked for since the last drop that needs one.
    keyframe_asked: bool,
}

impl SendBacklog {
    /// A backlog where deltas wait for a keyframe after a drop (no LTR).
    pub fn new(cap: usize) -> Self {
        Self::with_ltr_mode(cap, true)
    }

    pub fn with_ltr_mode(cap: usize, deltas_wait_for_keyframe: bool) -> Self {
        SendBacklog {
            cap,
            deltas_wait_for_keyframe,
            pending: 0,
            keyframes_admitted: 0,
            waiting_for_keyframe: false,
            keyframe_asked: false,
        }
    }

    /// Frames in the queue.
    pub fn pending(&self) -> usize {
        self.pending
    }

    /// Keyframes admitted so far.
    pub fn keyframes_admitted(&self) -> usize {
        self.keyframes_admitted
    }

    pub fn admit(&mut self, keyframe: bool) -> bool {
        if !self.deltas_wait_for_keyframe {
            if self.pending >= self.cap {
                return false;
            }
            if keyframe {
                self.keyframes_admitted += 1;
            }
            self.pending += 1;
            return true;
        }
        if !(self.pending < self.cap && (keyframe || !self.waiting_for_keyframe)) {
            // A new gap, or the asked for keyframe itself was dropped: ask again.
            if keyframe || !self.waiting_for_keyframe {
                self.keyframe_asked = false;
            }
            self.waiting_for_keyframe = true;
            return false;
        }
        if keyframe {
            self.waiting_for_keyframe = false;
            self.keyframe_asked = false;
            self.keyframes_admitted += 1;
        }
        self.pending += 1;
        true
    }

    /// One frame left the queue (sent or failed). True when that made room
    /// for a keyframe still owed after a drop: the caller checks it on a
    /// static screen.
    pub fn sent(&mut self) -> bool {
        self.pending = self.pending.saturating_sub(1);
        self.waiting_for_keyframe && !self.keyframe_asked && self.pending < self.cap
    }

    /// True once per drop, when the next frame should be forced to a keyframe
    /// and the queue can take it.
    pub fn take_keyframe_needed(&mut self) -> bool {
        if !self.waiting_for_keyframe || self.pending >= self.cap || self.keyframe_asked {
            return false;
        }
        self.keyframe_asked = true;
        true
    }

    /// Session boundary: forget the drop state (frames in flight still count).
    pub fn reset(&mut self) {
        self.waiting_for_keyframe = false;
        self.keyframe_asked = false;
    }
}

// MARK: Tile recovery

/// What a tile needs after a loss report (spec 4.4).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TileRequest {
    /// Refresh from this acked LTR token (`RecoverRequested`).
    Recover(u32),
    Keyframe,
}

/// A tile job that could not copy or convert its tile (no pool buffer, GPU
/// failure) encodes nothing: a keyframe or recovery it carried is still owed
/// (plan E-I5), so the tile asks for a keyframe again and the deferred check
/// resubmits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TileFailurePolicy;

impl TileFailurePolicy {
    pub fn keyframe_owed(force: bool, recover: Option<u32>) -> bool {
        force || recover.is_some()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StreamPolicy;

impl StreamPolicy {
    /// An encoder that refused `EnableLTR` cannot refresh from a token: the
    /// request becomes a keyframe (spec 5).
    pub fn resolve(request: TileRequest, ltr_supported: bool) -> TileRequest {
        match request {
            TileRequest::Recover(_) if !ltr_supported => TileRequest::Keyframe,
            other => other,
        }
    }
}

// MARK: Encode time check

/// What a capture shows (the part of Swift `CaptureTarget` the policies
/// read). `Main` is the main display scaled to fit a box; `Display` is one
/// display (the virtual display of the agent) at its own pixel size.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum CaptureTarget {
    Main { box_width: f64, box_height: f64 },
    Display { id: u32, width: f64, height: f64 },
}

impl CaptureTarget {
    /// A display captured at its own size (the virtual display).
    pub fn is_display(&self) -> bool {
        matches!(self, CaptureTarget::Display { .. })
    }
}

/// What a fallback verdict does to the stream (plan V-2).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fallback {
    /// A main display capture restarts at the pipeline's fallback size.
    RestartSmaller,
    /// A virtual display keeps its size and its capture: the check only stops
    /// (a restart would freeze the picture and cost two keyframes for the same
    /// pixel count).
    KeepSize,
}

/// Encode time check of the first seconds of a tiled stream: if the median
/// submit to output time of any tile session exceeds
/// [`EncodeTimeMonitor::limit_ms_for`], the pipeline falls back (a main
/// display capture to one 2048x1536 tile; a virtual display keeps its size
/// and only stops the check, plan V-2).
///
/// The first [`EncodeTimeMonitor::COLD_FRAMES`] outputs of each session are
/// ignored (cold start: the first frames take 38 to 165 ms). The
/// [`EncodeTimeMonitor::WINDOW`] starts at the first sample kept, and the
/// verdict also waits for one second worth of kept samples (`fps`) on every
/// tile, so a few cold frames on an idle screen never decide alone. A median,
/// so a burst or isolated spikes do not trigger it either.
#[derive(Debug, Clone, PartialEq)]
pub struct EncodeTimeMonitor {
    pub limit_ms: f64,
    min_samples: usize,
    skipped: Vec<usize>,
    samples: Vec<Vec<f64>>,
    start: Option<f64>,
    decided: bool,
    /// Median of each tile once decided.
    medians: Option<Vec<f64>>,
}

impl EncodeTimeMonitor {
    pub const WINDOW: f64 = 2.0;
    pub const COLD_FRAMES: usize = 30;

    /// 0.85 of the frame period (7.08 ms at 120 fps, 14.2 ms at 60): a tile
    /// over it cannot keep the rate. The plan wrote `min(8.0, ...)`, which
    /// would cap the 60 fps limit at 8 ms; its own test (8.5 ms falls back at
    /// 120 fps, not at 60) needs the uncapped period share.
    pub fn limit_ms_for(fps: i32) -> f64 {
        FrameRateGovernor::ENCODE_FACTOR * 1000.0 / f64::from(fps.max(1))
    }

    pub fn new(tile_count: usize, fps: i32) -> Self {
        let count = tile_count.max(1);
        EncodeTimeMonitor {
            limit_ms: Self::limit_ms_for(fps),
            min_samples: usize::try_from(fps.max(1)).unwrap_or(1),
            skipped: vec![0; count],
            samples: vec![Vec::new(); count],
            start: None,
            decided: false,
            medians: None,
        }
    }

    /// Median of each tile once decided.
    pub fn medians(&self) -> Option<&[f64]> {
        self.medians.as_deref()
    }

    /// One encoded frame of `tile` took `ms`.
    pub fn record(&mut self, tile: usize, ms: f64, now: f64) {
        if self.decided || tile >= self.samples.len() {
            return;
        }
        if self.skipped[tile] < Self::COLD_FRAMES {
            self.skipped[tile] += 1;
            return;
        }
        if self.start.is_none() {
            self.start = Some(now);
        }
        self.samples[tile].push(ms);
    }

    /// True once, when the window has ended, every tile has enough samples
    /// and a tile median exceeds the limit. Until both hold nothing is decided.
    pub fn should_fall_back(&mut self, now: f64) -> bool {
        if self.decided {
            return false;
        }
        let Some(start) = self.start else {
            return false;
        };
        if now - start < Self::WINDOW || !self.samples.iter().all(|s| s.len() >= self.min_samples) {
            return false;
        }
        self.decided = true;
        let medians: Vec<f64> = self.samples.iter().map(|s| Self::median(s)).collect();
        let slow = medians.iter().any(|&m| m > self.limit_ms);
        self.medians = Some(medians);
        slow
    }

    pub fn fallback(target: &CaptureTarget) -> Fallback {
        if target.is_display() {
            Fallback::KeepSize
        } else {
            Fallback::RestartSmaller
        }
    }

    pub fn median(values: &[f64]) -> f64 {
        if values.is_empty() {
            return 0.0;
        }
        let mut sorted = values.to_vec();
        sorted.sort_by(f64::total_cmp);
        let mid = sorted.len() / 2;
        if sorted.len() % 2 == 1 {
            sorted[mid]
        } else {
            (sorted[mid - 1] + sorted[mid]) / 2.0
        }
    }
}

// MARK: Capture surfaces

/// Surfaces the host may hold out of the capture's `queue_depth` pool (spec
/// 4.3.2). Every count is in distinct capture surfaces (the surfaces the
/// capture delivered), not frames or tiles: the two tiles of a frame share
/// one surface, and a resubmission of the held source takes none.
///
/// - `held_for_resubmit`: 1 while the pipeline keeps the last source, else 0.
/// - `in_flight`: other surfaces still queued, being cropped (2 tiles) or
///   held by the encoder until its output or drop callback (1 tile), the held
///   one excluded ([`SurfaceLedger::in_flight`]).
///
/// One surface must stay free for the frame being captured; holding it too
/// stalls the capture.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SurfaceBudget;

impl SurfaceBudget {
    /// Frames a tile queue may hold: 1 at depth 3 (the held source and one in
    /// flight), 2 at 4 and above.
    pub fn max_queued_per_tile(queue_depth: usize) -> usize {
        if queue_depth >= 4 {
            2
        } else {
            1
        }
    }

    /// True while at least one surface stays free for capture.
    pub fn fits(queue_depth: usize, held_for_resubmit: usize, in_flight: usize) -> bool {
        held_for_resubmit + in_flight < queue_depth
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct Hold {
    token: u64,
    surface: SurfaceId,
    tiles: usize,
    at: f64,
}

/// Capture surfaces in flight: a frame holds its surface from submission
/// until every tile released it (cropped, or the encoder done with it).
/// Tokens from before a `reset` (a new capture, new surfaces) are ignored. A
/// hold older than [`SurfaceLedger::EXPIRY`] is dropped by `expire` (a
/// callback that never came must not block admission for good) and counted
/// in `expired`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct SurfaceLedger {
    /// Live holds in token order (a few at most, so a linear scan).
    holds: Vec<Hold>,
    next_token: u64,
    /// The source the host keeps for resubmission (`set_held`).
    held: Option<SurfaceId>,
    /// Holds dropped by `expire` so far, never reset.
    expired: usize,
}

impl SurfaceLedger {
    pub const EXPIRY: f64 = 1.0;

    pub fn new() -> Self {
        Self::default()
    }

    /// Holds dropped by `expire` so far, never reset.
    pub fn expired(&self) -> usize {
        self.expired
    }

    /// A frame of `surface` submitted to `tiles` tiles at `time` (seconds);
    /// its token.
    pub fn begin(&mut self, surface: SurfaceId, tiles: usize, time: f64) -> u64 {
        self.next_token += 1;
        if tiles > 0 {
            self.holds.push(Hold {
                token: self.next_token,
                surface,
                tiles,
                at: time,
            });
        }
        self.next_token
    }

    /// One tile of the frame `token` no longer needs its surface. True when
    /// the surface goes back to the capture (D4): its last hold dropped and it
    /// is not the held source.
    pub fn release(&mut self, token: u64) -> bool {
        let Some(index) = self.holds.iter().position(|h| h.token == token) else {
            return false;
        };
        self.holds[index].tiles -= 1;
        let hold = self.holds[index];
        if hold.tiles > 0 {
            return false;
        }
        self.holds.remove(index);
        Some(hold.surface) != self.held && !self.holding(hold.surface)
    }

    /// `surface` is now the source kept for resubmission. True when the one
    /// kept before goes back to the capture (no tile holds it any more).
    pub fn set_held(&mut self, surface: Option<SurfaceId>) -> bool {
        let old = self.held;
        self.held = surface;
        match old {
            Some(old) if Some(old) != surface => !self.holding(old),
            _ => false,
        }
    }

    fn holding(&self, surface: SurfaceId) -> bool {
        self.holds.iter().any(|h| h.surface == surface)
    }

    /// Drops the holds begun more than `EXPIRY` before `now`; how many.
    pub fn expire(&mut self, now: f64) -> usize {
        let before = self.holds.len();
        self.holds.retain(|h| now - h.at <= Self::EXPIRY);
        let dropped = before - self.holds.len();
        self.expired += dropped;
        dropped
    }

    /// Distinct surfaces in flight, `held` (the source kept for
    /// resubmission) left out.
    pub fn in_flight(&self, held: Option<SurfaceId>) -> usize {
        self.holds
            .iter()
            .enumerate()
            .filter(|(i, h)| {
                Some(h.surface) != held && !self.holds[..*i].iter().any(|e| e.surface == h.surface)
            })
            .count()
    }

    pub fn reset(&mut self) {
        self.holds.clear();
        self.held = None;
    }
}

// MARK: Capture stalls

/// Capture stalls (spec 4.3.2, ruling R7): a gap above two frame intervals
/// between complete frames, counted only when every capture surface was held
/// by the host at some point since the previous complete frame
/// (`note_starved`). A long gap without that is a screen that changed slowly
/// or not at all.
///
/// Task 16 N1: once a surface is freed after the starvation (`note_freed`),
/// the next complete frame must come within two intervals of that free to
/// count. Later, the screen was static after the starvation (the last frame
/// of a motion), and the gap is content. Remaining limit: a frame that comes
/// within two intervals of the free after a pause of the content still
/// counts as a stall.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct CaptureStallCounter {
    last: Option<f64>,
    starved: bool,
    /// The first surface freed since the last `note_starved`.
    freed_at: Option<f64>,
    stalls: usize,
}

impl CaptureStallCounter {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn stalls(&self) -> usize {
        self.stalls
    }

    /// The host held all `queue_depth` surfaces (`SurfaceBudget::fits` false).
    pub fn note_starved(&mut self) {
        self.starved = true;
        self.freed_at = None;
    }

    /// The host freed a capture surface at `time` (seconds, the capture clock).
    pub fn note_freed(&mut self, time: f64) {
        if self.starved && self.freed_at.is_none() {
            self.freed_at = Some(time);
        }
    }

    /// A complete frame captured at `time` (seconds) at `frame_interval`
    /// seconds a frame.
    pub fn complete(&mut self, time: f64, frame_interval: f64) {
        if let Some(last) = self.last {
            let held_back = self
                .freed_at
                .is_none_or(|f| time - f <= 2.0 * frame_interval);
            if self.starved && held_back && time - last > 2.0 * frame_interval {
                self.stalls += 1;
            }
        }
        self.last = Some(time);
        self.starved = false;
        self.freed_at = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const INTERVAL: f64 = 1.0 / 60.0;

    fn assert_close(a: f64, b: f64) {
        assert!((a - b).abs() <= 1e-9, "{a} != {b}");
    }

    /// A request on a screen that changes all the time (capture just now, so
    /// the next capture frame carries the keyframe) never asks for a re-encode.
    fn busy(p: &mut KeyframePolicy, now: f64, emitted: u64) -> KeyframeDecision {
        p.request(now, emitted, Some(now - 1.0), INTERVAL, false)
    }

    #[test]
    fn burst_of_requests_gives_one_forced_keyframe_then_another_later() {
        let mut policy = KeyframePolicy::new();
        let mut forced = 0;
        for i in 0..10 {
            if let KeyframeDecision::Force { .. } =
                busy(&mut policy, 10.0 + f64::from(i) * 0.005, 0)
            {
                forced += 1;
            }
        }
        assert_eq!(forced, 1, "10 requests within 50 ms coalesce into one");
        assert_eq!(
            busy(&mut policy, 10.2, 1),
            KeyframeDecision::Force { reencode_now: true },
            "200 ms later forces another"
        );
    }

    #[test]
    fn coalesced_request_is_served_at_window_end_once() {
        let mut policy = KeyframePolicy::new();
        let t0 = 20.0;
        assert_eq!(
            busy(&mut policy, t0, 0),
            KeyframeDecision::Force { reencode_now: true }
        );
        // K is emitted, then lost; the client NACKs again 60 ms later.
        assert_eq!(busy(&mut policy, t0 + 0.06, 1), KeyframeDecision::Coalesced);
        assert_close(policy.deadline().unwrap_or(0.0), t0 + 0.15);
        assert!(!policy.due(t0 + 0.10, 1), "not before the window ends");
        assert!(policy.due(t0 + 0.15, 1), "served at window end");
        assert!(!policy.due(t0 + 0.30, 1), "exactly one extra keyframe");
        assert_eq!(policy.deadline(), None);
    }

    #[test]
    fn skipped_reencode_is_served_one_frame_later_without_capture() {
        let mut policy = KeyframePolicy::new();
        let now = 30.0;
        // A capture frame came half an interval ago: the re-encode is skipped.
        let decision = policy.request(now, 0, Some(now - INTERVAL / 2.0), INTERVAL, false);
        assert_eq!(
            decision,
            KeyframeDecision::Force {
                reencode_now: false
            }
        );
        assert_close(policy.deadline().unwrap_or(0.0), now + INTERVAL);
        // The screen went static: no keyframe came out, so the check serves it.
        assert!(policy.due(now + INTERVAL, 0));
    }

    #[test]
    fn pending_keyframe_skips_reencode_and_is_checked_later() {
        let mut policy = KeyframePolicy::new();
        let decision = policy.request(40.0, 3, Some(39.0), INTERVAL, true);
        assert_eq!(
            decision,
            KeyframeDecision::Force {
                reencode_now: false
            }
        );
        assert!(policy.due(40.0 + INTERVAL, 3));
    }

    #[test]
    fn no_extra_keyframe_when_one_was_emitted_in_between() {
        let mut policy = KeyframePolicy::new();
        let _ = policy.request(50.0, 0, Some(50.0 - INTERVAL / 2.0), INTERVAL, false);
        assert!(
            !policy.due(50.0 + INTERVAL, 1),
            "the next capture frame carried it"
        );

        assert_eq!(
            busy(&mut policy, 60.0, 1),
            KeyframeDecision::Force { reencode_now: true }
        );
        assert_eq!(busy(&mut policy, 60.05, 2), KeyframeDecision::Coalesced);
        assert!(
            !policy.due(60.15, 3),
            "a keyframe after the coalesced request covers it"
        );
    }

    #[test]
    fn reencode_only_when_screen_is_static_and_nothing_pending() {
        assert!(KeyframePolicy::should_reencode_last(
            5.0,
            Some(4.0),
            INTERVAL,
            false
        ));
        assert!(!KeyframePolicy::should_reencode_last(
            5.0,
            Some(4.0),
            INTERVAL,
            true
        ));
        assert!(!KeyframePolicy::should_reencode_last(
            5.0,
            Some(5.0 - INTERVAL / 2.0),
            INTERVAL,
            false
        ));
        assert!(!KeyframePolicy::should_reencode_last(
            5.0, None, INTERVAL, false
        ));
    }

    #[test]
    fn backlog_cap_counts_keyframes() {
        let mut backlog = SendBacklog::new(3);
        assert!(backlog.admit(true));
        assert!(backlog.admit(false));
        assert!(backlog.admit(false));
        assert_eq!(backlog.keyframes_admitted(), 1);
        // Full: a keyframe is dropped too, and one is needed once there is room.
        assert!(!backlog.admit(true));
        assert!(
            !backlog.take_keyframe_needed(),
            "no room yet, forcing now would only be dropped"
        );
        assert!(
            backlog.sent(),
            "room again while a keyframe is owed: check it"
        );
        assert!(!backlog.admit(false), "deltas wait for the keyframe");
        assert!(backlog.take_keyframe_needed());
        assert!(!backlog.take_keyframe_needed(), "reported once");
        assert!(backlog.admit(true));
        assert_eq!(backlog.keyframes_admitted(), 2);
        assert!(!backlog.admit(false), "full again at 3");
        assert!(backlog.sent());
        assert!(!backlog.admit(false), "a drop waits for a keyframe again");
        assert!(backlog.admit(true));
        assert!(!backlog.sent(), "nothing owed");
    }

    #[test]
    fn backlog_reset_clears_waiting() {
        let mut backlog = SendBacklog::new(1);
        assert!(backlog.admit(true));
        assert!(!backlog.admit(false));
        let _ = backlog.sent();
        backlog.reset();
        assert!(!backlog.take_keyframe_needed());
        assert!(backlog.admit(false));
    }

    #[test]
    fn recover_request_falls_back_to_keyframe_without_ltr() {
        assert_eq!(
            StreamPolicy::resolve(TileRequest::Recover(5), false),
            TileRequest::Keyframe
        );
        assert_eq!(
            StreamPolicy::resolve(TileRequest::Recover(5), true),
            TileRequest::Recover(5)
        );
        assert_eq!(
            StreamPolicy::resolve(TileRequest::Keyframe, true),
            TileRequest::Keyframe
        );
    }

    /// With LTR the client recovers a host side drop itself (RecoverFrom), so
    /// deltas keep flowing and no keyframe is asked for.
    #[test]
    fn backlog_with_ltr_keeps_deltas_after_a_drop() {
        let mut backlog = SendBacklog::with_ltr_mode(1, false);
        assert!(backlog.admit(true));
        assert!(!backlog.admit(false), "full");
        assert!(!backlog.take_keyframe_needed());
        assert!(!backlog.sent(), "nothing owed");
        assert!(
            backlog.admit(false),
            "a delta goes as soon as there is room"
        );
    }

    /// 120 fps samples from t = 0: the first 30 per tile (cold) are skipped,
    /// so the window opens at frame 30 (t = 0.25) and closes at t = 2.25.
    #[test]
    fn encode_time_fallback_only_when_a_median_is_slow() {
        let mut fast = EncodeTimeMonitor::new(2, 120);
        for i in 0..300 {
            let t = f64::from(i) / 120.0;
            // A cold start burst longer than the skipped frames and isolated
            // spikes leave the median alone.
            fast.record(0, if i < 60 { 30.0 } else { 6.6 }, t);
            fast.record(1, if i % 50 == 0 { 40.0 } else { 6.5 }, t);
        }
        assert!(
            !fast.should_fall_back(2.2),
            "not before the 2 s window ends"
        );
        assert!(fast.medians().is_none());
        assert!(!fast.should_fall_back(2.3));
        assert!(fast.medians().is_some());

        let mut slow = EncodeTimeMonitor::new(2, 120);
        for i in 0..300 {
            let t = f64::from(i) / 120.0;
            slow.record(0, 6.6, t);
            slow.record(1, 9.0, t);
        }
        assert!(!slow.should_fall_back(2.2));
        assert!(slow.should_fall_back(2.25));
        assert!(!slow.should_fall_back(2.5), "decided once");
    }

    /// Idle screen at start: a few slow cold frames, then no capture at all.
    /// Never enough samples, so never a fallback.
    #[test]
    fn few_slow_cold_samples_then_silence_never_fall_back() {
        let mut monitor = EncodeTimeMonitor::new(2, 120);
        for i in 0..40 {
            monitor.record(0, 120.0, f64::from(i) * 0.02);
            monitor.record(1, 150.0, f64::from(i) * 0.02);
        }
        for now in [2.0, 10.0, 100.0, 1000.0] {
            assert!(!monitor.should_fall_back(now));
        }
        assert!(monitor.medians().is_none(), "nothing decided");
    }

    /// The verdict waits for one second worth of samples on every tile.
    #[test]
    fn encode_time_needs_one_second_of_samples_per_tile() {
        // 15 ms is over the 60 fps limit (14.2 ms).
        let mut monitor = EncodeTimeMonitor::new(2, 60);
        for i in 0..(30 + 60) {
            monitor.record(0, 15.0, 100.0 + f64::from(i) / 60.0);
        }
        for i in 0..(30 + 59) {
            monitor.record(1, 15.0, 100.0 + f64::from(i) / 60.0);
        }
        assert!(
            !monitor.should_fall_back(200.0),
            "tile 1 has 59 kept samples"
        );
        monitor.record(1, 15.0, 200.0);
        assert!(monitor.should_fall_back(200.0));
        let mut empty = EncodeTimeMonitor::new(1, 60);
        assert!(!empty.should_fall_back(1000.0), "no sample, no verdict");
    }

    // Surface accounting (spec 4.3.2)

    /// At depth 3: the held source plus one frame in flight leave the capture
    /// the surface it writes; a second frame in flight would take it.
    #[test]
    fn surface_budget_at_depth3_leaves_one_for_capture() {
        assert_eq!(SurfaceBudget::max_queued_per_tile(3), 1);
        assert!(SurfaceBudget::fits(3, 1, 1));
        assert!(!SurfaceBudget::fits(3, 1, 2));
    }

    #[test]
    fn surface_budget_deeper_queues_allow_two_per_tile() {
        assert_eq!(SurfaceBudget::max_queued_per_tile(4), 2);
        assert_eq!(SurfaceBudget::max_queued_per_tile(5), 2);
        assert_eq!(SurfaceBudget::max_queued_per_tile(8), 2);
        assert_eq!(SurfaceBudget::max_queued_per_tile(2), 1, "never below one");
        assert!(SurfaceBudget::fits(4, 1, 2));
        assert!(!SurfaceBudget::fits(4, 1, 3));
        assert!(SurfaceBudget::fits(3, 0, 2));
        assert!(!SurfaceBudget::fits(3, 0, 3));
    }

    /// Every frame a tile queue may hold at a depth, plus the held source,
    /// still fits: the pipeline's admission never takes the capture's surface.
    #[test]
    fn max_queued_per_tile_always_fits_the_budget() {
        for depth in 3..=8 {
            let queued = SurfaceBudget::max_queued_per_tile(depth);
            assert!(SurfaceBudget::fits(depth, 1, queued), "depth {depth}");
        }
    }

    // Surfaces in flight

    const A: SurfaceId = SurfaceId(1);
    const B: SurfaceId = SurfaceId(2);
    const C: SurfaceId = SurfaceId(3);

    #[test]
    fn ledger_counts_a_surface_until_every_tile_released_it() {
        let mut ledger = SurfaceLedger::new();
        let ta = ledger.begin(A, 2, 0.0);
        assert_eq!(ledger.in_flight(None), 1);
        ledger.release(ta);
        assert_eq!(ledger.in_flight(None), 1, "one tile still holds it");
        let tb = ledger.begin(B, 1, 0.0);
        assert_eq!(ledger.in_flight(None), 2);
        assert_eq!(
            ledger.in_flight(Some(B)),
            1,
            "the held source is not counted twice"
        );
        ledger.release(ta);
        ledger.release(tb);
        assert_eq!(ledger.in_flight(None), 0);
    }

    /// A resubmission of the same surface takes no new surface.
    #[test]
    fn ledger_counts_distinct_surfaces() {
        let mut ledger = SurfaceLedger::new();
        let first = ledger.begin(A, 1, 0.0);
        let again = ledger.begin(A, 1, 0.0);
        assert_eq!(ledger.in_flight(None), 1);
        ledger.release(first);
        assert_eq!(ledger.in_flight(None), 1);
        ledger.release(again);
        assert_eq!(ledger.in_flight(None), 0);
    }

    /// D4: a surface goes back to the capture only when its last hold drops
    /// and the host does not keep it for resubmission. The first of two tile
    /// releases, a resubmission of the held source and a stale token free
    /// nothing.
    #[test]
    fn ledger_says_when_a_surface_really_goes_back() {
        let mut ledger = SurfaceLedger::new();
        let ta = ledger.begin(A, 2, 0.0);
        assert!(!ledger.set_held(Some(A)), "nothing held before");
        assert!(!ledger.release(ta), "one tile still holds it");
        assert!(!ledger.release(ta), "the host keeps it for resubmission");
        let again = ledger.begin(A, 1, 0.0);
        assert!(!ledger.release(again), "a resubmission of the held source");
        assert!(!ledger.release(again), "a stale token");
        let tb = ledger.begin(B, 1, 0.0);
        assert!(ledger.set_held(Some(B)), "a is free once b is held");
        assert!(!ledger.release(tb));
        // b still in flight when c becomes the held source.
        let tb2 = ledger.begin(B, 1, 0.0);
        let _ = ledger.begin(C, 1, 0.0);
        assert!(!ledger.set_held(Some(C)), "b is still being encoded");
        assert!(ledger.release(tb2), "b goes back with its last hold");
        ledger.reset();
        assert!(!ledger.set_held(Some(A)), "nothing held after a reset");
    }

    /// After a reset (new capture), releases of the old frames change nothing.
    #[test]
    fn ledger_ignores_releases_from_before_a_reset() {
        let mut ledger = SurfaceLedger::new();
        let old = ledger.begin(A, 1, 0.0);
        ledger.reset();
        assert_eq!(ledger.in_flight(None), 0);
        let new = ledger.begin(B, 1, 0.0);
        ledger.release(old);
        ledger.release(old);
        assert_eq!(ledger.in_flight(None), 1);
        ledger.release(new);
        assert_eq!(ledger.in_flight(None), 0);
    }

    /// A hold whose release never comes expires after 1 s and is counted.
    #[test]
    fn ledger_expires_a_hold_after_one_second() {
        let mut ledger = SurfaceLedger::new();
        let stuck = ledger.begin(A, 1, 10.0);
        let _ = ledger.begin(B, 1, 10.5);
        assert_eq!(ledger.expire(11.0), 0, "1 s is not past the expiry");
        assert_eq!(ledger.in_flight(None), 2);
        assert_eq!(ledger.expire(11.2), 1);
        assert_eq!(ledger.in_flight(None), 1);
        assert_eq!(ledger.expired(), 1);
        ledger.release(stuck);
        assert_eq!(
            ledger.in_flight(None),
            1,
            "a late release of an expired hold changes nothing"
        );
        assert_eq!(ledger.expire(12.0), 1);
        assert_eq!(ledger.in_flight(None), 0);
        ledger.reset();
        assert_eq!(ledger.expired(), 2, "the count survives a reset");
    }

    // Capture stalls (ruling R7)

    /// Content that changes slower than the capture rate (a 24 fps video at
    /// 60 fps capture, slow typing) gives long gaps but no stall.
    #[test]
    fn slow_content_gives_no_stall() {
        let mut counter = CaptureStallCounter::new();
        let mut t = 100.0;
        for _ in 0..48 {
            counter.complete(t, INTERVAL);
            t += 1.0 / 24.0;
        }
        t += 0.5;
        counter.complete(t, INTERVAL);
        assert_eq!(counter.stalls(), 0);
    }

    /// Every surface held since the last complete frame, then a gap above two
    /// intervals: a stall, at any gap length.
    #[test]
    fn starvation_gives_a_stall() {
        let mut counter = CaptureStallCounter::new();
        let mut t = 100.0;
        counter.complete(t, INTERVAL);
        counter.note_starved();
        t += 3.0 * INTERVAL;
        counter.complete(t, INTERVAL);
        assert_eq!(counter.stalls(), 1);
        counter.note_starved();
        t += 0.5;
        counter.complete(t, INTERVAL);
        assert_eq!(counter.stalls(), 2, "no upper bound on the gap");
        // Starved but the next frame came in time: no stall, and the flag is cleared.
        counter.note_starved();
        t += INTERVAL;
        counter.complete(t, INTERVAL);
        t += 3.0 * INTERVAL;
        counter.complete(t, INTERVAL);
        assert_eq!(counter.stalls(), 2);
        // At 120 fps the threshold is two 120 fps intervals (16.7 ms).
        counter.note_starved();
        t += 0.020;
        counter.complete(t, 1.0 / 120.0);
        assert_eq!(counter.stalls(), 3);
    }

    /// Task 16 N1: a surface freed soon after the starvation, then a static
    /// screen. The next frame comes more than two intervals after the free:
    /// the gap is content, not a stall.
    #[test]
    fn starvation_freed_before_a_static_screen_is_no_stall() {
        let mut counter = CaptureStallCounter::new();
        let t = 100.0;
        counter.complete(t, INTERVAL);
        counter.note_starved();
        counter.note_freed(t + INTERVAL);
        counter.complete(t + 0.5, INTERVAL);
        assert_eq!(counter.stalls(), 0);
    }

    /// The next frame within two intervals of the free: the starvation held
    /// it back, a stall. A starvation after the free starts over.
    #[test]
    fn frame_right_after_the_free_is_a_stall() {
        let mut counter = CaptureStallCounter::new();
        let mut t = 100.0;
        counter.complete(t, INTERVAL);
        counter.note_starved();
        counter.note_freed(t + 3.0 * INTERVAL);
        t += 4.0 * INTERVAL;
        counter.complete(t, INTERVAL);
        assert_eq!(counter.stalls(), 1);
        counter.note_starved();
        counter.note_freed(t + INTERVAL);
        counter.note_starved();
        t += 0.5;
        counter.complete(t, INTERVAL);
        assert_eq!(
            counter.stalls(),
            2,
            "starved again after the free, never freed since"
        );
        // A free with no starvation before it changes nothing.
        counter.note_freed(t + INTERVAL);
        counter.complete(t + INTERVAL, INTERVAL);
        assert_eq!(counter.stalls(), 2);
    }

    /// A starvation noted before the first frame of a start counts nothing.
    #[test]
    fn starvation_before_the_first_frame_is_no_stall() {
        let mut counter = CaptureStallCounter::new();
        counter.note_starved();
        counter.complete(10.0, 1.0 / 60.0);
        counter.complete(10.0 + 1.0 / 60.0, 1.0 / 60.0);
        assert_eq!(counter.stalls(), 0);
    }

    /// The limit is 0.85 of the frame period: an 8.5 ms median is too slow at
    /// 120 fps (7.08 ms) but fine at 60 (14.2 ms).
    #[test]
    fn monitor_threshold_follows_frame_rate() {
        assert_close(EncodeTimeMonitor::limit_ms_for(120), 0.85 * 1000.0 / 120.0);
        for (fps, expected) in [(120, true), (60, false)] {
            let mut monitor = EncodeTimeMonitor::new(2, fps);
            for i in 0..(30 + 3 * fps) {
                let t = f64::from(i) / f64::from(fps);
                monitor.record(0, 8.5, t);
                monitor.record(1, 8.5, t);
            }
            assert_eq!(monitor.should_fall_back(10.0), expected, "{fps} fps");
        }
    }

    /// A slow virtual display keeps its size and capture (no restart); only a
    /// main display capture restarts smaller.
    #[test]
    fn display_target_fallback_does_not_restart() {
        assert_eq!(
            EncodeTimeMonitor::fallback(&CaptureTarget::Display {
                id: 7,
                width: 2732.0,
                height: 2048.0
            }),
            Fallback::KeepSize
        );
        assert_eq!(
            EncodeTimeMonitor::fallback(&CaptureTarget::Main {
                box_width: 2732.0,
                box_height: 2048.0
            }),
            Fallback::RestartSmaller
        );
    }

    /// A tile job that failed its copy or conversion leaves its keyframe or
    /// recovery owed; a plain frame owes nothing.
    #[test]
    fn failed_tile_copy_keeps_the_keyframe_owed() {
        assert!(TileFailurePolicy::keyframe_owed(true, None));
        assert!(TileFailurePolicy::keyframe_owed(false, Some(42)));
        assert!(!TileFailurePolicy::keyframe_owed(false, None));
    }
}
