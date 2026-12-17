//! Static refinement of one tile (spec 4.4.2, ruling R10), ported from the
//! Mac host's `RefinePolicy.swift`.

use crate::admission::ConstantStreamSetting;
use crate::tuning::Tuning;

/// What a burst did, for the `refine_psnr_db` line.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Burst {
    pub frames: u32,
    pub first_psnr_db: Option<f64>,
    pub last_psnr_db: Option<f64>,
}

/// Static refinement of one tile (spec 4.4.2, ruling R10). Pure, one per tile.
///
/// Trigger: the tile got at least one complete capture frame since its last
/// refinement, then none for `idle`; no keyframe or recovery pending; no rate
/// cut and no stall halving in the last [`RefinePolicy::RATE_QUIET`] (ruling
/// R13: a cut holds refinement for that window only, it needs no later rate
/// decision to lift); at most one refinement start per `min_interval`.
///
/// Action: a burst. The pipeline resubmits the held source at the capture
/// frame interval, with no property change (the encoder refines an identical
/// source by itself under low latency rate control, findings 2026-11-29 I4).
/// While the screen is live, the capture frames that do not touch the tile
/// are its burst frames (ruling R18). The burst ends after
/// [`RefinePolicy::MAX_BURST_FRAMES`], on a PSNR plateau (gain over the last
/// [`RefinePolicy::PLATEAU_FRAMES`] frames below
/// [`RefinePolicy::PLATEAU_GAIN_DB`], when the encoder reports MSE), at once
/// when a complete capture frame touches the tile, and on a keyframe, a
/// recovery or a rate cut. A burst cut short by a keyframe, a recovery or a
/// cut (`interrupt`) counts as a change at that time: the tile refines again
/// through the normal idle trigger.
///
/// Optional first frame boost (`refineBoost`): `MaxAllowedFrameQP` at
/// `boost_qp` on the first burst frame only; a boosted frame above
/// [`RefinePolicy::boost_guard_bytes`] raises the tile's cap by
/// [`RefinePolicy::BOOST_GUARD_STEP`].
#[derive(Debug, Clone, PartialEq)]
pub struct RefinePolicy {
    idle: f64,
    min_interval: f64,
    /// Spacing of the burst frames (the capture frame interval; the
    /// governor's fps step changes it, `RefineScheduler.setFrameInterval`).
    pub frame_interval: f64,
    /// `MaxAllowedFrameQP` of this tile's next boost.
    boost_qp: i32,
    /// Newest complete frame since the last refinement start; `None`: nothing new.
    last_complete: Option<f64>,
    last_start: Option<f64>,
    /// Newest rate cut (a stall halving is a cut too).
    last_cut: Option<f64>,
    /// Time of the next burst frame while in a burst.
    burst_next_at: Option<f64>,
    frames: u32,
    /// PSNR of the running burst's frames; capacity kept across bursts.
    psnrs: Vec<f64>,
    /// The last burst that ended.
    last_burst: Option<Burst>,
}

impl Default for RefinePolicy {
    fn default() -> Self {
        Self::new(
            Self::DEFAULT_IDLE,
            Self::DEFAULT_MIN_INTERVAL,
            1.0 / 60.0,
            false,
        )
    }
}

impl RefinePolicy {
    /// The cap counts the frames flagged `refine`, including the capture
    /// frames of an untouched tile in burst (identical source, R18).
    pub const MAX_BURST_FRAMES: u32 = 60;
    /// Default `idle`: no complete frame touched the tile for this long.
    pub const DEFAULT_IDLE: f64 = 0.050;
    /// Default `min_interval` between two refinement starts.
    pub const DEFAULT_MIN_INTERVAL: f64 = 0.250;
    pub const PLATEAU_FRAMES: usize = 5;
    pub const PLATEAU_GAIN_DB: f64 = 0.1;
    /// No refinement start this long after a rate cut or a stall halving.
    pub const RATE_QUIET: f64 = 0.5;
    pub const BOOST_QP_8BIT: i32 = 21;
    pub const BOOST_QP_MAIN10: i32 = 34;
    pub const BOOST_GUARD_STEP: i32 = 4;
    pub const MAX_QP: i32 = crate::knobs::MAX_QP;
    /// A bitrate at or below this fraction of the previous one is a stall
    /// halving (`stall_bitrate_halved`, or `frame_too_large`); the other cuts
    /// are 0.85 and 0.70 of the total.
    pub const STALL_RATIO: f64 = 0.55;

    /// A policy with the given `idle`, `min_interval` and burst frame spacing
    /// (seconds); `ten_bit` picks the Main10 boost cap.
    pub fn new(idle: f64, min_interval: f64, frame_interval: f64, ten_bit: bool) -> Self {
        RefinePolicy {
            idle,
            min_interval,
            frame_interval,
            boost_qp: if ten_bit {
                Self::BOOST_QP_MAIN10
            } else {
                Self::BOOST_QP_8BIT
            },
            last_complete: None,
            last_start: None,
            last_cut: None,
            burst_next_at: None,
            frames: 0,
            psnrs: Vec::with_capacity(Self::MAX_BURST_FRAMES as usize),
            last_burst: None,
        }
    }

    /// Default timings with a given burst frame spacing.
    pub fn with_frame_interval(frame_interval: f64) -> Self {
        Self::new(
            Self::DEFAULT_IDLE,
            Self::DEFAULT_MIN_INTERVAL,
            frame_interval,
            false,
        )
    }

    /// Default timings, boost cap for the given bit depth.
    pub fn with_ten_bit(ten_bit: bool) -> Self {
        Self::new(
            Self::DEFAULT_IDLE,
            Self::DEFAULT_MIN_INTERVAL,
            1.0 / 60.0,
            ten_bit,
        )
    }

    pub fn idle(&self) -> f64 {
        self.idle
    }

    pub fn min_interval(&self) -> f64 {
        self.min_interval
    }

    /// `MaxAllowedFrameQP` of this tile's next boost.
    pub fn boost_qp(&self) -> i32 {
        self.boost_qp
    }

    /// The last burst that ended.
    pub fn last_burst(&self) -> Option<Burst> {
        self.last_burst
    }

    pub fn in_burst(&self) -> bool {
        self.burst_next_at.is_some()
    }

    /// Frames sent in the running burst.
    pub fn burst_frames_sent(&self) -> u32 {
        self.frames
    }

    /// When the pipeline should look again: the next burst frame, or the
    /// first time a refinement can start. `None` when nothing is waiting
    /// (nothing new since the last refinement).
    pub fn next_deadline(&self) -> Option<f64> {
        if let Some(at) = self.burst_next_at {
            return Some(at);
        }
        let last_complete = self.last_complete?;
        let mut at = last_complete + self.idle;
        if let Some(start) = self.last_start {
            at = at.max(start + self.min_interval);
        }
        if let Some(cut) = self.last_cut {
            at = at.max(cut + Self::RATE_QUIET);
        }
        Some(at)
    }

    /// A complete capture frame touched the tile: cancels a burst at once.
    pub fn complete(&mut self, time: f64) -> Option<Burst> {
        self.last_complete = Some(time);
        self.stop_burst()
    }

    /// The `RateController` decision forwarded by the host (`BitrateChanged`).
    /// A cut (a stall halving is one) ends a burst and holds starts for
    /// [`Self::RATE_QUIET`]; a raise or a hold changes nothing.
    pub fn rate_decision(&mut self, cut: bool, stall: bool, time: f64) -> Option<Burst> {
        if !(cut || stall) {
            return None;
        }
        self.last_cut = Some(time);
        self.interrupt(time)
    }

    /// A keyframe, a recovery or a rate cut at `time` ends the burst; the
    /// tile counts as changed at `time`, so it refines again after the idle
    /// window (and `min_interval`). Nothing happens outside a burst.
    pub fn interrupt(&mut self, time: f64) -> Option<Burst> {
        let burst = self.stop_burst()?;
        self.last_complete = Some(self.last_complete.unwrap_or(time).max(time));
        Some(burst)
    }

    /// Outside a burst: the tile waits for nothing (`next_deadline` `None`)
    /// until a complete frame touches it again (`complete`).
    pub fn forget(&mut self) {
        if self.in_burst() {
            return;
        }
        self.last_complete = None;
    }

    /// Whether a refinement burst should start now.
    pub fn due(&self, now: f64, keyframe_pending: bool, recover_pending: bool) -> bool {
        if self.in_burst() || keyframe_pending || recover_pending {
            return false;
        }
        match self.next_deadline() {
            Some(at) => now >= at,
            None => false,
        }
    }

    /// A refinement started at `time` (same as `burst_started`).
    pub fn refined(&mut self, time: f64) {
        self.burst_started(time);
    }

    pub fn burst_started(&mut self, time: f64) {
        self.last_start = Some(time);
        self.last_complete = None;
        self.burst_next_at = Some(time);
        self.frames = 0;
        self.psnrs.clear();
    }

    /// One burst frame went to the encoder at `time`; `psnr_db` is the luma
    /// PSNR of the newest burst frame output so far, `None` when none or no
    /// MSE. True: go on, the next frame is due at `next_deadline`.
    pub fn burst_frame_sent(&mut self, time: f64, psnr_db: Option<f64>) -> bool {
        if !self.in_burst() {
            return false;
        }
        self.frames += 1;
        if let Some(psnr) = psnr_db {
            self.psnrs.push(psnr);
        }
        let n = self.psnrs.len();
        let plateau = n > Self::PLATEAU_FRAMES
            && self.psnrs[n - 1] - self.psnrs[n - 1 - Self::PLATEAU_FRAMES] < Self::PLATEAU_GAIN_DB;
        if self.frames >= Self::MAX_BURST_FRAMES || plateau {
            self.stop_burst();
            return false;
        }
        self.burst_next_at = Some(time + self.frame_interval);
        true
    }

    /// The newest burst frame never reached an encoder (a capture frame took
    /// its place): not counted, in the burst that ended or in the running
    /// one (a capture frame that does not touch this tile). Back at zero
    /// frames, the next one is the burst's first again (boost, `started`).
    pub fn uncount_last_frame(&mut self) {
        if self.in_burst() {
            self.frames = self.frames.saturating_sub(1);
            return;
        }
        if let Some(burst) = self.last_burst.as_mut() {
            if burst.frames > 0 {
                burst.frames -= 1;
            }
        }
    }

    /// Ends the running burst with no restart (capture frames use
    /// `complete`, keyframes, recoveries and cuts `interrupt`); what it did,
    /// `None` when none ran.
    pub fn stop_burst(&mut self) -> Option<Burst> {
        if !self.in_burst() {
            return None;
        }
        self.burst_next_at = None;
        let burst = Burst {
            frames: self.frames,
            first_psnr_db: self.psnrs.first().copied(),
            last_psnr_db: self.psnrs.last().copied(),
        };
        self.last_burst = Some(burst);
        Some(burst)
    }

    /// The `MaxAllowedFrameQP` for the next burst frame: the tile's cap on
    /// the first frame of a burst when the boost is on, else `None`.
    pub fn frame_boost_qp(&self, boost_enabled: bool) -> Option<i32> {
        (boost_enabled && self.in_burst() && self.frames == 0).then_some(self.boost_qp)
    }

    /// A boosted frame came out at `bytes`: above the guard, the next boosts
    /// of this tile use a cap 4 higher (coarser), at most 51.
    pub fn boosted_frame(&mut self, bytes: i64, tile_bitrate: i64) {
        if bytes <= Self::boost_guard_bytes(tile_bitrate) {
            return;
        }
        self.boost_qp = (self.boost_qp + Self::BOOST_GUARD_STEP).min(Self::MAX_QP);
    }

    /// 141 KB at 10 Mbit/s (the largest boosted frame with no drops after
    /// it, findings 2026-11-29 I3), scaled with the tile bitrate.
    pub fn boost_guard_bytes(tile_bitrate: i64) -> i64 {
        141_000 * tile_bitrate / 10_000_000
    }

    /// Luma PSNR from the encoder's luma MSE, in the stream's bit depth.
    pub fn psnr_db(mse: Option<f64>, ten_bit: bool) -> Option<f64> {
        let mse = mse.filter(|&m| m > 0.0)?;
        let peak = if ten_bit { 1023.0 } else { 255.0 };
        Some(10.0 * (peak * peak / mse).log10())
    }

    /// What a `BitrateChanged` from `previous` to `new` means for
    /// refinement: `(cut, stall)`.
    pub fn classify(previous: Option<i64>, new: i64) -> (bool, bool) {
        match previous {
            Some(prev) if prev > 0 && new < prev => {
                (true, new as f64 <= prev as f64 * Self::STALL_RATIO)
            }
            _ => (false, false),
        }
    }
}

/// Host settings of the refinement: `refine` (on by default, ruling R10) and
/// `refineBoost` (off by default).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RefineSettings {
    pub enabled: bool,
    pub boost: bool,
}

impl Default for RefineSettings {
    fn default() -> Self {
        RefineSettings {
            enabled: true,
            boost: false,
        }
    }
}

impl RefineSettings {
    pub const ENABLED_KEY: &'static str = "refine";
    pub const BOOST_KEY: &'static str = "refineBoost";

    /// Reads the settings; the constant stream turns refinement off.
    pub fn load<T: Tuning + ?Sized>(defaults: &T) -> RefineSettings {
        RefineSettings {
            enabled: !ConstantStreamSetting::enabled(defaults)
                && defaults.bool_or(Self::ENABLED_KEY, true),
            boost: defaults.bool_or(Self::BOOST_KEY, false),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    const INTERVAL: f64 = 1.0 / 60.0;

    fn close(a: f64, b: f64, accuracy: f64) {
        assert!((a - b).abs() <= accuracy, "{a} vs {b}");
    }

    #[test]
    fn due_after50ms_idle_only_once_until_next_change() {
        let mut p = RefinePolicy::default();
        p.complete(0.0);
        assert!(!p.due(0.040, false, false));
        assert!(p.due(0.051, false, false));
        p.refined(0.051);
        assert!(!p.due(0.500, false, false));
    }

    #[test]
    fn never_while_keyframe_or_recovery_pending() {
        let mut p = RefinePolicy::default();
        p.complete(0.0);
        assert!(!p.due(0.100, true, false));
        assert!(!p.due(0.100, false, true));
        assert!(p.due(0.100, false, false));
    }

    #[test]
    fn not_after_a_rate_cut_or_within500ms_of_a_stall() {
        let mut p = RefinePolicy::default();
        p.complete(0.0);
        p.rate_decision(true, false, 0.010);
        assert!(!p.due(0.100, false, false));
        p.rate_decision(false, false, 0.110);
        assert!(!p.due(0.300, false, false), "a raise does not lift it");

        let mut q = RefinePolicy::default();
        q.complete(0.0);
        q.rate_decision(true, true, 0.010);
        q.rate_decision(false, false, 0.060);
        assert!(!q.due(0.300, false, false));
        assert!(!q.due(0.500, false, false));
        close(q.next_deadline().unwrap_or(0.0), 0.510, 1e-9);
        assert!(q.due(0.511, false, false));
    }

    /// R13: a cut holds refinement for 500 ms, then lifts with no further
    /// `BitrateChanged` (a static screen sends no stats, so none may come).
    #[test]
    fn rate_cut_hold_expires_without_a_new_decision() {
        let mut p = RefinePolicy::default();
        p.complete(0.0);
        p.rate_decision(true, false, 0.010);
        close(p.next_deadline().unwrap_or(0.0), 0.510, 1e-9);
        assert!(!p.due(0.509, false, false));
        assert!(p.due(0.511, false, false));
    }

    /// R13: a burst cut short by a keyframe or recovery refines again
    /// through the idle trigger after that frame (and the 250 ms limit).
    #[test]
    fn interrupted_burst_restarts_through_the_idle_trigger() {
        let mut p = RefinePolicy::with_frame_interval(INTERVAL);
        p.complete(0.0);
        p.burst_started(0.05);
        assert!(p.burst_frame_sent(0.05, None));
        assert_eq!(p.interrupt(0.40).map(|b| b.frames), Some(1));
        assert!(!p.in_burst());
        assert!(!p.due(0.449, false, false));
        close(p.next_deadline().unwrap_or(0.0), 0.45, 1e-9);
        assert!(p.due(0.451, false, false));
        let mut idle = RefinePolicy::default();
        assert_eq!(
            idle.interrupt(0.0),
            None,
            "nothing to interrupt outside a burst"
        );
    }

    #[test]
    fn at_most_once_per250ms() {
        // Change at 0, refine at 0.051, change at 0.06, idle: not due before 0.301.
        let mut p = RefinePolicy::default();
        p.complete(0.0);
        assert!(p.due(0.051, false, false));
        p.refined(0.051);
        p.complete(0.060);
        assert!(!p.due(0.120, false, false));
        assert!(!p.due(0.300, false, false));
        close(p.next_deadline().unwrap_or(0.0), 0.301, 1e-9);
        assert!(p.due(0.302, false, false));
    }

    #[test]
    fn burst_stops_at60_frames() {
        let mut p = RefinePolicy::with_frame_interval(INTERVAL);
        p.complete(0.0);
        p.burst_started(0.05);
        assert!(p.in_burst());
        let mut t = 0.05;
        for n in 1..=59 {
            assert!(p.burst_frame_sent(t, None), "frame {n}");
            close(p.next_deadline().unwrap_or(0.0), t + INTERVAL, 1e-9);
            t += INTERVAL;
        }
        assert!(!p.burst_frame_sent(t, None));
        assert!(!p.in_burst());
        assert_eq!(p.last_burst().map(|b| b.frames), Some(60));
        assert_eq!(p.next_deadline(), None);
    }

    #[test]
    fn burst_stops_on_a_psnr_plateau() {
        let mut p = RefinePolicy::with_frame_interval(INTERVAL);
        p.complete(0.0);
        p.burst_started(0.05);
        // Climbs 1 dB a frame, then flattens: the gain over 5 frames falls below 0.1 dB.
        let values = [
            38.0, 39.0, 40.0, 41.0, 42.0, 43.0, 44.0, 45.0, 45.5, 45.6, 45.62, 45.64, 45.66, 45.68,
            45.69,
        ];
        let mut stopped_at = None;
        for (i, v) in values.iter().enumerate() {
            if stopped_at.is_some() {
                break;
            }
            if !p.burst_frame_sent(0.05 + i as f64 * INTERVAL, Some(*v)) {
                stopped_at = Some(i);
            }
        }
        // Gain over the last 5 frames: 0.18 at 45.68 (45.5 five frames before), 0.09 at 45.69: stop.
        assert_eq!(stopped_at, Some(14));
        assert!(!p.in_burst());
        assert_eq!(p.last_burst().and_then(|b| b.first_psnr_db), Some(38.0));
        assert_eq!(p.last_burst().and_then(|b| b.last_psnr_db), Some(45.69));
        assert_eq!(p.last_burst().map(|b| b.frames), Some(15));
    }

    #[test]
    fn no_plateau_stop_without_mse() {
        let mut p = RefinePolicy::with_frame_interval(INTERVAL);
        p.complete(0.0);
        p.burst_started(0.05);
        for i in 0..20 {
            let psnr = if i < 3 { Some(40.0) } else { None };
            assert!(p.burst_frame_sent(0.05 + f64::from(i) * INTERVAL, psnr));
        }
        assert!(p.in_burst());
    }

    #[test]
    fn a_capture_frame_cancels_the_burst() {
        let mut p = RefinePolicy::with_frame_interval(INTERVAL);
        p.complete(0.0);
        assert!(p.due(0.05, false, false));
        p.burst_started(0.05);
        assert!(p.burst_frame_sent(0.05, Some(40.0)));
        let ended = p.complete(0.06);
        assert_eq!(ended.map(|b| b.frames), Some(1));
        assert!(!p.in_burst());
        assert!(!p.due(0.07, false, false));
        // Idle again after the change: due once the 250 ms since the last start passed.
        close(p.next_deadline().unwrap_or(0.0), 0.30, 1e-9);
    }

    #[test]
    fn keyframe_recovery_or_rate_cut_ends_the_burst() {
        let mut p = RefinePolicy::with_frame_interval(INTERVAL);
        p.complete(0.0);
        p.burst_started(0.05);
        assert!(p.burst_frame_sent(0.05, None));
        assert_eq!(p.stop_burst().map(|b| b.frames), Some(1));
        assert!(!p.in_burst());
        assert_eq!(p.stop_burst(), None, "only once");

        let mut q = RefinePolicy::with_frame_interval(INTERVAL);
        q.complete(0.0);
        q.burst_started(0.05);
        q.rate_decision(false, false, 0.06);
        assert!(q.in_burst(), "a raise or a hold does not stop it");
        assert!(q.rate_decision(true, false, 0.07).is_some());
        assert!(!q.in_burst());
    }

    #[test]
    fn rate_classification() {
        assert_eq!(RefinePolicy::classify(None, 10_000_000), (false, false));
        assert_eq!(
            RefinePolicy::classify(Some(10_000_000), 10_500_000),
            (false, false)
        );
        assert_eq!(
            RefinePolicy::classify(Some(10_000_000), 8_500_000),
            (true, false)
        );
        assert_eq!(
            RefinePolicy::classify(Some(10_000_000), 6_744_000),
            (true, false)
        );
        // Halving of the total with the 256 kbit/s audio budget taken off the video.
        assert_eq!(
            RefinePolicy::classify(Some(19_744_000), 9_744_000),
            (true, true)
        );
    }

    // Boost

    #[test]
    fn boost_is_off_by_default() {
        let defaults: HashMap<String, String> = HashMap::new();
        let settings = RefineSettings::load(&defaults);
        assert!(settings.enabled, "refinement on by default");
        assert!(!settings.boost, "boost off by default");
        assert!(!RefineSettings::default().boost);

        let mut p = RefinePolicy::default();
        p.complete(0.0);
        p.burst_started(0.05);
        assert_eq!(p.frame_boost_qp(settings.boost), None);
        assert_eq!(
            p.frame_boost_qp(true),
            Some(21),
            "first frame only, when on"
        );
        assert!(p.burst_frame_sent(0.05, None));
        assert_eq!(p.frame_boost_qp(true), None, "not on later frames");
        assert_eq!(RefinePolicy::with_ten_bit(true).boost_qp(), 34);
    }

    /// Not in the Swift suite: the settings parse the tuning strings, and the
    /// constant stream turns refinement off.
    #[test]
    fn settings_parse_tuning_strings() {
        let mut defaults: HashMap<String, String> = HashMap::new();
        defaults.insert("refine".into(), "NO".into());
        defaults.insert("refineBoost".into(), "YES".into());
        assert_eq!(
            RefineSettings::load(&defaults),
            RefineSettings {
                enabled: false,
                boost: true
            }
        );
        defaults.insert("refine".into(), "1".into());
        assert!(RefineSettings::load(&defaults).enabled);
        defaults.insert("constantStream".into(), "true".into());
        assert!(!RefineSettings::load(&defaults).enabled);
    }

    #[test]
    fn boost_guard_raises_the_cap_by4() {
        assert_eq!(RefinePolicy::boost_guard_bytes(10_000_000), 141_000);
        assert_eq!(RefinePolicy::boost_guard_bytes(20_000_000), 282_000);
        assert_eq!(RefinePolicy::boost_guard_bytes(5_000_000), 70_500);
        let mut p = RefinePolicy::default();
        p.boosted_frame(141_000, 10_000_000);
        assert_eq!(p.boost_qp(), 21, "at the guard: kept");
        p.boosted_frame(141_001, 10_000_000);
        assert_eq!(p.boost_qp(), 25);
        for _ in 0..10 {
            p.boosted_frame(900_000, 10_000_000);
        }
        assert_eq!(p.boost_qp(), 51, "never above 51");
    }

    // Quality metrics

    #[test]
    fn psnr_from_luma_mse() {
        close(
            RefinePolicy::psnr_db(Some(1.0), false).unwrap_or(0.0),
            48.13,
            0.01,
        );
        close(
            RefinePolicy::psnr_db(Some(1.0), true).unwrap_or(0.0),
            60.20,
            0.01,
        );
        assert_eq!(RefinePolicy::psnr_db(None, false), None);
        assert_eq!(RefinePolicy::psnr_db(Some(0.0), false), None);
    }
}
