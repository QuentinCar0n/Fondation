//! The host side of predictive admission (spec 5.4, 5.5) and the settings
//! that turn it on, ported from the Mac host's `FrameAdmission.swift`.
//!
//! [`crate::ContentClass`] and [`AdmissionDecision`] mirror the types of the same
//! name in `jumpspace-host-core::admission` (this crate has no dependency);
//! a host maps them one to one.

pub use crate::tuning::{parse_bool, parse_integer, Tuning};
use crate::{ContentClass, Rect, SurfaceId};

/// What to do with one captured frame. Mirrors
/// `jumpspace_host_core::admission::AdmissionDecision`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AdmissionDecision {
    /// Encode and send; `false` drops the surface (keep only the newest).
    pub admit: bool,
    /// Encoded size to aim at for this frame, in bytes (0 when skipped).
    pub budget_bytes: u32,
    /// Motion floor cuts went on for 500 ms: step the scale down once.
    pub want_scale_step: bool,
}

/// Canvas backpressure while predictive admission drives. Move and record
/// updates are never asked (only HEVC frames are), so without it they pile
/// up in the host pacer at the budget rate after a cut. A run waits while
/// the pacer holds more than the admission bound (spec 5.4, 25 ms) and is
/// retried one frame interval later on the newest capture, with a full diff.
#[derive(Debug, Clone, Copy)]
pub struct CanvasBackpressure;

impl CanvasBackpressure {
    pub const LIMIT_MS: f64 = 25.0;

    pub fn should_wait(backlog_ms: f64, admission_driving: bool) -> bool {
        admission_driving && backlog_ms > Self::LIMIT_MS
    }
}

/// Host tuning key `predictiveAdmission` (admission spec, section 7), on by
/// default. `-predictiveAdmission NO` on the command line arrives as the
/// string "NO", so the value is parsed as a Bool, not compared.
#[derive(Debug, Clone, Copy)]
pub struct PredictiveAdmissionSetting;

impl PredictiveAdmissionSetting {
    pub const KEY: &'static str = "predictiveAdmission";

    pub fn enabled<T: Tuning + ?Sized>(defaults: &T) -> bool {
        if ConstantStreamSetting::enabled(defaults) {
            return false;
        }
        defaults.bool_or(Self::KEY, true)
    }
}

/// Host tuning key `constantStream` (off by default): the stream keeps one
/// shape for the whole session, like a plain game streamer. No canvas, no
/// refinement, no predictive admission. The video bitrate starts at
/// `constantBitrateMbps` (5 to 150, default 60), a ceiling of the rate
/// controller: it cuts below it on loss, queueing delay or a stall and ramps
/// back to it, so a Wi-Fi capacity drop costs bitrate, not lost frames. The
/// resolution and frame rate stay those of the session start.
#[derive(Debug, Clone, Copy)]
pub struct ConstantStreamSetting;

impl ConstantStreamSetting {
    pub const KEY: &'static str = "constantStream";
    pub const BITRATE_KEY: &'static str = "constantBitrateMbps";
    pub const FEC_FLOOR_KEY: &'static str = "constantFecFloorPercent";
    /// 60: on a real iPad over home Wi-Fi (5 GHz, 80 MHz, AWDL on), with the
    /// controller holding its ramp on the client's queue delay, 60 reached
    /// 60 Mbit/s and lost no more than 40 (two runs each: 3 and 14 lost
    /// against 3 and 19, 75 against 69 displayed frames a second). Before
    /// that control, 60 swung between 28 and 60 Mbit/s and lost 48 in 30 s.
    pub const DEFAULT_BITRATE_MBPS: i64 = 60;

    pub fn enabled<T: Tuning + ?Sized>(defaults: &T) -> bool {
        defaults.bool_or(Self::KEY, false)
    }

    /// The constant rate in bit/s: `constantBitrateMbps` when within 5 to
    /// 150, else the default.
    pub fn bitrate_bps<T: Tuning + ?Sized>(defaults: &T) -> i64 {
        let mbps = defaults.integer(Self::BITRATE_KEY);
        let mbps = if (5..=150).contains(&mbps) {
            mbps
        } else {
            Self::DEFAULT_BITRATE_MBPS
        };
        mbps * 1_000_000
    }

    /// Ceiling handed to `HostService.setMaxBitrate`: the constant rate, or
    /// 0 (no ceiling) when the constant stream is off.
    pub fn max_bitrate_bps<T: Tuning + ?Sized>(defaults: &T) -> u32 {
        if !Self::enabled(defaults) {
            return 0;
        }
        u32::try_from(Self::bitrate_bps(defaults)).unwrap_or(u32::MAX)
    }

    /// RaptorQ repair floor of the constant stream: a fixed 20 % margin
    /// against Wi-Fi loss bursts (Moonlight sends about 20 % per frame), so a
    /// burst costs repair symbols, not a lost frame and a recovery. 0 when
    /// the constant stream is off (the controller's ratio alone).
    /// `constantFecFloorPercent` (0 to 50) overrides the 20 % for A/B runs.
    pub fn fec_floor<T: Tuning + ?Sized>(defaults: &T) -> f32 {
        if !Self::enabled(defaults) {
            return 0.0;
        }
        if defaults.contains(Self::FEC_FLOOR_KEY) {
            let percent = defaults.integer(Self::FEC_FLOOR_KEY).clamp(0, 50);
            // At most 50: exact in f32.
            return percent as f32 / 100.0;
        }
        0.20
    }
}

/// The host side of predictive admission (spec 5.4): every frame handed to
/// the encoders is asked first (`HostService.admitFrame`). A skip drops the
/// frame: the pipeline keeps only its newest captured surface (`lastSource`)
/// and asks again with it later when no newer capture comes. The gate never
/// holds a surface itself, so a skip never keeps a capture surface from the
/// capture source.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct AdmissionGate {
    /// The newest skipped retryable surface and the class it was asked with.
    pending: Option<(SurfaceId, ContentClass)>,
    /// Frames skipped since the last `reset` (diagnostics).
    skips: u64,
}

impl AdmissionGate {
    pub fn new() -> Self {
        Self::default()
    }

    /// Frames skipped since the last `reset` (diagnostics).
    pub fn skips(&self) -> u64 {
        self.skips
    }

    /// Keyframe contract: while a keyframe is owed every frame asks with
    /// `Keyframe`, whatever its content, until one is admitted.
    pub fn ask_class(content: ContentClass, keyframe_owed: bool) -> ContentClass {
        if keyframe_owed {
            ContentClass::Keyframe
        } else {
            content
        }
    }

    /// `decision` for a frame asked with `asked`. Admitted: its byte budget,
    /// and nothing waits any more (a newer frame went). Skipped: `None`; a
    /// retryable `surface` (a capture frame of an HEVC only session) becomes
    /// the one to send later, replacing (dropping) any older one. Canvas
    /// frames pass `None`: the engine retries them.
    pub fn decided(
        &mut self,
        decision: AdmissionDecision,
        surface: Option<SurfaceId>,
        asked: ContentClass,
    ) -> Option<u32> {
        if decision.admit {
            self.pending = None;
            return Some(decision.budget_bytes);
        }
        self.skips += 1;
        if let Some(surface) = surface {
            self.pending = Some((surface, asked));
        }
        None
    }

    /// The class to ask again with when the newest captured surface is the
    /// skipped one; `None` when nothing waits, or a newer capture replaced it.
    pub fn retry_class(&self, newest: Option<SurfaceId>) -> Option<ContentClass> {
        match (self.pending, newest) {
            (Some((surface, class)), Some(newest)) if surface == newest => Some(class),
            _ => None,
        }
    }

    /// A new stream or a stop.
    pub fn reset(&mut self) {
        *self = Self::default();
    }
}

/// What the pipeline's deferred check does for admission (`runCheck`):
/// resubmit `lastSource` now, or check again at `recheck_at`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RetryPlan {
    pub resubmit: bool,
    pub recheck_at: Option<f64>,
}

/// Plans the deferred admission check, see [`AdmissionRetry::plan`].
#[derive(Debug, Clone, Copy)]
pub struct AdmissionRetry;

impl AdmissionRetry {
    /// An owed keyframe admission skipped is resubmitted at every check
    /// (keyframe contract). A skipped newest capture is resubmitted once the
    /// screen is still (no capture for a frame interval); before that the
    /// check comes again at `last_capture_at + frame_interval`, since the
    /// check that runs may be an earlier skip's (`scheduleCheckLocked` keeps
    /// only the earliest), so the newest is never lost when the capture stops.
    pub fn plan(
        now: f64,
        last_capture_at: Option<f64>,
        frame_interval: f64,
        keyframe_pending: bool,
        skipped_waiting: bool,
    ) -> RetryPlan {
        if keyframe_pending {
            return RetryPlan {
                resubmit: true,
                recheck_at: None,
            };
        }
        let Some(last_capture_at) = last_capture_at.filter(|_| skipped_waiting) else {
            return RetryPlan {
                resubmit: false,
                recheck_at: None,
            };
        };
        if now - last_capture_at >= frame_interval - 1e-9 {
            return RetryPlan {
                resubmit: true,
                recheck_at: None,
            };
        }
        RetryPlan {
            resubmit: false,
            recheck_at: Some(last_capture_at + frame_interval),
        }
    }
}

/// The stream's frame rate (spec section 3): the lower of predictive
/// admission's target and the rung the stream runs at without it (the
/// governor's, or the client's rate without a governor).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameRateArbiter {
    rung: i32,
    /// Admission's frame rate target; `None` while admission does not drive.
    admission: Option<i32>,
    /// The content policy's cap (`contentClassifier=act`, a video at 60);
    /// `None`: none.
    content: Option<i32>,
}

impl FrameRateArbiter {
    pub fn new(rung: i32, admission: Option<i32>, content: Option<i32>) -> Self {
        FrameRateArbiter {
            rung: rung.max(1),
            admission,
            content,
        }
    }

    /// An arbiter at `rung` with no admission target and no content cap.
    pub fn with_rung(rung: i32) -> Self {
        Self::new(rung, None, None)
    }

    pub fn rung(&self) -> i32 {
        self.rung
    }

    pub fn admission(&self) -> Option<i32> {
        self.admission
    }

    pub fn content(&self) -> Option<i32> {
        self.content
    }

    /// The applied rate: the rung capped by admission's target and by the
    /// content cap.
    pub fn applied(&self) -> i32 {
        let value = Self::value(self.admission, self.rung);
        match self.content {
            Some(content) if content > 0 => value.min(content).max(1),
            _ => value,
        }
    }

    /// The capture's rate: the rung only. Admission's target never
    /// reconfigures the capture stream (a hitch); it paces by skipping.
    pub fn capture_fps(&self) -> i32 {
        self.rung
    }

    /// The applied rate: `rung` capped by `admission` (0 or `None`: no target).
    pub fn value(admission: Option<i32>, rung: i32) -> i32 {
        match admission {
            Some(admission) if admission > 0 => admission.min(rung).max(1),
            _ => rung.max(1),
        }
    }

    /// A new rung (governor step, snap, reset). The new applied rate when
    /// it changed.
    pub fn set_rung(&mut self, fps: i32) -> Option<i32> {
        let before = self.applied();
        self.rung = fps.max(1);
        self.changed_from(before)
    }

    /// The content policy's cap, `None` for none. The new applied rate when
    /// it changed.
    pub fn set_content(&mut self, fps: Option<i32>) -> Option<i32> {
        let before = self.applied();
        self.content = fps.filter(|&f| f > 0);
        self.changed_from(before)
    }

    /// Admission's target (`AdmissionChanged`), `None` when it stops driving
    /// (`BitrateChanged` again). The new applied rate when it changed.
    pub fn set_admission(&mut self, fps: Option<i32>) -> Option<i32> {
        let before = self.applied();
        self.admission = fps.filter(|&f| f > 0);
        self.changed_from(before)
    }

    fn changed_from(&self, before: i32) -> Option<i32> {
        let applied = self.applied();
        (applied != before).then_some(applied)
    }
}

/// The encoders' cap from admitted frames' `budget_bytes` while predictive
/// admission drives (spec 5.5): the frame budget times the frame rate. Flag
/// off or an older peer (`RateController` drives): no cap, the encoders run
/// at the link share exactly as before. Keyframe budgets never size the
/// encoders. A cut of [`AdmissionBudget::CUT_STEP`] or more (a drain probe,
/// a spike or a motion floor cut) applies at once, and so does a rise when
/// the class goes up (still or typing to motion: a scroll starting is not
/// encoded at the still rate); any other change of
/// [`AdmissionBudget::CHANGE_STEP`] or more at most every
/// [`AdmissionBudget::HOLD`], so the encoder is not reconfigured every frame.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct AdmissionBudget {
    cap: Option<i64>,
    driving: bool,
    applied_at: Option<f64>,
    /// The class of the last admitted non keyframe frame.
    last_class: Option<ContentClass>,
}

impl AdmissionBudget {
    pub const HOLD: f64 = 0.1;
    pub const CUT_STEP: f64 = 0.2;
    pub const CHANGE_STEP: f64 = 0.05;

    pub fn new() -> Self {
        Self::default()
    }

    /// The encoders' cap in bit/s; `None`: no cap.
    pub fn cap(&self) -> Option<i64> {
        self.cap
    }

    pub fn driving(&self) -> bool {
        self.driving
    }

    pub fn bitrate(budget_bytes: i64, fps: i32) -> i64 {
        budget_bytes.max(0) * 8 * i64::from(fps.max(1))
    }

    /// The encoders' total: the link share, capped while admission drives.
    pub fn encoder_total(link: i64, cap: Option<i64>) -> i64 {
        link.min(cap.unwrap_or(i64::MAX))
    }

    /// Admission starts or stops driving. True when the cap changed (gone).
    pub fn set_driving(&mut self, on: bool) -> bool {
        self.driving = on;
        if on || self.cap.is_none() {
            return false;
        }
        self.cap = None;
        self.applied_at = None;
        true
    }

    /// An admitted frame of `content_class` with `budget_bytes`. True when
    /// the cap changed (apply it to the encoders).
    pub fn admitted(
        &mut self,
        budget_bytes: i64,
        fps: i32,
        content_class: ContentClass,
        now: f64,
    ) -> bool {
        if !self.driving || budget_bytes <= 0 || content_class == ContentClass::Keyframe {
            return false;
        }
        let bps = Self::bitrate(budget_bytes, fps);
        let class_rose = content_class == ContentClass::Motion
            && self.last_class.is_some_and(|c| c != ContentClass::Motion);
        self.last_class = Some(content_class);
        if let (Some(cap), Some(applied_at)) = (self.cap, self.applied_at) {
            let base = cap.max(1) as f64;
            let delta = bps as f64 - base;
            let cut = delta <= -Self::CUT_STEP * base;
            let rise = class_rose && delta >= Self::CHANGE_STEP * base;
            let held =
                delta.abs() >= Self::CHANGE_STEP * base && now - applied_at >= Self::HOLD - 1e-9;
            if !(cut || rise || held) {
                return false;
            }
        }
        self.cap = Some(bps);
        self.applied_at = Some(now);
        true
    }

    pub fn reset(&mut self) {
        *self = Self::default();
    }
}

/// A whole frame out of the encoders, see [`EncodedSizeTally::encoded`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EncodedFrame {
    /// The class it was asked with, `Keyframe` when a tile came out as one.
    pub content_class: ContentClass,
    /// Every tile's parameter sets and AVCC, clamped to `u32`.
    pub bytes: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct OpenFrame {
    frame_id: u32,
    epoch: u64,
    content_class: ContentClass,
    tiles_left: u32,
    bytes: i64,
}

/// The encoded size of each admitted frame (all its tiles: parameter sets
/// and AVCC), for `HostService.onFrameEncoded`. The Mac writes it on encoder
/// threads behind its own lock. A frame one of whose tiles the encoder
/// dropped never completes: the oldest open frames are forgotten past
/// [`EncodedSizeTally::MAX_OPEN`]. Tiles of another encoder set (`epoch`)
/// never count; a burst frame replaced by a capture frame encodes none (its
/// jobs skip), and its reused id starts over.
///
/// The open frames live in one buffer of `MAX_OPEN + 1` slots, oldest first,
/// allocated once: no allocation per frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EncodedSizeTally {
    /// Open frames, oldest first.
    open: Vec<OpenFrame>,
}

impl Default for EncodedSizeTally {
    fn default() -> Self {
        EncodedSizeTally {
            open: Vec::with_capacity(Self::MAX_OPEN + 1),
        }
    }
}

impl EncodedSizeTally {
    pub const MAX_OPEN: usize = 16;

    pub fn new() -> Self {
        Self::default()
    }

    pub fn open_count(&self) -> usize {
        self.open.len()
    }

    /// An admitted frame of `tiles` tiles went to the encoders. A reused id
    /// (a capture frame that took a burst frame's place) starts over and
    /// keeps its place in the age order.
    pub fn submitted(
        &mut self,
        frame_id: u32,
        epoch: u64,
        tiles: u32,
        content_class: ContentClass,
    ) {
        let entry = OpenFrame {
            frame_id,
            epoch,
            content_class,
            tiles_left: tiles.max(1),
            bytes: 0,
        };
        if let Some(slot) = self.open.iter_mut().find(|e| e.frame_id == frame_id) {
            *slot = entry;
        } else {
            self.open.push(entry);
        }
        while self.open.len() > Self::MAX_OPEN {
            self.open.remove(0);
        }
    }

    /// One tile of `frame_id` of encoder set `epoch` came out of its
    /// encoder. The frame's class (`Keyframe` when a tile came out as one)
    /// and total size once its last tile is in; `None` before, and for an
    /// unknown id or another set.
    pub fn encoded(
        &mut self,
        frame_id: u32,
        epoch: u64,
        bytes: i64,
        keyframe: bool,
    ) -> Option<EncodedFrame> {
        let index = self.open.iter().position(|e| e.frame_id == frame_id)?;
        let entry = &mut self.open[index];
        if entry.epoch != epoch {
            return None;
        }
        entry.bytes = entry.bytes.saturating_add(bytes.max(0));
        if keyframe {
            entry.content_class = ContentClass::Keyframe;
        }
        entry.tiles_left = entry.tiles_left.saturating_sub(1);
        if entry.tiles_left > 0 {
            return None;
        }
        let done = self.open.remove(index);
        Some(EncodedFrame {
            content_class: done.content_class,
            bytes: u32::try_from(done.bytes).unwrap_or(u32::MAX),
        })
    }

    pub fn reset(&mut self) {
        self.open.clear();
    }
}

/// The content class of a capture frame of an HEVC only session (no
/// canvas): from the capture's changed rects. Nothing changed: `Still`; at
/// most [`HevcContentClass::TYPING_MAX_FRACTION`] of the screen: `Typing`;
/// more, or unknown (no diff): `Motion`. Canvas sessions take the engine's
/// class (`CanvasContentClass`).
#[derive(Debug, Clone, Copy)]
pub struct HevcContentClass;

impl HevcContentClass {
    pub const TYPING_MAX_FRACTION: f64 = 0.02;

    pub fn classify(changed: Option<&[Rect]>, width: i64, height: i64) -> ContentClass {
        let Some(changed) = changed else {
            return ContentClass::Motion;
        };
        let area: f64 = changed.iter().map(Rect::area).sum();
        if area <= 0.0 {
            return ContentClass::Still;
        }
        let screen = (width.max(1) * height.max(1)) as f64;
        if area / screen <= Self::TYPING_MAX_FRACTION {
            ContentClass::Typing
        } else {
            ContentClass::Motion
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SKIP: AdmissionDecision = AdmissionDecision {
        admit: false,
        budget_bytes: 0,
        want_scale_step: false,
    };

    fn admit(bytes: u32) -> AdmissionDecision {
        AdmissionDecision {
            admit: true,
            budget_bytes: bytes,
            want_scale_step: false,
        }
    }

    /// Bench t9-r1 (wifi-spikes, canvas on): with admission driving, canvas
    /// move and record updates are never asked, so after a cut the host
    /// pacer held up to 793 frames. A canvas run waits while the pacer holds
    /// more than the 25 ms admission bound; `RateController` sessions keep
    /// the governor's backlog input instead and never wait here.
    #[test]
    fn canvas_run_waits_only_while_admission_backlog_is_over_bound() {
        assert!(!CanvasBackpressure::should_wait(0.0, true));
        assert!(!CanvasBackpressure::should_wait(25.0, true));
        assert!(CanvasBackpressure::should_wait(26.0, true));
        assert!(CanvasBackpressure::should_wait(4000.0, true));
        assert!(!CanvasBackpressure::should_wait(4000.0, false));
    }

    #[test]
    fn skip_decision_drops_surface_and_keeps_newest() {
        let (a, b, c, d) = (SurfaceId(1), SurfaceId(2), SurfaceId(3), SurfaceId(4));
        let mut gate = AdmissionGate::new();
        assert_eq!(
            gate.decided(SKIP, Some(a), ContentClass::Motion),
            None,
            "a skip encodes nothing"
        );
        assert_eq!(
            gate.retry_class(Some(a)),
            Some(ContentClass::Motion),
            "the newest skipped surface waits"
        );
        assert_eq!(gate.decided(SKIP, Some(b), ContentClass::Typing), None);
        assert_eq!(
            gate.retry_class(Some(a)),
            None,
            "the older skipped surface is dropped, never queued"
        );
        assert_eq!(
            gate.retry_class(Some(b)),
            Some(ContentClass::Typing),
            "only the newest one is kept"
        );
        assert_eq!(gate.skips(), 2);
        assert_eq!(
            gate.decided(admit(5000), Some(c), ContentClass::Motion),
            Some(5000)
        );
        assert_eq!(
            gate.retry_class(Some(c)),
            None,
            "nothing waits once a newer frame went"
        );
        assert_eq!(gate.retry_class(Some(b)), None);
        // The gate never holds a surface: it stores an id only (the Swift
        // weak reference check has no Rust counterpart).
        assert_eq!(gate.decided(SKIP, Some(d), ContentClass::Still), None);
        // A frame with no retryable surface (a canvas frame: the engine
        // retries it) leaves nothing waiting.
        let mut canvas = AdmissionGate::new();
        assert_eq!(canvas.decided(SKIP, None, ContentClass::Motion), None);
        assert_eq!(canvas.retry_class(Some(a)), None);
        canvas.reset();
        assert_eq!(canvas.skips(), 0);
    }

    /// Keyframe contract: while a keyframe is owed every frame asks with
    /// `Keyframe`, whatever its content, until one is admitted.
    #[test]
    fn keyframe_asked_until_admitted() {
        assert_eq!(
            AdmissionGate::ask_class(ContentClass::Motion, true),
            ContentClass::Keyframe
        );
        assert_eq!(
            AdmissionGate::ask_class(ContentClass::Still, true),
            ContentClass::Keyframe
        );
        assert_eq!(
            AdmissionGate::ask_class(ContentClass::Typing, false),
            ContentClass::Typing
        );
        assert_eq!(
            AdmissionGate::ask_class(ContentClass::Keyframe, false),
            ContentClass::Keyframe
        );
    }

    /// Spec 5.5 and section 3: the applied rate (encoders, host-core's
    /// pacing) is the lower of admission's target and the governor's rung;
    /// without an admission target the rung.
    #[test]
    fn applied_fps_is_min_of_admission_and_governor() {
        let mut rate = FrameRateArbiter::with_rung(120);
        assert_eq!(rate.applied(), 120);
        assert_eq!(
            rate.set_admission(Some(60)),
            Some(60),
            "admission lower: applied"
        );
        assert_eq!(
            rate.set_rung(90),
            None,
            "governor steps to 90: still 60, nothing to apply"
        );
        assert_eq!(rate.applied(), 60);
        assert_eq!(
            rate.set_admission(Some(120)),
            Some(90),
            "admission higher: the governor's rung"
        );
        assert_eq!(rate.set_rung(60), Some(60));
        assert_eq!(rate.set_admission(Some(90)), None);
        assert_eq!(rate.set_rung(120), Some(90));
        assert_eq!(rate.set_admission(Some(30)), Some(30), "safe mode");
        assert_eq!(
            rate.set_admission(None),
            Some(120),
            "admission off: the rung alone"
        );
        assert_eq!(rate.set_admission(Some(0)), None, "0 is no target");
        assert_eq!(rate.applied(), 120);
        assert_eq!(FrameRateArbiter::value(Some(60), 120), 60);
        assert_eq!(FrameRateArbiter::value(Some(120), 90), 90);
        assert_eq!(FrameRateArbiter::value(None, 90), 90);
    }

    /// The capture runs at the rung only: admission's target never touches
    /// the capture configuration (a reconfiguration hitches); admission
    /// paces by skipping.
    #[test]
    fn admission_fps_never_touches_capture_rate() {
        let mut rate = FrameRateArbiter::with_rung(120);
        for fps in [60, 90, 30, 120, 0] {
            let _ = rate.set_admission(Some(fps));
            assert_eq!(
                rate.capture_fps(),
                120,
                "admission {fps}: the capture stays at the rung"
            );
        }
        let _ = rate.set_admission(Some(60));
        let _ = rate.set_rung(90);
        assert_eq!(rate.capture_fps(), 90, "a governor step moves the capture");
        assert_eq!(rate.applied(), 60);
    }

    /// Flag off (or an older peer): `RateController` drives, the frame
    /// budget never caps the encoders, which run at the link share exactly
    /// as before.
    #[test]
    fn budget_ignored_while_admission_does_not_drive() {
        let mut budget = AdmissionBudget::new();
        assert!(!budget.admitted(1000, 120, ContentClass::Motion, 0.0));
        assert_eq!(budget.cap(), None);
        assert_eq!(
            AdmissionBudget::encoder_total(20_000_000, budget.cap()),
            20_000_000
        );
        assert!(!budget.set_driving(true), "no cap yet: nothing to apply");
        assert!(budget.admitted(10_000, 120, ContentClass::Motion, 1.0));
        assert_eq!(budget.cap(), Some(9_600_000));
        assert_eq!(
            AdmissionBudget::encoder_total(20_000_000, budget.cap()),
            9_600_000
        );
        assert!(
            budget.set_driving(false),
            "admission stops driving: the cap goes"
        );
        assert_eq!(budget.cap(), None);
        assert_eq!(
            AdmissionBudget::encoder_total(20_000_000, budget.cap()),
            20_000_000
        );
        assert!(!budget.admitted(10_000, 120, ContentClass::Motion, 2.0));
        assert_eq!(budget.cap(), None);
    }

    /// Spec 5.5: the encoders change at most every 100 ms, except a cut (a
    /// drain probe, a spike or a motion floor cut shows as a budget drop),
    /// which applies at once. Keyframe budgets never size the encoders.
    #[test]
    fn encoder_budget_held_one_hundred_ms_except_cuts() {
        assert_eq!(AdmissionBudget::bitrate(10_000, 120), 9_600_000);
        let mut budget = AdmissionBudget::new();
        let _ = budget.set_driving(true);
        assert!(
            budget.admitted(10_000, 120, ContentClass::Motion, 0.0),
            "the first value"
        );
        assert!(
            !budget.admitted(100_000, 120, ContentClass::Keyframe, 0.2),
            "a keyframe's budget never sizes the encoders"
        );
        assert_eq!(budget.cap(), Some(9_600_000));
        assert!(
            budget.admitted(6_000, 120, ContentClass::Motion, 0.22),
            "a cut at once"
        );
        assert_eq!(budget.cap(), Some(5_760_000));
        assert!(
            !budget.admitted(10_000, 120, ContentClass::Motion, 0.3),
            "held 100 ms"
        );
        assert!(budget.admitted(10_000, 120, ContentClass::Motion, 0.33));
        assert_eq!(budget.cap(), Some(9_600_000));
        assert!(
            !budget.admitted(9_900, 120, ContentClass::Motion, 1.0),
            "a 1 percent move"
        );
        // Per frame budgets wobbling by 8 percent at 120 fps for 1 s: at
        // most one change per 100 ms plus the cuts.
        let mut b = AdmissionBudget::new();
        let _ = b.set_driving(true);
        let mut changes = 0;
        for i in 0..120 {
            let bytes = if i % 2 == 0 { 10_000 } else { 10_800 };
            if b.admitted(bytes, 120, ContentClass::Motion, f64::from(i) / 120.0) {
                changes += 1;
            }
        }
        assert!(changes <= 11, "never every frame");
        assert!(changes > 0);
    }

    /// Fix round 2: the class going up (still or typing to motion, a scroll
    /// starting) applies the budget rise at once, so the first motion frames
    /// are not encoded at the still rate for 100 ms.
    #[test]
    fn class_rise_applies_budget_at_once() {
        let mut budget = AdmissionBudget::new();
        let _ = budget.set_driving(true);
        assert!(budget.admitted(4_000, 120, ContentClass::Still, 0.0));
        assert!(
            !budget.admitted(8_000, 120, ContentClass::Typing, 0.01),
            "typing: no rise in rank"
        );
        assert!(
            budget.admitted(8_000, 120, ContentClass::Motion, 0.02),
            "a scroll starts: at once"
        );
        assert_eq!(budget.cap(), Some(7_680_000));
        assert!(
            !budget.admitted(9_000, 120, ContentClass::Motion, 0.03),
            "motion to motion: held"
        );
        assert!(
            !budget.admitted(9_000, 120, ContentClass::Still, 0.04),
            "back to still: held"
        );
        assert!(
            budget.admitted(9_000, 120, ContentClass::Motion, 0.05),
            "still to motion again"
        );
    }

    /// `on_frame_encoded` gets the whole frame (every tile's parameter sets
    /// and AVCC) once its last tile is out, with the class it was asked
    /// with, or `Keyframe` when a tile came out as one. Tiles of another
    /// encoder set (an old epoch) are dropped; a reused id starts over.
    #[test]
    fn encoded_size_sums_tiles_of_a_frame() {
        let mut tally = EncodedSizeTally::new();
        tally.submitted(7, 1, 2, ContentClass::Motion);
        assert_eq!(tally.encoded(7, 1, 1000, false), None);
        let done = tally.encoded(7, 1, 500, false);
        assert_eq!(done.map(|d| d.content_class), Some(ContentClass::Motion));
        assert_eq!(done.map(|d| d.bytes), Some(1500));
        assert_eq!(tally.encoded(7, 1, 10, false), None, "reported once");
        assert_eq!(
            tally.encoded(99, 1, 10, false),
            None,
            "a frame never admitted"
        );
        // The encoder made a keyframe of a motion frame: reported as one.
        tally.submitted(8, 1, 2, ContentClass::Motion);
        assert_eq!(tally.encoded(8, 1, 9000, true), None);
        assert_eq!(
            tally.encoded(8, 1, 100, false).map(|d| d.content_class),
            Some(ContentClass::Keyframe)
        );
        // A stale tile of an old encoder set never counts.
        tally.submitted(9, 2, 1, ContentClass::Still);
        assert_eq!(tally.encoded(9, 1, 50_000, false), None, "old epoch");
        assert_eq!(tally.encoded(9, 2, 40, false).map(|d| d.bytes), Some(40));
        // A reused id (a capture frame that took a burst frame's place) starts over.
        tally.submitted(10, 2, 2, ContentClass::Still);
        assert_eq!(tally.encoded(10, 2, 700, false), None);
        tally.submitted(10, 2, 2, ContentClass::Motion);
        assert_eq!(tally.encoded(10, 2, 5, false), None);
        assert_eq!(tally.encoded(10, 2, 6, false).map(|d| d.bytes), Some(11));
        // A tile the encoder dropped never completes its frame: old open
        // frames are forgotten past `MAX_OPEN`.
        for id in 100..(100 + EncodedSizeTally::MAX_OPEN as u32 + 1) {
            tally.submitted(id, 2, 2, ContentClass::Still);
        }
        assert_eq!(tally.encoded(100, 2, 1, false), None);
        assert_eq!(tally.encoded(100, 2, 1, false), None, "forgotten");
        assert!(tally.open_count() <= EncodedSizeTally::MAX_OPEN);
        tally.reset();
        assert_eq!(tally.open_count(), 0);
    }

    /// Fix round 1: two captures skipped 8 ms apart at 120 fps, then the
    /// capture stops on a still screen. The deferred check scheduled by the
    /// first skip comes too early to call the screen still; it must check
    /// again, so the newest capture reaches the client within two frame
    /// intervals of it. Never the older one.
    #[test]
    fn skipped_newest_capture_is_resubmitted_after_capture_stops() {
        let interval = 1.0 / 120.0;
        let (a, b) = (SurfaceId(1), SurfaceId(2));
        let mut gate = AdmissionGate::new();
        let mut checks: Vec<f64> = Vec::new();
        fn schedule(checks: &mut Vec<f64>, t: f64) {
            checks.push(t);
            checks.sort_by(f64::total_cmp);
        }
        // C1 at 0: skipped, a check one interval later.
        let _ = gate.decided(SKIP, Some(a), ContentClass::Motion);
        schedule(&mut checks, interval);
        // C2 at 8 ms: skipped; its own check is later than the pending one,
        // so `scheduleCheckLocked` keeps only the earlier.
        let last_capture = 0.008;
        let _ = gate.decided(SKIP, Some(b), ContentClass::Motion);
        let mut resubmitted_at = None;
        let mut runs = 0;
        while !checks.is_empty() && runs < 10 {
            let t = checks.remove(0);
            runs += 1;
            let plan = AdmissionRetry::plan(
                t,
                Some(last_capture),
                interval,
                false,
                gate.retry_class(Some(b)).is_some(),
            );
            if plan.resubmit {
                resubmitted_at = Some(t);
                assert_eq!(gate.retry_class(Some(a)), None, "never the older capture");
                let _ = gate.decided(admit(4000), Some(b), ContentClass::Motion);
                break;
            }
            if let Some(at) = plan.recheck_at {
                schedule(&mut checks, at);
            }
        }
        assert!(resubmitted_at.is_some(), "the newest capture went");
        assert!(resubmitted_at.unwrap_or(f64::INFINITY) - last_capture <= 2.0 * interval + 1e-9);
        assert_eq!(gate.retry_class(Some(b)), None);
        // Nothing waits: no check.
        assert_eq!(
            AdmissionRetry::plan(1.0, Some(last_capture), interval, false, false),
            RetryPlan {
                resubmit: false,
                recheck_at: None
            }
        );
    }

    /// An owed keyframe survives skips: every check resubmits it (asked with
    /// `Keyframe`) until one is admitted, whatever the capture timing.
    #[test]
    fn keyframe_pending_survives_skips() {
        let interval = 1.0 / 120.0;
        let mut gate = AdmissionGate::new();
        let s = SurfaceId(1);
        let mut pending = true;
        for i in 0..5 {
            let now = f64::from(i) * interval;
            let plan = AdmissionRetry::plan(now, Some(now - 0.001), interval, pending, false);
            assert!(plan.resubmit, "check {i}: the owed keyframe is asked again");
            let asked = AdmissionGate::ask_class(ContentClass::Still, pending);
            assert_eq!(asked, ContentClass::Keyframe);
            let decision = if i < 4 { SKIP } else { admit(90_000) };
            if gate.decided(decision, Some(s), asked).is_some() {
                pending = false;
            }
        }
        assert!(!pending, "admitted at last");
        assert!(!AdmissionRetry::plan(1.0, Some(0.99), interval, pending, false).resubmit);
    }

    /// HEVC only sessions (no canvas): the class from the capture's changed
    /// rects. Nothing changed: still; a small area: typing; a large one or
    /// unknown: motion.
    #[test]
    fn hevc_only_class_from_changed_area() {
        let (w, h) = (2000, 1000);
        assert_eq!(
            HevcContentClass::classify(Some(&[][..]), w, h),
            ContentClass::Still
        );
        assert_eq!(
            HevcContentClass::classify(Some(&[Rect::new(10.0, 10.0, 40.0, 20.0)][..]), w, h),
            ContentClass::Typing
        );
        assert_eq!(
            HevcContentClass::classify(Some(&[Rect::new(0.0, 0.0, 1000.0, 500.0)][..]), w, h),
            ContentClass::Motion
        );
        assert_eq!(
            HevcContentClass::classify(None, w, h),
            ContentClass::Motion,
            "unknown: motion"
        );
    }

    /// `-predictiveAdmission NO` on the command line lands as the string
    /// "NO", not a Bool: it must still turn admission off.
    #[test]
    fn predictive_admission_setting_reads_command_line_strings() {
        let mut defaults: std::collections::HashMap<String, String> =
            std::collections::HashMap::new();
        let key = PredictiveAdmissionSetting::KEY;
        assert!(PredictiveAdmissionSetting::enabled(&defaults), "default on");
        defaults.insert(key.into(), "NO".into());
        assert!(!PredictiveAdmissionSetting::enabled(&defaults));
        defaults.insert(key.into(), "YES".into());
        assert!(PredictiveAdmissionSetting::enabled(&defaults));
        // A stored Bool reads back as "0" or "1" (NSNumber).
        defaults.insert(key.into(), "0".into());
        assert!(!PredictiveAdmissionSetting::enabled(&defaults));
        defaults.insert(key.into(), "1".into());
        assert!(PredictiveAdmissionSetting::enabled(&defaults));
    }

    /// `contentClassifier=act`: a video's 60 fps cap lowers the applied rate
    /// below the rung and admission's target, never the capture's rate.
    #[test]
    fn content_cap_lowers_the_applied_rate() {
        let mut rate = FrameRateArbiter::with_rung(120);
        assert_eq!(rate.set_content(Some(60)), Some(60));
        assert_eq!(rate.applied(), 60);
        assert_eq!(rate.capture_fps(), 120);
        assert_eq!(
            rate.set_admission(Some(90)),
            None,
            "admission at 90 stays under the cap: still 60"
        );
        assert_eq!(rate.set_admission(Some(30)), Some(30));
        assert_eq!(rate.set_content(None), None, "admission's 30 rules");
        assert_eq!(rate.set_admission(None), Some(120));
        assert_eq!(rate.set_content(Some(0)), None, "0 is no cap");
    }

    /// Not in the Swift suite: the tuning string parsing and the constant
    /// stream settings built on it.
    #[test]
    fn constant_stream_settings_parse_tuning_strings() {
        assert!(parse_bool("YES") && parse_bool("true") && parse_bool(" 1") && parse_bool("-007"));
        assert!(!parse_bool("NO") && !parse_bool("false") && !parse_bool("0") && !parse_bool(""));
        assert_eq!(parse_integer(" 42abc"), 42);
        assert_eq!(parse_integer("-12"), -12);
        assert_eq!(parse_integer("60.5"), 60);
        assert_eq!(parse_integer("YES"), 0);

        let off: &[(&str, &str)] = &[];
        assert!(!ConstantStreamSetting::enabled(off));
        assert_eq!(ConstantStreamSetting::max_bitrate_bps(off), 0);
        assert_eq!(ConstantStreamSetting::fec_floor(off), 0.0);
        assert_eq!(ConstantStreamSetting::bitrate_bps(off), 60_000_000);

        let on: &[(&str, &str)] = &[("constantStream", "YES"), ("constantBitrateMbps", "150")];
        assert!(
            !PredictiveAdmissionSetting::enabled(on),
            "the constant stream turns admission off"
        );
        assert_eq!(ConstantStreamSetting::max_bitrate_bps(on), 150_000_000);
        assert_eq!(ConstantStreamSetting::fec_floor(on), 0.20);

        let odd: &[(&str, &str)] = &[
            ("constantStream", "1"),
            ("constantBitrateMbps", "151"),
            ("constantFecFloorPercent", "80"),
        ];
        assert_eq!(
            ConstantStreamSetting::bitrate_bps(odd),
            60_000_000,
            "out of range: the default"
        );
        assert_eq!(ConstantStreamSetting::fec_floor(odd), 0.5);
        let zero: &[(&str, &str)] = &[("constantStream", "1"), ("constantFecFloorPercent", "0")];
        assert_eq!(
            ConstantStreamSetting::fec_floor(zero),
            0.0,
            "set to 0: no floor"
        );
    }
}
