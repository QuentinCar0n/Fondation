//! Frame rate governor (spec 5.7) and the encode rate stepper of sessions
//! without a canvas (plan V-2, E-I4). Ported from the Mac host's
//! `FrameRateGovernor.swift`; the small pure pieces of `GovernorDriver.swift`
//! it needs (`GovernorStep`, `GovernorBacklog.input`) come along.
//!
//! Pure: every time is an `f64` in seconds passed by the caller.

use std::fmt;

/// One 250 ms sample of the load inputs of spec section 5.7. All times in ms;
/// `late_permille` is the share of presents later than their target vsync, in
/// thousandths (50 = 5 %). `backlog_ms` is the pacer's send backlog while
/// `RateController` drives; while predictive admission drives it owns the
/// backlog and the input is 0 ([`governor_backlog_input`]).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct GovernorLoad {
    pub encode_p95_ms: f64,
    /// Host canvas engine time (`cell_diff_ms` plus planner), p95. Spec 5.7
    /// lists it as an input but gives no threshold of its own, so it is
    /// judged like the encode time: over at 0.85 x interval.
    pub planner_p95_ms: f64,
    pub backlog_ms: f64,
    pub compose_p95_ms: f64,
    pub late_permille: u32,
    /// The host window holds a step or an encoder rebuild (its keyframes):
    /// encode and planner p95 neither step down nor count as quiet.
    pub host_stale: bool,
    /// No `ClientLoad` whose window started after the last step yet: compose,
    /// decode and late presents neither step down nor count as quiet.
    pub client_stale: bool,
    /// The iPad's decode time p95 (`ClientLoad.decode_p95_us`), in ms. 0 when
    /// unknown or when the decode input is off ([`FrameRateGovernor::uses_decode`]).
    pub decode_p95_ms: f64,
    /// The iPad's deepest per tile decode queue over its window
    /// (`ClientTelemetry.decode_queue_max`); 0 when unknown.
    pub decode_queue_max: u32,
}

impl GovernorLoad {
    /// The five always present inputs; stale flags off, decode inputs 0.
    pub fn new(
        encode_p95_ms: f64,
        planner_p95_ms: f64,
        backlog_ms: f64,
        compose_p95_ms: f64,
        late_permille: u32,
    ) -> Self {
        Self {
            encode_p95_ms,
            planner_p95_ms,
            backlog_ms,
            compose_p95_ms,
            late_permille,
            ..Self::default()
        }
    }
}

/// The backlog input of the governor: the pacer's backlog while
/// `RateController` drives, 0 while predictive admission drives (it owns the
/// backlog then). Swift `GovernorBacklog.input`.
pub fn governor_backlog_input(backlog_ms: f64, admission_driving: bool) -> f64 {
    if admission_driving {
        0.0
    } else {
        backlog_ms
    }
}

/// The governor's knobs: sharp budget, HEVC scale and frame rate.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GovernorState {
    pub sharp_budget_ms: u32,
    pub hevc_scale: f32,
    pub fps: u32,
}

impl GovernorState {
    /// `b80_s1.0_f120`: scale with one decimal when it is whole, else as is
    /// (`s0.75`, `s0.5`). Same text as the [`fmt::Display`] impl.
    pub fn name(&self) -> String {
        self.to_string()
    }
}

impl fmt::Display for GovernorState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.hevc_scale == self.hevc_scale.round() {
            write!(
                f,
                "b{}_s{:.1}_f{}",
                self.sharp_budget_ms, self.hevc_scale, self.fps
            )
        } else {
            write!(
                f,
                "b{}_s{}_f{}",
                self.sharp_budget_ms, self.hevc_scale, self.fps
            )
        }
    }
}

/// One step of the governor: the knob and its new value.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum GovernorAction {
    SharpBudget(u32),
    HevcScale(f32),
    Fps(u32),
}

/// One governor action to apply, with the state after it and its log line
/// (`governor_step from=<state> to=<state> reason=<input>`).
#[derive(Debug, Clone, PartialEq)]
pub struct GovernorStep {
    pub action: GovernorAction,
    pub state: GovernorState,
    pub log: String,
}

/// Pure frame rate governor (spec 5.7). Time comes from the `t` parameter, no
/// clock inside; the caller must pass a monotonic `t` (an earlier `t` than the
/// last step blocks stepping until time catches up).
#[derive(Debug, Clone, PartialEq)]
pub struct FrameRateGovernor {
    /// A scale that is not on the ladder is snapped to the nearest ladder
    /// value when stepping.
    pub state: GovernorState,
    /// The session's frame rate snapped down to the ladder
    /// ([`Self::FPS_STEPS`]): the governor starts there and never steps above
    /// it. Below 60 the rate is kept as is and the fps steps are off.
    pub session_max_fps: u32,
    /// [`Self::DEFAULT_ENCODE_HOLD`] in the app; 0 in tests that pin the step
    /// order.
    pub encode_hold: f64,
    /// The decode inputs ([`GovernorLoad::decode_p95_ms`],
    /// [`GovernorLoad::decode_queue_max`]) count (plan T3.2). Off: they
    /// neither step down nor block quiet, as before.
    pub uses_decode: bool,
    fps_ceiling: u32,
    min_scale: f32,
    max_sharp_budget_ms: u32,
    scale_available: bool,
    last_reason: &'static str,
    last_log: String,
    last_step_at: Option<f64>,
    last_scale_at: Option<f64>,
    backlog_since: Option<f64>,
    encode_since: Option<f64>,
    planner_since: Option<f64>,
    decode_since: Option<f64>,
    quiet_since: Option<f64>,
}

impl Default for FrameRateGovernor {
    fn default() -> Self {
        Self::new(80, 120, Self::DEFAULT_ENCODE_HOLD)
    }
}

impl FrameRateGovernor {
    pub const DEGRADED_SHARP_BUDGET_MS: u32 = 40;
    pub const SCALES: [f32; 3] = [1.0, 0.75, 0.5];
    /// No 90: ScreenCaptureKit on a 120 Hz display delivers 90 fps as an
    /// uneven 120/60 cadence (plan E-I3), so the step goes straight to 60.
    pub const FPS_STEPS: [u32; 2] = [120, 60];
    pub const STEP_SPACING: f64 = 0.5;
    pub const SCALE_SPACING: f64 = 5.0;
    pub const BACKLOG_HOLD: f64 = 0.5;
    /// Canvas engine runs are off the capture path (a slow run coalesces the
    /// captures behind it), so one slow window is not a load: the planner p95
    /// steps down only once over for this long. Measured on the iPad: a
    /// settle after a scroll put single 250 ms windows over 7 ms at a 2 ms
    /// median, and the governor fell from 120 to 60 fps for it.
    pub const PLANNER_HOLD: f64 = 1.0;
    /// Encode p95 steps down only once over for this long: a lone keyframe or
    /// burst spikes the p95 while the median stays far under the interval
    /// (2.9 ms at 120 fps measured), and each scale step rebuilds the encoders.
    pub const DEFAULT_ENCODE_HOLD: f64 = 1.0;
    pub const QUIET_HOLD: f64 = 3.0;
    pub const QUIET_FACTOR: f64 = 0.6;
    pub const ENCODE_FACTOR: f64 = 0.85;
    pub const PLANNER_FACTOR: f64 = 0.85;
    pub const BACKLOG_FACTOR: f64 = 2.0;
    pub const COMPOSE_FACTOR: f64 = 0.7;
    /// Decode p95 over this share of the frame interval steps down (plan
    /// T3.2: the same factor as compose), held [`Self::DECODE_HOLD`].
    pub const DECODE_FACTOR: f64 = 0.7;
    /// A decode queue this deep (frames waiting per tile) steps down too.
    pub const DECODE_QUEUE_LIMIT: u32 = 2;
    pub const DECODE_HOLD: f64 = 1.0;
    pub const LATE_PERMILLE_LIMIT: f64 = 50.0;

    /// The ladder's bottom scale.
    const BOTTOM_SCALE: f32 = Self::SCALES[Self::SCALES.len() - 1];

    /// A governor at `sharp_budget_ms` (also its maximum), scale 1 and the
    /// session's rate `fps` on the ladder. Swift defaults: 80, 120,
    /// [`Self::DEFAULT_ENCODE_HOLD`] (see [`Default`]).
    pub fn new(sharp_budget_ms: u32, fps: u32, encode_hold: f64) -> Self {
        let session_max_fps = Self::ladder_fps(fps);
        Self {
            state: GovernorState {
                sharp_budget_ms,
                hevc_scale: 1.0,
                fps: session_max_fps,
            },
            session_max_fps,
            encode_hold,
            uses_decode: false,
            fps_ceiling: u32::MAX,
            min_scale: Self::BOTTOM_SCALE,
            max_sharp_budget_ms: sharp_budget_ms,
            scale_available: true,
            last_reason: "",
            last_log: String::new(),
            last_step_at: None,
            last_scale_at: None,
            backlog_since: None,
            encode_since: None,
            planner_since: None,
            decode_since: None,
            quiet_since: None,
        }
    }

    /// A session rate on the ladder: snapped down (100 gives 60, 144 and above
    /// give 120); below 60 it is kept as is (no fps step).
    pub fn ladder_fps(fps: u32) -> u32 {
        Self::FPS_STEPS
            .iter()
            .copied()
            .find(|&s| s <= fps)
            .unwrap_or(fps.max(1))
    }

    /// The mode controller's frame rate ceiling ([`Self::set_ceilings`]);
    /// `u32::MAX`: none.
    pub fn fps_ceiling(&self) -> u32 {
        self.fps_ceiling
    }

    /// The mode controller's lowest HEVC scale ([`Self::set_ceilings`]): scale
    /// steps never go below it. The ladder's bottom by default.
    pub fn min_scale(&self) -> f32 {
        self.min_scale
    }

    /// The highest rate the governor runs at: the session's rate under the
    /// mode controller's ceiling, on the ladder.
    pub fn max_fps(&self) -> u32 {
        Self::ladder_fps(self.session_max_fps.min(self.fps_ceiling))
    }

    /// The host setting's sharp budget (or the mode controller's): initial and
    /// maximum value.
    pub fn max_sharp_budget_ms(&self) -> u32 {
        self.max_sharp_budget_ms
    }

    /// False once the encoders cannot scale this session
    /// (`governor_scale_unavailable`): the ladder is 1.0 only.
    pub fn scale_available(&self) -> bool {
        self.scale_available
    }

    /// Input that triggered the last returned action (`encode_p95`,
    /// `planner_p95`, `backlog`, `decode_p95`, `compose_p95`,
    /// `late_presents`, `admission` for a [`Self::request_scale_step`],
    /// `ceiling`, or `quiet` for a step up). Valid only right after a call
    /// that returned a step; it is not cleared by a `None` return.
    pub fn last_reason(&self) -> &'static str {
        self.last_reason
    }

    /// `governor_step from=<state> to=<state> reason=<input>` for the last
    /// action (same validity as [`Self::last_reason`]).
    pub fn last_log(&self) -> &str {
        &self.last_log
    }

    /// The host setting changed mid-session: the new maximum. A budget at the
    /// old maximum follows it; a degraded one stays degraded (at most the new
    /// value). Scale, rate and every step timer are kept.
    pub fn set_maximum_sharp_budget(&mut self, ms: u32) {
        self.state.sharp_budget_ms = if self.state.sharp_budget_ms >= self.max_sharp_budget_ms {
            ms
        } else {
            self.state.sharp_budget_ms.min(ms)
        };
        self.max_sharp_budget_ms = ms;
    }

    /// The mode controller's ceilings (plan T3.2): the highest frame rate, the
    /// lowest HEVC scale and the highest sharp budget. Steps never leave them.
    /// A ceiling the state is past now steps there at once (frame rate down,
    /// scale up to the floor, budget down), ignoring the spacing and the 5 s
    /// scale rule, named `ceiling`; a raised one lets the quiet rule climb.
    /// Returns the steps taken, in order (fps, scale, budget).
    pub fn set_ceilings(
        &mut self,
        max_fps: u32,
        min_scale: f32,
        max_sharp_budget_ms: u32,
        t: f64,
    ) -> Vec<GovernorStep> {
        self.fps_ceiling = max_fps.max(1);
        self.min_scale = min_scale.clamp(Self::BOTTOM_SCALE, 1.0);
        self.max_sharp_budget_ms = max_sharp_budget_ms;
        let mut steps = Vec::new();
        let ceiling = self.max_fps();
        if self.state.fps > ceiling {
            let action = self.apply(GovernorAction::Fps(ceiling), "ceiling", t);
            steps.push(self.step_record(action));
        }
        if self.scale_available && self.state.hevc_scale < self.min_scale - 1e-6 {
            let floor = Self::SCALES
                .iter()
                .copied()
                .filter(|&s| s >= self.min_scale - 1e-6)
                .reduce(f32::min)
                .unwrap_or(1.0);
            let action = self.apply(GovernorAction::HevcScale(floor), "ceiling", t);
            steps.push(self.step_record(action));
        }
        if self.state.sharp_budget_ms > max_sharp_budget_ms {
            let action = self.apply(
                GovernorAction::SharpBudget(max_sharp_budget_ms),
                "ceiling",
                t,
            );
            steps.push(self.step_record(action));
        }
        if !steps.is_empty() {
            self.quiet_since = None;
        }
        steps
    }

    /// The encoders cannot scale (no builder, failed build): scale 1 from now
    /// on and no scale step. True when the state changed (announce it).
    pub fn disable_scale(&mut self) -> bool {
        self.scale_available = false;
        if self.state.hevc_scale == 1.0 {
            return false;
        }
        self.state.hevc_scale = 1.0;
        true
    }

    /// [`Self::observe`], with the state and log line taken right after it
    /// (the only time [`Self::last_log`] is valid). Swift
    /// `FrameRateGovernor.step(load:at:)` from `GovernorDriver.swift`.
    pub fn step(&mut self, load: &GovernorLoad, t: f64) -> Option<GovernorStep> {
        let action = self.observe(load, t)?;
        Some(self.step_record(action))
    }

    /// One load window: the step it calls for, if any.
    pub fn observe(&mut self, load: &GovernorLoad, t: f64) -> Option<GovernorAction> {
        let interval = 1000.0 / f64::from(self.state.fps);
        let backlog_threshold = Self::BACKLOG_FACTOR * interval;
        if load.backlog_ms > backlog_threshold {
            self.backlog_since.get_or_insert(t);
        } else {
            self.backlog_since = None;
        }
        let backlog_over = self
            .backlog_since
            .is_some_and(|s| t - s >= Self::BACKLOG_HOLD - 1e-9);
        if !load.host_stale && load.planner_p95_ms > Self::PLANNER_FACTOR * interval {
            self.planner_since.get_or_insert(t);
        } else {
            self.planner_since = None;
        }
        let planner_over = self
            .planner_since
            .is_some_and(|s| t - s >= Self::PLANNER_HOLD - 1e-9);
        if !load.host_stale && load.encode_p95_ms > Self::ENCODE_FACTOR * interval {
            self.encode_since.get_or_insert(t);
        } else {
            self.encode_since = None;
        }
        let encode_over = self
            .encode_since
            .is_some_and(|s| t - s >= self.encode_hold - 1e-9);
        if self.uses_decode && !load.client_stale && Self::decode_hot(load, interval) {
            self.decode_since.get_or_insert(t);
        } else {
            self.decode_since = None;
        }
        let decode_over = self
            .decode_since
            .is_some_and(|s| t - s >= Self::DECODE_HOLD - 1e-9);

        let reason = if encode_over {
            Some("encode_p95")
        } else if planner_over {
            Some("planner_p95")
        } else if backlog_over {
            Some("backlog")
        } else if decode_over {
            Some("decode_p95")
        } else if !load.client_stale && load.compose_p95_ms > Self::COMPOSE_FACTOR * interval {
            Some("compose_p95")
        } else if !load.client_stale && f64::from(load.late_permille) > Self::LATE_PERMILLE_LIMIT {
            Some("late_presents")
        } else {
            None
        };

        let quiet = !load.host_stale
            && !load.client_stale
            && Self::is_quiet(load, interval)
            && (!self.uses_decode || Self::decode_quiet(load, interval));

        if let Some(reason) = reason {
            self.quiet_since = None;
            return self.step_down(reason, t);
        }
        // Over but not for its hold yet: neither a step nor quiet.
        if self.planner_since.is_some()
            || self.encode_since.is_some()
            || self.decode_since.is_some()
        {
            self.quiet_since = None;
            return None;
        }
        if !quiet {
            self.quiet_since = None;
            return None;
        }
        let since = *self.quiet_since.get_or_insert(t);
        if t - since < Self::QUIET_HOLD - 1e-9 {
            return None;
        }
        self.step_up(load, t)
    }

    /// Every input below 0.6 of its threshold at the given frame interval.
    pub fn is_quiet(load: &GovernorLoad, interval: f64) -> bool {
        load.encode_p95_ms < Self::QUIET_FACTOR * Self::ENCODE_FACTOR * interval
            // Not over is enough for the planner: its p95 follows the screen
            // content (settles, bursts), not the frame rate, so 0.6 of the
            // threshold kept a 2 ms median engine from ever stepping up.
            && load.planner_p95_ms <= Self::PLANNER_FACTOR * interval
            && load.backlog_ms < Self::QUIET_FACTOR * Self::BACKLOG_FACTOR * interval
            && load.compose_p95_ms < Self::QUIET_FACTOR * Self::COMPOSE_FACTOR * interval
            && f64::from(load.late_permille) < Self::QUIET_FACTOR * Self::LATE_PERMILLE_LIMIT
    }

    /// Decode p95 over [`Self::DECODE_FACTOR`] of the interval, or a decode
    /// queue of [`Self::DECODE_QUEUE_LIMIT`] or more.
    pub fn decode_hot(load: &GovernorLoad, interval: f64) -> bool {
        load.decode_p95_ms > Self::DECODE_FACTOR * interval
            || load.decode_queue_max >= Self::DECODE_QUEUE_LIMIT
    }

    /// Decode p95 under 0.6 of its threshold and no decode queue to speak of.
    pub fn decode_quiet(load: &GovernorLoad, interval: f64) -> bool {
        load.decode_p95_ms < Self::QUIET_FACTOR * Self::DECODE_FACTOR * interval
            && load.decode_queue_max < Self::DECODE_QUEUE_LIMIT
    }

    /// Predictive admission cut the motion floor for 500 ms (spec 5.4): one
    /// scale step down (1.0, 0.75, 0.5) instead of an fps step, named
    /// `admission`. `None` at the bottom of the ladder, when the encoders
    /// cannot scale, or within the step spacing or the 5 s scale rule; never a
    /// frame rate or sharp budget step.
    pub fn request_scale_step(&mut self, t: f64) -> Option<GovernorAction> {
        if !self.spacing_ok(t) || !self.scale_ok(t) || !self.scale_available {
            return None;
        }
        let next = self.next_scale_down()?;
        self.quiet_since = None;
        Some(self.apply(GovernorAction::HevcScale(next), "admission", t))
    }

    /// The scale step below the current one, `None` at the floor
    /// ([`Self::min_scale`]) or the ladder's bottom.
    fn next_scale_down(&self) -> Option<f32> {
        let i = self.scale_index();
        let next = *Self::SCALES.get(i + 1)?;
        (next >= self.min_scale - 1e-6).then_some(next)
    }

    /// Index of the ladder value nearest to the current scale (the first one
    /// on a tie).
    fn scale_index(&self) -> usize {
        let scale = self.state.hevc_scale;
        let mut best = 0;
        for i in 1..Self::SCALES.len() {
            if (Self::SCALES[i] - scale).abs() < (Self::SCALES[best] - scale).abs() {
                best = i;
            }
        }
        best
    }

    fn spacing_ok(&self, t: f64) -> bool {
        self.last_step_at
            .is_none_or(|s| t - s >= Self::STEP_SPACING - 1e-9)
    }

    fn scale_ok(&self, t: f64) -> bool {
        self.last_scale_at
            .is_none_or(|s| t - s >= Self::SCALE_SPACING - 1e-9)
    }

    /// Strict order: when the next step is a scale change blocked by the 5 s
    /// rule, wait (spec 5.7 does not allow skipping ahead to the fps step).
    fn step_down(&mut self, reason: &'static str, t: f64) -> Option<GovernorAction> {
        if !self.spacing_ok(t) {
            return None;
        }
        let next_scale = if reason != "planner_p95" && self.scale_available {
            self.next_scale_down()
        } else {
            None
        };
        let action = if self.state.sharp_budget_ms > Self::DEGRADED_SHARP_BUDGET_MS {
            GovernorAction::SharpBudget(Self::DEGRADED_SHARP_BUDGET_MS)
        } else if let Some(next) = next_scale {
            // The HEVC scale does not change the planner's work (cell diff,
            // plan, lossless encode): a planner step goes to the frame rate.
            if !self.scale_ok(t) {
                return None;
            }
            GovernorAction::HevcScale(next)
        } else if let Some(&lower) = Self::FPS_STEPS
            .iter()
            .position(|&s| s == self.state.fps)
            .and_then(|i| Self::FPS_STEPS.get(i + 1))
        {
            GovernorAction::Fps(lower)
        } else {
            return None;
        };
        Some(self.apply(action, reason, t))
    }

    /// Reverse order: fps first (up to [`Self::max_fps`]), then scale (5 s
    /// rule applies), then sharp budget up to its maximum.
    fn step_up(&mut self, load: &GovernorLoad, t: f64) -> Option<GovernorAction> {
        if !self.spacing_ok(t) {
            return None;
        }
        let fps_index = Self::FPS_STEPS.iter().position(|&s| s == self.state.fps);
        let scale_index = self.scale_index();
        let action = match fps_index {
            Some(i) if self.state.fps < self.max_fps() && i > 0 => {
                // Judge quiet against the tighter interval of the target fps,
                // so the step does not re-trigger.
                let target = 1000.0 / f64::from(Self::FPS_STEPS[i - 1]);
                if !Self::is_quiet(load, target)
                    || (self.uses_decode && !Self::decode_quiet(load, target))
                {
                    return None;
                }
                GovernorAction::Fps(Self::FPS_STEPS[i - 1])
            }
            _ if self.scale_available && scale_index > 0 => {
                if !self.scale_ok(t) {
                    return None;
                }
                // Anti-oscillation: encode time follows the pixel count, so
                // the load predicted at the target scale must be quiet too,
                // else the step up would be undone as soon as it lands.
                // Planner time (cell diff, plan) does not depend on the HEVC
                // scale.
                let ratio = f64::from(Self::SCALES[scale_index - 1] / Self::SCALES[scale_index]);
                let interval = 1000.0 / f64::from(self.state.fps);
                if load.encode_p95_ms * ratio * ratio
                    >= Self::QUIET_FACTOR * Self::ENCODE_FACTOR * interval
                {
                    return None;
                }
                GovernorAction::HevcScale(Self::SCALES[scale_index - 1])
            }
            _ if self.state.sharp_budget_ms < self.max_sharp_budget_ms => {
                GovernorAction::SharpBudget(self.max_sharp_budget_ms)
            }
            _ => return None,
        };
        self.quiet_since = Some(t);
        Some(self.apply(action, "quiet", t))
    }

    fn apply(&mut self, action: GovernorAction, reason: &'static str, t: f64) -> GovernorAction {
        let from = self.state;
        match action {
            GovernorAction::SharpBudget(v) => self.state.sharp_budget_ms = v,
            GovernorAction::HevcScale(v) => {
                self.state.hevc_scale = v;
                self.last_scale_at = Some(t);
            }
            GovernorAction::Fps(v) => {
                self.state.fps = v;
                self.backlog_since = None;
            }
        }
        self.last_step_at = Some(t);
        self.last_reason = reason;
        self.last_log = format!(
            "governor_step from={from} to={} reason={reason}",
            self.state
        );
        action
    }

    fn step_record(&self, action: GovernorAction) -> GovernorStep {
        GovernorStep {
            action,
            state: self.state,
            log: self.last_log.clone(),
        }
    }
}

/// The encode time watch of a session without a canvas (no governor, plan
/// V-2, E-I4): when the encode p95 stays over
/// [`FrameRateGovernor::ENCODE_FACTOR`] of the frame period for
/// [`FrameRateGovernor::DEFAULT_ENCODE_HOLD`], the capture and the stream step
/// down to the next rung of [`FrameRateGovernor::FPS_STEPS`] (120 to 60); back
/// up after [`FrameRateGovernor::QUIET_HOLD`] with the encode p95 quiet at the
/// faster rate. Fed the same 250 ms windows as the governor
/// (`GovernorSamples`); a stale window (step, encoder rebuild) neither steps
/// nor counts as quiet. Pure: time comes from `t`.
#[derive(Debug, Clone, PartialEq)]
pub struct EncodeRateStepper {
    /// The session's rate on the ladder: never stepped above.
    pub max_fps: u32,
    pub encode_hold: f64,
    fps: u32,
    over_since: Option<f64>,
    quiet_since: Option<f64>,
    last_step_at: Option<f64>,
}

impl EncodeRateStepper {
    /// A stepper at the session's rate `fps` on the ladder. Swift default
    /// hold: [`FrameRateGovernor::DEFAULT_ENCODE_HOLD`].
    pub fn new(fps: u32, encode_hold: f64) -> Self {
        let max_fps = FrameRateGovernor::ladder_fps(fps);
        Self {
            max_fps,
            encode_hold,
            fps: max_fps,
            over_since: None,
            quiet_since: None,
            last_step_at: None,
        }
    }

    /// The current rate.
    pub fn fps(&self) -> u32 {
        self.fps
    }

    /// One window: the new rate when it steps, else `None`.
    pub fn observe(&mut self, encode_p95_ms: f64, stale: bool, t: f64) -> Option<u32> {
        if stale {
            self.over_since = None;
            self.quiet_since = None;
            return None;
        }
        let steps = &FrameRateGovernor::FPS_STEPS;
        let index = steps.iter().position(|&s| s == self.fps);
        let interval = 1000.0 / f64::from(self.fps);
        if encode_p95_ms > FrameRateGovernor::ENCODE_FACTOR * interval {
            self.quiet_since = None;
            let since = *self.over_since.get_or_insert(t);
            if t - since < self.encode_hold - 1e-9 || !self.spacing_ok(t) {
                return None;
            }
            let lower = *steps.get(index? + 1)?;
            return Some(self.step(lower, t));
        }
        self.over_since = None;
        let i = match index {
            Some(i) if self.fps < self.max_fps && i > 0 => i,
            _ => {
                self.quiet_since = None;
                return None;
            }
        };
        let target = steps[i - 1];
        let quiet = encode_p95_ms
            < FrameRateGovernor::QUIET_FACTOR * FrameRateGovernor::ENCODE_FACTOR * 1000.0
                / f64::from(target);
        if !quiet {
            self.quiet_since = None;
            return None;
        }
        let since = *self.quiet_since.get_or_insert(t);
        if t - since < FrameRateGovernor::QUIET_HOLD - 1e-9 || !self.spacing_ok(t) {
            return None;
        }
        Some(self.step(target, t))
    }

    fn spacing_ok(&self, t: f64) -> bool {
        self.last_step_at
            .is_none_or(|s| t - s >= FrameRateGovernor::STEP_SPACING - 1e-9)
    }

    fn step(&mut self, value: u32, t: f64) -> u32 {
        self.fps = value;
        self.last_step_at = Some(t);
        self.over_since = None;
        self.quiet_since = None;
        value
    }
}

#[cfg(test)]
mod tests {
    use super::GovernorAction::{Fps, HevcScale, SharpBudget};
    use super::*;

    const QUIET: GovernorLoad = GovernorLoad {
        encode_p95_ms: 1.0,
        planner_p95_ms: 1.0,
        backlog_ms: 0.0,
        compose_p95_ms: 1.0,
        late_permille: 0,
        host_stale: false,
        client_stale: false,
        decode_p95_ms: 0.0,
        decode_queue_max: 0,
    };
    const ENCODE_HOT: GovernorLoad = GovernorLoad {
        encode_p95_ms: 30.0,
        ..QUIET
    };

    fn gov() -> FrameRateGovernor {
        FrameRateGovernor::new(80, 120, 0.0)
    }

    /// Observe every 250 ms from `from` for `seconds`, returning (time, action) pairs.
    fn run(
        g: &mut FrameRateGovernor,
        load: GovernorLoad,
        from: f64,
        seconds: f64,
    ) -> Vec<(f64, GovernorAction)> {
        let mut out = Vec::new();
        let mut t = from;
        while t <= from + seconds + 1e-9 {
            if let Some(a) = g.observe(&load, t) {
                out.push((t, a));
            }
            t += 0.25;
        }
        out
    }

    fn actions(steps: Vec<(f64, GovernorAction)>) -> Vec<GovernorAction> {
        steps.into_iter().map(|(_, a)| a).collect()
    }

    fn load(encode: f64, backlog: f64, late: u32) -> GovernorLoad {
        GovernorLoad::new(encode, 1.0, backlog, 1.0, late)
    }

    #[test]
    fn steps_down_in_order() {
        let mut g = gov();
        assert_eq!(g.state.name(), "b80_s1.0_f120");
        let a = actions(run(&mut g, ENCODE_HOT, 0.0, 30.0));
        assert_eq!(
            a,
            vec![SharpBudget(40), HevcScale(0.75), HevcScale(0.5), Fps(60)]
        );
        assert_eq!(g.state.name(), "b40_s0.5_f60");
    }

    #[test]
    fn one_step_per_500ms() {
        let mut g = gov();
        assert_eq!(g.observe(&ENCODE_HOT, 0.0), Some(SharpBudget(40)));
        assert_eq!(g.observe(&ENCODE_HOT, 0.25), None);
        assert_eq!(g.observe(&ENCODE_HOT, 0.5), Some(HevcScale(0.75)));
        assert_eq!(g.observe(&ENCODE_HOT, 0.75), None);
    }

    #[test]
    fn scale_change_at_most_every_five_seconds() {
        let mut g = gov();
        let steps = run(&mut g, ENCODE_HOT, 0.0, 30.0);
        let scale_times: Vec<f64> = steps
            .iter()
            .filter(|(_, a)| matches!(a, HevcScale(_)))
            .map(|(t, _)| *t)
            .collect();
        assert_eq!(scale_times.len(), 2);
        assert!(scale_times[1] - scale_times[0] >= 5.0 - 1e-9);
        // While the second scale step waits, fps does not skip ahead.
        assert_eq!(g.state.fps, 60);
        let mut h = gov();
        let _ = h.observe(&ENCODE_HOT, 0.0);
        let _ = h.observe(&ENCODE_HOT, 0.5);
        for i in 2..=16 {
            assert_eq!(h.observe(&ENCODE_HOT, f64::from(i) * 0.25 + 0.25), None);
        }
        assert_eq!(h.state.fps, 120);
    }

    #[test]
    fn backlog_needs_five_hundred_ms() {
        let mut g = gov();
        // interval 8.33 ms at 120 fps: backlog threshold 16.67 ms.
        let big = GovernorLoad::new(1.0, 1.0, 30.0, 1.0, 0);
        assert_eq!(g.observe(&big, 0.0), None);
        assert_eq!(g.observe(&big, 0.25), None);
        assert_eq!(g.observe(&big, 0.5), Some(SharpBudget(40)));
        assert_eq!(g.last_reason(), "backlog");
        // A dip resets the timer.
        let mut h = gov();
        assert_eq!(h.observe(&big, 0.0), None);
        assert_eq!(h.observe(&big, 0.25), None);
        assert_eq!(h.observe(&QUIET, 0.5), None);
        assert_eq!(h.observe(&big, 0.75), None);
        assert_eq!(h.observe(&big, 1.0), None);
        assert_eq!(h.observe(&big, 1.25), Some(SharpBudget(40)));
    }

    #[test]
    fn steps_up_after_three_quiet_seconds() {
        let mut g = gov();
        let _ = run(&mut g, ENCODE_HOT, 0.0, 30.0);
        assert_eq!(g.state.name(), "b40_s0.5_f60");
        let ups = run(&mut g, QUIET, 100.0, 40.0);
        assert_eq!(
            ups.iter().map(|(_, a)| *a).collect::<Vec<_>>(),
            vec![Fps(120), HevcScale(0.75), HevcScale(1.0), SharpBudget(80)]
        );
        assert!((ups[0].0 - 103.0).abs() <= 1e-6);
        for i in 1..ups.len() {
            assert!(ups[i].0 - ups[i - 1].0 >= 3.0 - 1e-9);
        }
        assert_eq!(g.state.name(), "b80_s1.0_f120");
        // Not quiet enough (above 0.6 of the threshold) never steps up.
        let mut h = gov();
        let _ = h.observe(&ENCODE_HOT, 0.0);
        let warm = GovernorLoad::new(5.0, 1.0, 0.0, 1.0, 0);
        assert!(run(&mut h, warm, 1.0, 20.0).is_empty());
    }

    #[test]
    fn never_above_initial_sharp_budget() {
        let mut g = FrameRateGovernor::new(60, 120, 0.0);
        let _ = g.observe(&ENCODE_HOT, 0.0);
        assert_eq!(g.state.sharp_budget_ms, 40);
        let ups = actions(run(&mut g, QUIET, 10.0, 20.0));
        assert_eq!(ups, vec![SharpBudget(60)]);
    }

    #[test]
    fn never_below_sixty() {
        let mut g = gov();
        let _ = run(&mut g, ENCODE_HOT, 0.0, 120.0);
        assert_eq!(g.state.fps, 60);
        assert_eq!(g.state.hevc_scale, 0.5);
        assert_eq!(g.state.sharp_budget_ms, 40);
        assert_eq!(g.observe(&ENCODE_HOT, 200.0), None);
    }

    #[test]
    fn planner_steps_down_only_when_over_for_a_hold() {
        let hot = GovernorLoad::new(1.0, 9.0, 0.0, 1.0, 0);
        let mut g = gov();
        // One over window, then quiet: no step, and the hold starts over.
        assert_eq!(g.observe(&hot, 0.0), None);
        assert_eq!(g.observe(&QUIET, 0.25), None);
        assert_eq!(g.observe(&hot, 0.5), None);
        assert_eq!(g.observe(&hot, 1.25), None);
        // Over for 1 s: the step, named planner_p95.
        assert_eq!(g.observe(&hot, 1.5), Some(SharpBudget(40)));
        assert_eq!(g.last_reason(), "planner_p95");
    }

    #[test]
    fn planner_step_skips_the_scale() {
        let hot = GovernorLoad::new(1.0, 9.0, 0.0, 1.0, 0);
        let mut g = gov();
        g.state.sharp_budget_ms = 40;
        assert_eq!(g.observe(&hot, 0.0), None);
        assert_eq!(g.observe(&hot, 1.0), Some(Fps(60)));
        assert_eq!(g.state.hevc_scale, 1.0);
    }

    #[test]
    fn planner_under_threshold_counts_as_quiet() {
        // 5.5 ms p95 at 120 fps: under 0.85 x 8.33, over 0.6 of that.
        let busy = GovernorLoad::new(1.0, 5.5, 0.0, 1.0, 0);
        let mut g = gov();
        g.state.sharp_budget_ms = 40;
        g.state.fps = 60;
        assert_eq!(
            run(&mut g, busy, 0.0, 4.0).first().map(|s| s.1),
            Some(Fps(120))
        );
    }

    #[test]
    fn every_step_names_its_reason() {
        fn first_reason(load: GovernorLoad) -> &'static str {
            let mut g = gov();
            assert!(g.observe(&load, 0.0).is_some());
            assert!(g
                .last_log()
                .contains(&format!("reason={}", g.last_reason())));
            g.last_reason()
        }
        assert_eq!(first_reason(ENCODE_HOT), "encode_p95");
        assert_eq!(
            first_reason(GovernorLoad::new(1.0, 1.0, 0.0, 6.0, 0)),
            "compose_p95"
        );
        assert_eq!(
            first_reason(GovernorLoad::new(1.0, 1.0, 0.0, 1.0, 60)),
            "late_presents"
        );
        let mut g = gov();
        let _ = g.observe(&ENCODE_HOT, 0.0);
        assert_eq!(
            g.last_log(),
            "governor_step from=b80_s1.0_f120 to=b40_s1.0_f120 reason=encode_p95"
        );
        let _ = run(&mut g, QUIET, 10.0, 4.0);
        assert_eq!(g.last_reason(), "quiet");
        assert!(g.last_log().ends_with("reason=quiet"));
    }

    #[test]
    fn fps_up_judged_against_target_interval() {
        let mut g = gov();
        g.state.sharp_budget_ms = 40;
        g.state.fps = 60;
        // 0.6 x 0.85 x 16.67 = 8.5 (quiet at 60), 0.6 x 0.85 x 8.33 = 4.25 (quiet at 120): 5 is in between.
        assert!(run(&mut g, load(5.0, 0.0, 0), 0.0, 20.0).is_empty());
        assert_eq!(g.state.fps, 60);
        assert_eq!(
            run(&mut g, load(4.0, 0.0, 0), 20.0, 4.0)
                .first()
                .map(|s| s.1),
            Some(Fps(120))
        );
    }

    #[test]
    fn off_ladder_scale_snaps_to_nearest() {
        let mut g = gov();
        g.state.sharp_budget_ms = 40;
        g.state.hevc_scale = 0.8;
        assert_eq!(g.observe(&ENCODE_HOT, 0.0), Some(HevcScale(0.5)));
        let mut h = gov();
        h.state.hevc_scale = 0.6; // nearest 0.5
        h.state.fps = 120;
        assert_eq!(h.observe(&QUIET, 0.0), None);
        assert_eq!(h.observe(&QUIET, 3.0), Some(HevcScale(0.75)));
    }

    #[test]
    fn backlog_streak_resets_on_fps_change() {
        let mut g = gov();
        g.state.sharp_budget_ms = 40;
        g.state.hevc_scale = 0.5;
        // Streak starts at 0 together with an encode step to 60 fps; the 40 ms backlog is over at both rates.
        assert_eq!(g.observe(&load(30.0, 40.0, 0), 0.0), Some(Fps(60)));
        // A budget step left to take (60 is the bottom of the ladder).
        g.state.sharp_budget_ms = 80;
        assert_eq!(g.observe(&load(1.0, 40.0, 0), 0.25), None);
        assert_eq!(
            g.observe(&load(1.0, 40.0, 0), 0.5),
            None,
            "the streak started over with the fps step"
        );
        assert_eq!(g.observe(&load(1.0, 40.0, 0), 0.75), Some(SharpBudget(40)));
        assert_eq!(g.last_reason(), "backlog");
    }

    #[test]
    fn warm_sample_interrupts_quiet_run() {
        let mut g = gov();
        let _ = g.observe(&ENCODE_HOT, 0.0);
        assert!(run(&mut g, QUIET, 10.0, 2.75).is_empty());
        assert_eq!(g.observe(&load(5.0, 0.0, 0), 13.0), None);
        assert!(run(&mut g, QUIET, 13.25, 2.75).is_empty());
        assert_eq!(g.observe(&QUIET, 16.25), Some(SharpBudget(80)));
    }

    #[test]
    fn five_second_rule_across_directions() {
        let mut g = gov();
        assert_eq!(g.observe(&ENCODE_HOT, 0.0), Some(SharpBudget(40)));
        assert_eq!(g.observe(&ENCODE_HOT, 0.5), Some(HevcScale(0.75)));
        // Scale down then up: quiet for 3 s is not enough, the scale change waits for 5.5.
        assert!(run(&mut g, QUIET, 1.0, 4.25).is_empty());
        assert_eq!(g.observe(&QUIET, 5.5), Some(HevcScale(1.0)));
        // Scale up then down: the next scale step waits until 10.5.
        assert_eq!(g.observe(&ENCODE_HOT, 6.0), None);
        assert!(run(&mut g, ENCODE_HOT, 6.25, 4.0).is_empty());
        assert_eq!(g.observe(&ENCODE_HOT, 10.5), Some(HevcScale(0.75)));
    }

    #[test]
    fn boundaries_and_thresholds_follow_interval() {
        let mut g = gov();
        assert_eq!(g.observe(&load(1.0, 0.0, 50), 0.0), None);
        assert_eq!(g.observe(&load(1.0, 0.0, 51), 0.25), Some(SharpBudget(40)));
        let mut h = gov();
        let threshold = 0.85 * (1000.0 / 120.0);
        assert_eq!(h.observe(&load(threshold, 0.0, 0), 0.0), None);
        assert_eq!(
            h.observe(&load(threshold + 0.001, 0.0, 0), 0.25),
            Some(SharpBudget(40))
        );
        // 9 ms is over at 120 fps (7.08) but not at 60 fps (14.17).
        let mut a = gov();
        assert_eq!(a.observe(&load(9.0, 0.0, 0), 0.0), Some(SharpBudget(40)));
        let mut b = gov();
        b.state.fps = 60;
        assert_eq!(b.observe(&load(9.0, 0.0, 0), 0.0), None);
        // After a real fps step the threshold follows.
        let mut c = gov();
        c.state.sharp_budget_ms = 40;
        c.state.hevc_scale = 0.5;
        assert_eq!(c.observe(&load(9.0, 0.0, 0), 0.0), Some(Fps(60)));
        assert_eq!(c.observe(&load(9.0, 0.0, 0), 0.5), None);
    }

    /// The governor starts at the session's rate snapped down to the ladder
    /// and never steps above it; below 60 the fps steps are off.
    #[test]
    fn initial_fps_from_session_and_never_above() {
        let mut g = FrameRateGovernor::new(80, 60, 0.0);
        assert_eq!(g.state.name(), "b80_s1.0_f60");
        // 30 ms is over at 60 fps too: budget, both scales; 60 is the bottom.
        let down = actions(run(&mut g, ENCODE_HOT, 0.0, 30.0));
        assert_eq!(down, vec![SharpBudget(40), HevcScale(0.75), HevcScale(0.5)]);
        let up = actions(run(&mut g, QUIET, 31.0, 60.0));
        assert_eq!(up, vec![HevcScale(0.75), HevcScale(1.0), SharpBudget(80)]);
        assert_eq!(g.state.fps, 60, "never above the session's rate");
        assert_eq!(
            FrameRateGovernor::new(80, 100, 0.0).state.fps,
            60,
            "snapped down"
        );
        assert_eq!(
            FrameRateGovernor::new(80, 90, 0.0).state.fps,
            60,
            "no 90 rung"
        );
        assert_eq!(FrameRateGovernor::new(80, 120, 0.0).state.fps, 120);
        let mut slow = FrameRateGovernor::new(80, 30, 0.0);
        assert_eq!(slow.state.fps, 30);
        let slow_steps = actions(run(&mut slow, ENCODE_HOT, 0.0, 30.0));
        assert!(!slow_steps.iter().any(|a| matches!(a, Fps(_))));
    }

    /// Encode cost proportional to the pixel count (scale squared): a load
    /// over at scale 1 and quiet at 0.75 steps down once and stays (the
    /// predicted encode time at scale 1 is not quiet), for 60 s.
    #[test]
    fn load_quiet_only_at_lower_scale_does_not_oscillate() {
        let mut g = FrameRateGovernor::new(40, 120, 0.0);
        let full_scale_ms = 0.9 * 1000.0 / 120.0;
        let mut scale_changes = 0;
        let mut t = 0.0;
        while t <= 60.0 {
            let s = f64::from(g.state.hevc_scale);
            let load = GovernorLoad::new(full_scale_ms * s * s, 1.0, 0.0, 1.0, 0);
            if let Some(HevcScale(_)) = g.observe(&load, t) {
                scale_changes += 1;
            }
            t += 0.25;
        }
        assert_eq!(scale_changes, 1);
        assert_eq!(g.state.hevc_scale, 0.75);
        assert_eq!(g.state.fps, 120);
    }

    /// The scale step up is taken once the load predicted at the target
    /// scale is quiet.
    #[test]
    fn scale_up_when_predicted_quiet() {
        let mut g = FrameRateGovernor::new(40, 120, 0.0);
        g.state.hevc_scale = 0.75;
        // Quiet band 0.6 x 0.85 x 8.33 = 4.25 ms; 2.3 ms at 0.75 predicts 4.09 ms at 1.0.
        let ok = GovernorLoad::new(2.3, 1.0, 0.0, 1.0, 0);
        let tight = GovernorLoad::new(2.5, 1.0, 0.0, 1.0, 0);
        assert!(
            run(&mut g, tight, 0.0, 10.0).is_empty(),
            "4.44 ms predicted: no step up"
        );
        assert_eq!(actions(run(&mut g, ok, 11.0, 4.0)), vec![HevcScale(1.0)]);
    }

    /// Stale windows neither step down nor count as quiet.
    #[test]
    fn stale_inputs_neither_step_nor_count_as_quiet() {
        let mut g = gov();
        let host_stale = GovernorLoad {
            host_stale: true,
            ..ENCODE_HOT
        };
        assert_eq!(g.observe(&host_stale, 0.0), None);
        let client_hot = GovernorLoad::new(1.0, 1.0, 0.0, 7.0, 900);
        let client_stale = GovernorLoad {
            client_stale: true,
            ..client_hot
        };
        assert_eq!(g.observe(&client_stale, 0.5), None);
        assert_eq!(g.observe(&client_hot, 1.0), Some(SharpBudget(40)));
        let stale_quiet = GovernorLoad {
            client_stale: true,
            ..QUIET
        };
        assert!(run(&mut g, stale_quiet, 2.0, 10.0).is_empty());
    }

    /// No scale step once the encoders cannot scale: budget, then fps.
    #[test]
    fn unavailable_scale_skips_scale_steps() {
        let mut g = gov();
        g.state.hevc_scale = 0.75;
        assert!(g.disable_scale());
        assert_eq!(g.state.hevc_scale, 1.0);
        assert!(!g.disable_scale(), "already at 1");
        let down = actions(run(&mut g, ENCODE_HOT, 0.0, 10.0));
        assert_eq!(down, vec![SharpBudget(40), Fps(60)]);
        let up = actions(run(&mut g, QUIET, 11.0, 30.0));
        assert_eq!(up, vec![Fps(120), SharpBudget(80)]);
    }

    /// A settings change keeps the step timers (the 5 s scale rule holds)
    /// and the degraded state.
    #[test]
    fn sharp_budget_change_keeps_timers() {
        let mut g = FrameRateGovernor::new(80, 120, 0.0);
        assert_eq!(g.observe(&ENCODE_HOT, 0.0), Some(SharpBudget(40)));
        assert_eq!(g.observe(&ENCODE_HOT, 0.5), Some(HevcScale(0.75)));
        g.set_maximum_sharp_budget(100);
        assert_eq!(g.state.sharp_budget_ms, 40, "degraded stays degraded");
        assert_eq!(g.max_sharp_budget_ms(), 100);
        assert_eq!(
            g.observe(&ENCODE_HOT, 1.0),
            None,
            "the 5 s scale rule is kept"
        );
        for i in 0..8 {
            assert_eq!(g.observe(&ENCODE_HOT, 1.5 + f64::from(i) * 0.5), None);
        }
        assert_eq!(
            g.observe(&ENCODE_HOT, 5.5),
            Some(HevcScale(0.5)),
            "5 s after the first scale step"
        );
        let mut h = FrameRateGovernor::new(80, 120, 0.0);
        h.set_maximum_sharp_budget(60);
        assert_eq!(
            h.state.sharp_budget_ms, 60,
            "an undegraded budget follows the setting"
        );
    }

    /// R3: session rates off the ladder snap down, above 120 cap at 120,
    /// below 60 stay (no fps step).
    #[test]
    fn ladder_fps() {
        assert_eq!(FrameRateGovernor::ladder_fps(120), 120);
        assert_eq!(FrameRateGovernor::ladder_fps(144), 120);
        assert_eq!(FrameRateGovernor::ladder_fps(240), 120);
        assert_eq!(FrameRateGovernor::ladder_fps(100), 60);
        assert_eq!(FrameRateGovernor::ladder_fps(90), 60);
        assert_eq!(FrameRateGovernor::ladder_fps(60), 60);
        assert_eq!(FrameRateGovernor::ladder_fps(75), 60);
        assert_eq!(FrameRateGovernor::ladder_fps(30), 30);
        assert_eq!(FrameRateGovernor::new(80, 240, 0.0).max_fps(), 120);
    }

    #[test]
    fn encode_steps_down_only_when_over_for_a_hold() {
        // 120 fps: encode threshold 7.08 ms. A lone spike (one window) is not a step.
        let mut g = FrameRateGovernor::default();
        let spike = GovernorLoad::new(9.0, 1.0, 0.0, 1.0, 0);
        assert_eq!(g.observe(&spike, 0.0), None);
        assert_eq!(g.observe(&QUIET, 0.25), None);
        assert_eq!(g.observe(&spike, 0.5), None);
        assert_eq!(g.observe(&spike, 1.25), None);
        // Over for a full hold: the step comes, named encode_p95.
        assert_eq!(g.observe(&spike, 1.5), Some(SharpBudget(40)));
        assert_eq!(g.last_reason(), "encode_p95");
    }

    /// Predictive admission's motion floor cut for 500 ms (spec 5.4): one
    /// scale step down (1.0, 0.75, 0.5), never an fps step nor a sharp
    /// budget step; the 5 s scale rule and the 500 ms step spacing hold.
    #[test]
    fn want_scale_step_asks_governor_for_scale_not_fps() {
        let mut g = gov();
        assert_eq!(g.request_scale_step(0.0), Some(HevcScale(0.75)));
        assert_eq!(g.last_reason(), "admission");
        assert_eq!(
            g.last_log(),
            "governor_step from=b80_s1.0_f120 to=b80_s0.75_f120 reason=admission"
        );
        assert_eq!(g.state.fps, 120, "never the frame rate");
        assert_eq!(g.state.sharp_budget_ms, 80, "never the sharp budget");
        assert_eq!(g.request_scale_step(1.0), None, "the 5 s scale rule");
        assert_eq!(g.request_scale_step(5.0), Some(HevcScale(0.5)));
        assert_eq!(
            g.request_scale_step(20.0),
            None,
            "at the bottom of the ladder: no fps step instead"
        );
        assert_eq!(g.state.fps, 120);
        assert_eq!(g.state.hevc_scale, 0.5);
        let mut h = gov();
        assert_eq!(h.observe(&ENCODE_HOT, 0.0), Some(SharpBudget(40)));
        assert_eq!(
            h.request_scale_step(0.25),
            None,
            "within 500 ms of another step"
        );
        assert_eq!(h.request_scale_step(0.5), Some(HevcScale(0.75)));
        let mut u = gov();
        u.disable_scale();
        assert_eq!(
            u.request_scale_step(0.0),
            None,
            "encoders that cannot scale"
        );
        assert_eq!(u.state.fps, 120);
    }

    /// The backlog input stays while `RateController` drives (flag off,
    /// older peer) and steps the governor as before; while admission drives
    /// it is 0 and a big backlog never steps it.
    #[test]
    fn backlog_input_only_without_admission() {
        let backlog = 30.0;
        assert_eq!(governor_backlog_input(backlog, false), 30.0);
        assert_eq!(governor_backlog_input(backlog, true), 0.0);
        fn run(driving: bool) -> Vec<GovernorAction> {
            let mut g = gov();
            let mut out = Vec::new();
            for i in 0..8 {
                let ms = governor_backlog_input(30.0, driving);
                let load = GovernorLoad::new(1.0, 1.0, ms, 1.0, 0);
                if let Some(a) = g.observe(&load, f64::from(i) * 0.25) {
                    out.push(a);
                }
            }
            out
        }
        assert_eq!(
            run(false).first(),
            Some(&SharpBudget(40)),
            "admission off: the backlog steps down"
        );
        assert_eq!(run(true), vec![], "admission drives: no backlog step");
    }

    /// Plan E-I3: the ladder is 120 then 60 (90 is an uneven cadence on a
    /// 120 Hz display).
    #[test]
    fn ladder_has_no90() {
        assert_eq!(FrameRateGovernor::FPS_STEPS, [120, 60]);
        let mut g = gov();
        let steps = actions(run(&mut g, ENCODE_HOT, 0.0, 30.0));
        assert!(!steps.contains(&Fps(90)));
    }

    /// Sessions without a canvas (plan V-2): over 0.85 of the period for
    /// 1 s steps 120 to 60; 3 s quiet at the faster rate steps back up;
    /// stale windows do neither.
    #[test]
    fn encode_stepper_steps_to60_and_back() {
        let mut stepper = EncodeRateStepper::new(120, FrameRateGovernor::DEFAULT_ENCODE_HOLD);
        let hot = 7.5; // over 7.08 at 120
        let mut t = 0.0;
        let mut steps: Vec<(f64, u32)> = Vec::new();
        while t <= 2.0 {
            if let Some(fps) = stepper.observe(hot, false, t) {
                steps.push((t, fps));
            }
            t += 0.25;
        }
        assert_eq!(steps.iter().map(|s| s.1).collect::<Vec<_>>(), vec![60]);
        assert!(
            (steps.first().map_or(-1.0, |s| s.0) - 1.0).abs() <= 1e-9,
            "after a 1 s hold"
        );
        // 7.5 ms is not quiet for 120 (4.25): stays at 60.
        assert_eq!(stepper.observe(hot, false, 10.0), None);
        assert_eq!(stepper.observe(hot, false, 20.0), None);
        assert_eq!(stepper.fps(), 60);
        // Quiet for 3 s: back to 120; a stale window in between restarts the count.
        assert_eq!(stepper.observe(2.0, false, 30.0), None);
        assert_eq!(stepper.observe(2.0, true, 31.0), None);
        assert_eq!(stepper.observe(2.0, false, 32.0), None);
        assert_eq!(stepper.observe(2.0, false, 34.75), None);
        assert_eq!(stepper.observe(2.0, false, 35.0), Some(120));
        assert_eq!(
            stepper.observe(1.0, false, 60.0),
            None,
            "never above the session's rate"
        );
        let mut sixty = EncodeRateStepper::new(60, FrameRateGovernor::DEFAULT_ENCODE_HOLD);
        assert_eq!(sixty.observe(30.0, false, 0.0), None);
        assert_eq!(sixty.observe(30.0, false, 5.0), None, "60 is the bottom");
    }

    /// Decode p95 over 0.7 of the interval, or a decode queue of 2, held 1 s,
    /// steps down (`decode_p95`) once the decode input is on; off, it does
    /// nothing (the shipping `log` mode). Quiet needs decode under 0.6 of it.
    #[test]
    fn decode_p95_steps_the_governor_down() {
        // 120 fps: 8.33 ms interval, decode threshold 5.83 ms, quiet under 3.5 ms.
        let slow = GovernorLoad {
            decode_p95_ms: 6.5,
            ..QUIET
        };
        let mut off = gov();
        assert!(
            run(&mut off, slow, 0.0, 5.0).is_empty(),
            "decode is no input with uses_decode off"
        );
        let mut g = gov();
        g.uses_decode = true;
        assert_eq!(g.observe(&slow, 0.0), None);
        assert_eq!(g.observe(&slow, 0.75), None, "held 1 s");
        assert_eq!(g.observe(&slow, 1.0), Some(SharpBudget(40)));
        assert_eq!(g.last_reason(), "decode_p95");
        let queued = GovernorLoad {
            decode_queue_max: 2,
            ..QUIET
        };
        let mut h = gov();
        h.uses_decode = true;
        assert_eq!(
            actions(run(&mut h, queued, 0.0, 1.0)),
            vec![SharpBudget(40)]
        );
        assert_eq!(h.last_reason(), "decode_p95");
        // A stale client window does not count.
        let stale = GovernorLoad {
            client_stale: true,
            ..slow
        };
        let mut k = gov();
        k.uses_decode = true;
        assert!(run(&mut k, stale, 0.0, 3.0).is_empty());
        // 4 ms is under the threshold but over the quiet band: no step either way.
        let warm = GovernorLoad {
            decode_p95_ms: 4.0,
            ..QUIET
        };
        let mut q = gov();
        q.uses_decode = true;
        let _ = run(&mut q, ENCODE_HOT, 0.0, 1.0);
        assert!(
            run(&mut q, warm, 2.0, 10.0).is_empty(),
            "decode 4 ms blocks the step up"
        );
        assert!(!FrameRateGovernor::decode_quiet(&warm, 1000.0 / 120.0));
        assert!(FrameRateGovernor::decode_quiet(&QUIET, 1000.0 / 120.0));
    }

    /// A lowered ceiling steps at once (fps down, scale up to the floor,
    /// budget down), past the spacing and the 5 s scale rule; a raised one
    /// lets the quiet rule climb back; steps never leave the ceilings.
    #[test]
    fn ceiling_lowers_at_once_and_raises_through_quiet() {
        let mut g = gov();
        let _ = run(&mut g, ENCODE_HOT, 0.0, 1.0); // b40, s0.75
        assert_eq!(g.state.name(), "b40_s0.75_f120");
        let steps = g.set_ceilings(60, 1.0, 40, 1.1);
        assert_eq!(
            steps.iter().map(|s| s.action).collect::<Vec<_>>(),
            vec![Fps(60), HevcScale(1.0)]
        );
        assert!(steps.iter().all(|s| s.log.ends_with("reason=ceiling")));
        assert_eq!(g.state.name(), "b40_s1.0_f60");
        assert_eq!(g.max_fps(), 60);
        // Load under the ceiling: no scale step below the floor, no fps below 60.
        assert!(run(&mut g, ENCODE_HOT, 2.0, 10.0).is_empty());
        // Quiet never climbs past the ceilings.
        assert!(run(&mut g, QUIET, 13.0, 10.0).is_empty());
        // Raised: the quiet rule climbs (fps first, then the budget).
        assert!(g.set_ceilings(120, 0.5, 150, 24.0).is_empty());
        let up = actions(run(&mut g, QUIET, 24.0, 10.0));
        assert_eq!(up, vec![Fps(120), SharpBudget(150)]);
        // A floor of 0.75 stops the scale steps there; the next step is the frame rate.
        let mut h = gov();
        let _ = h.set_ceilings(120, 0.75, 80, 0.0);
        let down = actions(run(&mut h, ENCODE_HOT, 0.0, 20.0));
        assert_eq!(down, vec![SharpBudget(40), HevcScale(0.75), Fps(60)]);
        assert_eq!(
            h.request_scale_step(30.0),
            None,
            "admission respects the floor"
        );
        // A lower budget ceiling cuts the budget at once.
        let mut b = FrameRateGovernor::new(80, 120, 0.0);
        let cut = b.set_ceilings(120, 0.5, 40, 0.0);
        assert_eq!(
            cut.iter().map(|s| s.action).collect::<Vec<_>>(),
            vec![SharpBudget(40)]
        );
    }

    /// The HEVC only governor (degraded budget, no scale without
    /// `captureAtEncodeSize`) goes straight to the frame rate step.
    /// From `GovernorDriverTests.swift`.
    #[test]
    fn hevc_only_governor_steps_the_frame_rate() {
        let mut g = FrameRateGovernor::new(FrameRateGovernor::DEGRADED_SHARP_BUDGET_MS, 120, 0.0);
        g.disable_scale();
        let hot = GovernorLoad::new(30.0, 0.0, 0.0, 0.0, 0);
        assert_eq!(g.observe(&hot, 0.0), Some(Fps(60)));
        assert_eq!(g.last_reason(), "encode_p95");
    }
}
