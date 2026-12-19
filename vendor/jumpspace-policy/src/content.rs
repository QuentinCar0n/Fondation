//! Content classification (plan F2), ported from the Mac host's
//! `ContentClassifier.swift`, and the per kind policy table of
//! `ContentPolicy.swift`.
//!
//! A [`ContentWatch`] keeps a [`ContentSignalTracker`] and a classifier for
//! the frame and for each tile; fed every captured frame (and an idle tick
//! while nothing is captured) it gives a [`ContentSnapshot`]. The
//! [`ContentPolicy`] maps a kind to what the stream does with it.

use std::fmt::Write as _;
use std::ops::Add;

use crate::{ContentClass, Rect};

/// The dominant kind of content of a region (plan F2, `StreamMode.content`).
/// The discriminants are the wire values.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum ContentKind {
    Static = 0,
    Text = 1,
    Scroll = 2,
    Video = 3,
    Game = 4,
}

impl ContentKind {
    /// Every kind, in wire value order (`CaseIterable`).
    pub const ALL: [ContentKind; 5] = [
        ContentKind::Static,
        ContentKind::Text,
        ContentKind::Scroll,
        ContentKind::Video,
        ContentKind::Game,
    ];

    /// The wire value (`StreamMode.content`).
    pub fn raw(self) -> u8 {
        self as u8
    }

    /// The kind of a wire value, `None` for an unknown one.
    pub fn from_raw(raw: u8) -> Option<ContentKind> {
        Self::ALL.get(usize::from(raw)).copied()
    }

    /// The name in the `content` log line.
    pub fn name(self) -> &'static str {
        match self {
            ContentKind::Static => "static",
            ContentKind::Text => "text",
            ContentKind::Scroll => "scroll",
            ContentKind::Video => "video",
            ContentKind::Game => "game",
        }
    }
}

/// What the classifier sees of one region (one per tile, one for the frame),
/// built every captured frame. Also the features of a later learned model.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct RegionSignals {
    /// Changed area over region area, this frame.
    pub changed_fraction: f64,
    /// Share of the last second's frames (at the stream rate) with any change.
    pub change_duty: f64,
    /// Cells owned by video (`CellClassifier`), canvas sessions; else 0.
    pub video_cell_fraction: f64,
    /// Mean lossless cost of the changed cells, canvas sessions; else 0.
    pub lossless_bytes_per_cell: f64,
    /// Region cells covered by `MoveDetector` rects; else 0.
    pub move_coverage: f64,
    /// The bounding rect of the changes moved under 64 px over 1 s.
    pub changed_bounds_stable: bool,
    /// A key injected in the last 300 ms.
    pub keyboard_recent: bool,
    /// A scroll injected in the last 200 ms.
    pub scroll_recent: bool,
    /// Relative mouse or gamepad input in the last 1 s.
    pub relative_pointer_or_gamepad: bool,
}

impl RegionSignals {
    pub fn any_input(&self) -> bool {
        self.keyboard_recent || self.scroll_recent || self.relative_pointer_or_gamepad
    }

    /// `key=value` features for the logs (no pixel data).
    pub fn log_text(&self) -> String {
        let mut out = String::with_capacity(96);
        let _ = write!(
            out,
            "changed={:.3} duty={:.2} video={:.2} lossless_bpc={:.0} move={:.2} stable={} key={} scroll={} rel={}",
            self.changed_fraction,
            self.change_duty,
            self.video_cell_fraction,
            self.lossless_bytes_per_cell,
            self.move_coverage,
            u8::from(self.changed_bounds_stable),
            u8::from(self.keyboard_recent),
            u8::from(self.scroll_recent),
            u8::from(self.relative_pointer_or_gamepad),
        );
        out
    }
}

/// A content classifier: the rules below today, a learned model later.
pub trait ContentClassifying {
    /// The kind of the region whose signals at `t` (seconds) are `s`.
    fn classify(&mut self, s: &RegionSignals, t: f64) -> ContentKind;
}

/// The kinds of one captured frame, with the features they came from.
#[derive(Debug, Clone, PartialEq)]
pub struct ContentSnapshot {
    pub frame: ContentKind,
    pub tiles: Vec<ContentKind>,
    /// The frame's signals first, then one per tile.
    pub features: Vec<RegionSignals>,
    /// Frames with a change per second over the last second (the frame region).
    pub cadence_hz: f64,
}

/// The rules of plan F2, first match wins:
///
/// - static: `change_duty < 0.02` for 500 ms.
/// - game: `changed_fraction >= 0.6` and `change_duty >= 0.9` for 1 s, with
///   relative pointer or gamepad input.
/// - scroll: `move_coverage >= 0.3` on 2 of the last 4 frames, or
///   `changed_fraction >= 0.3` with a recent scroll (no move detector).
/// - video: `video_cell_fraction >= 0.1`, or `change_duty >= 0.8` with stable
///   change bounds and no input; held 500 ms after the last match.
/// - text: everything else.
///
/// The output changes at most once per `DWELL` (500 ms), so a kind never
/// flips faster than twice a second.
#[derive(Debug, Clone, PartialEq)]
pub struct RuleContentClassifier {
    kind: ContentKind,
    changed_at: Option<f64>,
    quiet_since: Option<f64>,
    busy_since: Option<f64>,
    /// The move hits of the last `SCROLL_FRAMES` frames, newest in bit 0.
    move_hits: u8,
    video_match_at: Option<f64>,
}

impl Default for RuleContentClassifier {
    fn default() -> Self {
        Self::new()
    }
}

impl RuleContentClassifier {
    pub const DWELL: f64 = 0.5;
    pub const STATIC_DUTY: f64 = 0.02;
    pub const STATIC_HOLD: f64 = 0.5;
    pub const GAME_FRACTION: f64 = 0.6;
    pub const GAME_DUTY: f64 = 0.9;
    pub const GAME_HOLD: f64 = 1.0;
    pub const SCROLL_COVERAGE: f64 = 0.3;
    pub const SCROLL_FRAMES: u32 = 4;
    pub const SCROLL_HITS: u32 = 2;
    pub const SCROLL_FRACTION: f64 = 0.3;
    pub const VIDEO_CELLS: f64 = 0.1;
    pub const VIDEO_DUTY: f64 = 0.8;
    pub const VIDEO_HOLD: f64 = 0.5;

    pub fn new() -> Self {
        RuleContentClassifier {
            kind: ContentKind::Text,
            changed_at: None,
            quiet_since: None,
            busy_since: None,
            move_hits: 0,
            video_match_at: None,
        }
    }

    /// The kind given last (after the dwell).
    pub fn kind(&self) -> ContentKind {
        self.kind
    }

    /// The kind the rules give for this frame, before the dwell.
    pub fn rules(&mut self, s: &RegionSignals, t: f64) -> ContentKind {
        self.quiet_since = if s.change_duty < Self::STATIC_DUTY {
            Some(self.quiet_since.unwrap_or(t))
        } else {
            None
        };
        self.busy_since =
            if s.changed_fraction >= Self::GAME_FRACTION && s.change_duty >= Self::GAME_DUTY {
                Some(self.busy_since.unwrap_or(t))
            } else {
                None
            };
        let mask = (1u8 << Self::SCROLL_FRAMES) - 1;
        self.move_hits =
            ((self.move_hits << 1) | u8::from(s.move_coverage >= Self::SCROLL_COVERAGE)) & mask;
        if s.video_cell_fraction >= Self::VIDEO_CELLS
            || (s.change_duty >= Self::VIDEO_DUTY && s.changed_bounds_stable && !s.any_input())
        {
            self.video_match_at = Some(t);
        }
        if let Some(quiet_since) = self.quiet_since {
            if t - quiet_since >= Self::STATIC_HOLD - 1e-9 {
                return ContentKind::Static;
            }
        }
        if let Some(busy_since) = self.busy_since {
            if t - busy_since >= Self::GAME_HOLD - 1e-9 && s.relative_pointer_or_gamepad {
                return ContentKind::Game;
            }
        }
        if self.move_hits.count_ones() >= Self::SCROLL_HITS
            || (s.changed_fraction >= Self::SCROLL_FRACTION && s.scroll_recent)
        {
            return ContentKind::Scroll;
        }
        if let Some(video_match_at) = self.video_match_at {
            if t - video_match_at <= Self::VIDEO_HOLD + 1e-9 {
                return ContentKind::Video;
            }
        }
        ContentKind::Text
    }
}

impl ContentClassifying for RuleContentClassifier {
    fn classify(&mut self, s: &RegionSignals, t: f64) -> ContentKind {
        let next = self.rules(s, t);
        let dwelt = self
            .changed_at
            .is_none_or(|changed_at| t - changed_at >= Self::DWELL - 1e-9);
        if next != self.kind && dwelt {
            self.kind = next;
            self.changed_at = Some(t);
        }
        self.kind
    }
}

/// Recent injected input, by kind (host clock seconds). Pure; the injector
/// keeps one behind a lock.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct InputRecency {
    pub key_at: Option<f64>,
    pub scroll_at: Option<f64>,
    pub relative_at: Option<f64>,
}

impl InputRecency {
    pub const KEY_WINDOW: f64 = 0.3;
    pub const SCROLL_WINDOW: f64 = 0.2;
    pub const RELATIVE_WINDOW: f64 = 1.0;

    pub fn keyboard_recent(&self, t: f64) -> bool {
        self.key_at.is_some_and(|at| t - at <= Self::KEY_WINDOW)
    }

    pub fn scroll_recent(&self, t: f64) -> bool {
        self.scroll_at
            .is_some_and(|at| t - at <= Self::SCROLL_WINDOW)
    }

    pub fn relative_recent(&self, t: f64) -> bool {
        self.relative_at
            .is_some_and(|at| t - at <= Self::RELATIVE_WINDOW)
    }
}

/// The canvas engine's last plan, by region: what `RegionSignals` takes from
/// a canvas session (`CanvasEngine.planCounts`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct RegionPlanCounts {
    pub cells: u64,
    /// Cells owned by video after the update.
    pub video_owned: u64,
    /// Changed cells sent lossless, and their lossless bytes.
    pub lossless: u64,
    pub lossless_bytes: u64,
    /// Cells the moves' destinations meet.
    pub moved: u64,
}

impl Add for RegionPlanCounts {
    type Output = RegionPlanCounts;

    fn add(self, b: RegionPlanCounts) -> RegionPlanCounts {
        RegionPlanCounts {
            cells: self.cells + b.cells,
            video_owned: self.video_owned + b.video_owned,
            lossless: self.lossless + b.lossless,
            lossless_bytes: self.lossless_bytes + b.lossless_bytes,
            moved: self.moved + b.moved,
        }
    }
}

/// What a [`ContentSignalTracker`] measured at one frame or idle tick.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TrackerMeasure {
    pub fraction: f64,
    pub duty: f64,
    pub cadence_hz: f64,
    pub stable: bool,
}

/// The 1 s history of one region: change duty, cadence and whether the
/// bounding rect of the changes is stable.
#[derive(Debug, Clone, PartialEq)]
pub struct ContentSignalTracker {
    region: Rect,
    /// Frame time and the bounds of its changes (`None`: nothing changed).
    history: Vec<(f64, Option<Rect>)>,
}

impl ContentSignalTracker {
    pub const WINDOW: f64 = 1.0;
    /// The bounds count as stable when no edge moved this much over the window.
    pub const BOUNDS_TOLERANCE: f64 = 64.0;

    pub fn new(region: Rect) -> Self {
        ContentSignalTracker {
            region,
            history: Vec::new(),
        }
    }

    pub fn region(&self) -> Rect {
        self.region
    }

    /// One frame at `t` with these changed rects (`None`: the whole frame).
    /// Returns the changed fraction, the duty at `fps`, the cadence (changed
    /// frames per second) and the bounds stability.
    pub fn frame(&mut self, changed: Option<&[Rect]>, fps: u32, t: f64) -> TrackerMeasure {
        let whole = [self.region];
        let rects = changed.unwrap_or(&whole);
        let mut area = 0.0;
        let mut bounds: Option<Rect> = None;
        for rect in rects.iter().filter_map(|r| r.intersection(&self.region)) {
            area += rect.width * rect.height;
            bounds = Some(bounds.map_or(rect, |b| union(&b, &rect)));
        }
        let region_area = (self.region.width * self.region.height).max(1.0);
        self.history.push((t, bounds));
        self.summary((area / region_area).min(1.0), fps, t)
    }

    /// No frame since the last one, up to `t`: the window moves on.
    pub fn idle(&mut self, fps: u32, t: f64) -> TrackerMeasure {
        self.summary(0.0, fps, t)
    }

    fn summary(&mut self, fraction: f64, fps: u32, t: f64) -> TrackerMeasure {
        self.history.retain(|&(at, _)| t - at <= Self::WINDOW);
        let mut count = 0usize;
        // min and max of min_x, min_y, max_x, max_y over the changed frames.
        let mut lo = [f64::INFINITY; 4];
        let mut hi = [f64::NEG_INFINITY; 4];
        for b in self.history.iter().filter_map(|&(_, b)| b) {
            count += 1;
            for (i, v) in [b.min_x(), b.min_y(), b.max_x(), b.max_y()]
                .into_iter()
                .enumerate()
            {
                lo[i] = lo[i].min(v);
                hi[i] = hi[i].max(v);
            }
        }
        let cadence = count as f64 / Self::WINDOW;
        let duty = (cadence / f64::from(fps.max(1))).min(1.0);
        let stable = count >= 2
            && lo
                .iter()
                .zip(&hi)
                .all(|(l, h)| h - l < Self::BOUNDS_TOLERANCE);
        TrackerMeasure {
            fraction,
            duty,
            cadence_hz: cadence,
            stable,
        }
    }
}

/// The smallest rect holding both (`CGRect.union` of two non empty rects).
fn union(a: &Rect, b: &Rect) -> Rect {
    let x0 = a.min_x().min(b.min_x());
    let y0 = a.min_y().min(b.min_y());
    let x1 = a.max_x().max(b.max_x());
    let y1 = a.max_y().max(b.max_y());
    Rect::new(x0, y0, x1 - x0, y1 - y0)
}

/// The content watch of one encoder set: a tracker and a classifier for the
/// frame and for each tile. Fed every captured frame (and an idle tick
/// while nothing is captured), it returns the frame's [`ContentSnapshot`].
#[derive(Debug, Clone)]
pub struct ContentWatch<C: ContentClassifying> {
    trackers: Vec<ContentSignalTracker>,
    classifiers: Vec<C>,
    snapshot: ContentSnapshot,
}

impl<C: ContentClassifying> ContentWatch<C> {
    /// `frame` first, then `tiles`; `make` builds one classifier per region.
    pub fn new(frame: Rect, tiles: &[Rect], mut make: impl FnMut() -> C) -> Self {
        let regions = || std::iter::once(frame).chain(tiles.iter().copied());
        ContentWatch {
            trackers: regions().map(ContentSignalTracker::new).collect(),
            classifiers: regions().map(|_| make()).collect(),
            snapshot: ContentSnapshot {
                frame: ContentKind::Text,
                tiles: vec![ContentKind::Text; tiles.len()],
                features: vec![RegionSignals::default(); tiles.len() + 1],
                cadence_hz: 0.0,
            },
        }
    }

    /// The last snapshot.
    pub fn snapshot(&self) -> &ContentSnapshot {
        &self.snapshot
    }

    /// One captured frame. `changed` `None`: the whole frame changed. `plan`:
    /// the canvas engine's last plan by tile (`None` without a canvas).
    pub fn frame(
        &mut self,
        changed: Option<&[Rect]>,
        plan: Option<&[RegionPlanCounts]>,
        input: &InputRecency,
        fps: u32,
        t: f64,
    ) -> &ContentSnapshot {
        self.step(plan, input, t, |tracker| tracker.frame(changed, fps, t))
    }

    /// No captured frame since the last call (a static screen sends none).
    pub fn idle(&mut self, input: &InputRecency, fps: u32, t: f64) -> &ContentSnapshot {
        self.step(None, input, t, |tracker| tracker.idle(fps, t))
    }

    fn step(
        &mut self,
        plan: Option<&[RegionPlanCounts]>,
        input: &InputRecency,
        t: f64,
        mut measure: impl FnMut(&mut ContentSignalTracker) -> TrackerMeasure,
    ) -> &ContentSnapshot {
        let tile_count = self.trackers.len() - 1;
        // The frame region's counts are the sum of the tiles'.
        let plan = plan.filter(|p| p.len() == tile_count);
        let frame_counts = plan.map(|p| p.iter().fold(RegionPlanCounts::default(), |a, &b| a + b));
        let keyboard_recent = input.keyboard_recent(t);
        let scroll_recent = input.scroll_recent(t);
        let relative = input.relative_recent(t);

        let snapshot = &mut self.snapshot;
        snapshot.tiles.clear();
        snapshot.features.clear();
        snapshot.cadence_hz = 0.0;
        for (index, (tracker, classifier)) in self
            .trackers
            .iter_mut()
            .zip(&mut self.classifiers)
            .enumerate()
        {
            let m = measure(tracker);
            if index == 0 {
                snapshot.cadence_hz = m.cadence_hz;
            }
            let mut s = RegionSignals {
                changed_fraction: m.fraction,
                change_duty: m.duty,
                changed_bounds_stable: m.stable,
                keyboard_recent,
                scroll_recent,
                relative_pointer_or_gamepad: relative,
                ..RegionSignals::default()
            };
            let counts = if index == 0 {
                frame_counts
            } else {
                plan.map(|p| p[index - 1])
            };
            if let Some(counts) = counts.filter(|c| c.cells > 0) {
                let cells = counts.cells as f64;
                s.video_cell_fraction = counts.video_owned as f64 / cells;
                s.move_coverage = counts.moved as f64 / cells;
                s.lossless_bytes_per_cell = if counts.lossless > 0 {
                    counts.lossless_bytes as f64 / counts.lossless as f64
                } else {
                    0.0
                };
            }
            snapshot.features.push(s);
            let kind = classifier.classify(&s, t);
            if index == 0 {
                snapshot.frame = kind;
            } else {
                snapshot.tiles.push(kind);
            }
        }
        &self.snapshot
    }
}

/// `contentClassifier` (plan section 6): off, log (shadow mode, the default)
/// or act.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum ContentClassifierMode {
    Off,
    #[default]
    Log,
    Act,
}

impl ContentClassifierMode {
    /// The mode of a setting value; anything unknown is `Log`.
    pub fn from_setting(setting: &str) -> Self {
        match setting {
            "off" => ContentClassifierMode::Off,
            "act" => ContentClassifierMode::Act,
            _ => ContentClassifierMode::Log,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            ContentClassifierMode::Off => "off",
            ContentClassifierMode::Log => "log",
            ContentClassifierMode::Act => "act",
        }
    }
}

/// How refinement treats a region of a kind (`RegionSettings::refine`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RefineMode {
    /// Refine as the settings say (bursts after each change settles).
    On,
    /// Refine once the motion stopped (the idle window), never during it.
    AfterStop,
    /// Refine to sharp, then idle.
    ToSharpThenIdle,
    /// No refinement bursts.
    Off,
}

/// What the stream does for a region of one content kind (plan F2).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RegionSettings {
    pub prefers444: bool,
    /// The frame rate cap of the kind; `None`: the ceiling in force.
    pub fps_cap: Option<u32>,
    pub refine: RefineMode,
    /// The sharp budget of the kind; `None`: the host setting.
    pub sharp_budget_ms: Option<u32>,
    /// The tile weight floor (`DirtyWeights::floor_override`); `None`: E-A8's rule.
    pub weight_floor: Option<f64>,
    /// The FEC ratio floor of the kind; `None`: the profile's.
    pub fec_floor: Option<f64>,
}

/// The table of plan F2. Mode `act` applies the admission class, the weight
/// floor, the refinement and the frame rate cap; 4:4:4, scale and regime are
/// left to the mode controller (T3.2).
#[derive(Debug, Clone, Copy)]
pub struct ContentPolicy;

impl ContentPolicy {
    /// Video runs at this rate when its measured change cadence is at most it.
    pub const VIDEO_FPS: u32 = 60;
    pub const VIDEO_SHARP_BUDGET_MS: u32 = 150;
    pub const GAME_SHARP_BUDGET_MS: u32 = 40;
    pub const GAME_FEC_FLOOR: f64 = 0.10;
    /// Full screen motion touches both tiles: their weights stay near equal.
    pub const MOTION_WEIGHT_FLOOR: f64 = 0.35;

    /// `cadence_hz`: frames with a change per second over the last second
    /// (`ContentSnapshot::cadence_hz`), for the video cap (pass 0 when unknown).
    pub fn settings(kind: ContentKind, cadence_hz: f64) -> RegionSettings {
        match kind {
            ContentKind::Text => RegionSettings {
                prefers444: true,
                fps_cap: None,
                refine: RefineMode::On,
                sharp_budget_ms: None,
                weight_floor: None,
                fec_floor: None,
            },
            ContentKind::Scroll => RegionSettings {
                prefers444: false,
                fps_cap: None,
                refine: RefineMode::AfterStop,
                sharp_budget_ms: None,
                weight_floor: Some(Self::MOTION_WEIGHT_FLOOR),
                fec_floor: None,
            },
            ContentKind::Video => RegionSettings {
                prefers444: false,
                fps_cap: (cadence_hz <= f64::from(Self::VIDEO_FPS)).then_some(Self::VIDEO_FPS),
                refine: RefineMode::Off,
                sharp_budget_ms: Some(Self::VIDEO_SHARP_BUDGET_MS),
                weight_floor: None,
                fec_floor: None,
            },
            ContentKind::Static => RegionSettings {
                prefers444: true,
                fps_cap: None,
                refine: RefineMode::ToSharpThenIdle,
                sharp_budget_ms: None,
                weight_floor: None,
                fec_floor: None,
            },
            ContentKind::Game => RegionSettings {
                prefers444: false,
                fps_cap: None,
                refine: RefineMode::Off,
                sharp_budget_ms: Some(Self::GAME_SHARP_BUDGET_MS),
                weight_floor: Some(Self::MOTION_WEIGHT_FLOOR),
                fec_floor: Some(Self::GAME_FEC_FLOOR),
            },
        }
    }

    /// Predictive admission's class of a kind (mode `act`, in place of
    /// `HevcContentClass` and `CanvasContentClass`): static is still, text is
    /// typing, the rest is motion.
    pub fn admission_class_for(kind: ContentKind) -> ContentClass {
        match kind {
            ContentKind::Static => ContentClass::Still,
            ContentKind::Text => ContentClass::Typing,
            ContentKind::Scroll | ContentKind::Video | ContentKind::Game => ContentClass::Motion,
        }
    }

    /// The class a frame is asked with under `mode`: the kind's with `Act`;
    /// `None` with `Log` and `Off` (the frame keeps its own class: shadow
    /// mode changes nothing). A canvas reset or bulk update (`Keyframe`)
    /// keeps its class in every mode.
    pub fn admission_class(
        mode: ContentClassifierMode,
        snapshot: Option<&ContentSnapshot>,
        current: Option<ContentClass>,
    ) -> Option<ContentClass> {
        if mode != ContentClassifierMode::Act || current == Some(ContentClass::Keyframe) {
            return None;
        }
        snapshot.map(|s| Self::admission_class_for(s.frame))
    }

    /// Whether a kind lets refinement bursts run now.
    pub fn refine_allowed(kind: ContentKind) -> bool {
        Self::settings(kind, 0.0).refine != RefineMode::Off
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame() -> Rect {
        Rect::new(0.0, 0.0, 2732.0, 2048.0)
    }

    /// `TileLayout.tiles(width: 2732, height: 2048)`: two halves.
    fn tiles() -> Vec<Rect> {
        vec![
            Rect::new(0.0, 0.0, 2732.0, 1024.0),
            Rect::new(0.0, 1024.0, 2732.0, 1024.0),
        ]
    }

    fn watch() -> ContentWatch<RuleContentClassifier> {
        ContentWatch::new(frame(), &tiles(), RuleContentClassifier::new)
    }

    /// Frame times at `fps` from `from` (inclusive) to `to` (exclusive), as
    /// Swift's floating point `stride` (start plus index times step).
    fn times(from: f64, to: f64, fps: f64) -> Vec<f64> {
        (0..)
            .map(|i| from + f64::from(i) * (1.0 / fps))
            .take_while(|&t| t < to)
            .collect()
    }

    fn signals(f: impl FnOnce(&mut RegionSignals)) -> RegionSignals {
        let mut s = RegionSignals::default();
        f(&mut s);
        s
    }

    fn inset(r: Rect, d: f64) -> Rect {
        Rect::new(r.x + d, r.y + d, r.width - 2.0 * d, r.height - 2.0 * d)
    }

    fn close(a: f64, b: f64, accuracy: f64) -> bool {
        (a - b).abs() <= accuracy
    }

    #[test]
    fn static_after500ms_quiet() {
        let mut c = RuleContentClassifier::new();
        let quiet = RegionSignals::default();
        for t in times(0.0, 0.45, 60.0) {
            assert_eq!(c.classify(&quiet, t), ContentKind::Text, "t={t}");
        }
        assert_eq!(c.classify(&quiet, 0.5), ContentKind::Static);
        assert_eq!(c.classify(&quiet, 2.0), ContentKind::Static);

        // Through the watch: a static screen sends no frames, the idle tick
        // brings the quiet.
        let mut w = watch();
        let input = InputRecency::default();
        for t in times(0.0, 0.5, 60.0) {
            w.frame(
                Some(&[Rect::new(10.0, 10.0, 20.0, 20.0)]),
                None,
                &input,
                60,
                t,
            );
        }
        let mut snapshot = w.snapshot().clone();
        for k in 1..=12 {
            snapshot = w.idle(&input, 60, 0.5 + f64::from(k) * 0.25).clone();
        }
        assert_eq!(snapshot.frame, ContentKind::Static);
        assert_eq!(snapshot.tiles, [ContentKind::Static, ContentKind::Static]);
        assert_eq!(snapshot.features.len(), 3);
    }

    #[test]
    fn typing_is_text() {
        let mut w = watch();
        let mut input = InputRecency::default();
        // A caret and a few glyphs every 100 ms, keys injected.
        for t in times(0.0, 3.0, 60.0) {
            let typed = ((t * 1000.0).round() as i64) % 100 < 17;
            if typed {
                input.key_at = Some(t);
            }
            let caret = [Rect::new(300.0 + t * 10.0, 1500.0, 24.0, 40.0)];
            let changed: &[Rect] = if typed { &caret } else { &[] };
            let snapshot = w.frame(Some(changed), None, &input, 60, t);
            assert_eq!(snapshot.frame, ContentKind::Text, "t={t}");
            assert!(snapshot.features[0].changed_fraction <= 0.02);
        }
        assert_eq!(w.snapshot().tiles[1], ContentKind::Text);
    }

    #[test]
    fn move_coverage_is_scroll() {
        let mut c = RuleContentClassifier::new();
        let moving = signals(|s| {
            s.changed_fraction = 0.5;
            s.change_duty = 1.0;
            s.move_coverage = 0.6;
        });
        assert_eq!(
            c.classify(&moving, 0.0),
            ContentKind::Text,
            "one frame of 4"
        );
        assert_eq!(
            c.classify(&moving, 1.0 / 60.0),
            ContentKind::Scroll,
            "2 of the last 4 frames"
        );
        // Without the move detector (an HEVC only session): a large change with a scroll injected.
        let mut d = RuleContentClassifier::new();
        let scrolled = signals(|s| {
            s.changed_fraction = 0.4;
            s.change_duty = 1.0;
            s.scroll_recent = true;
        });
        assert_eq!(d.classify(&scrolled, 0.0), ContentKind::Scroll);
        let mut e = RuleContentClassifier::new();
        let unscrolled = signals(|s| {
            s.changed_fraction = 0.4;
            s.change_duty = 0.5;
        });
        assert_eq!(
            e.classify(&unscrolled, 0.0),
            ContentKind::Text,
            "no scroll input"
        );

        // Canvas plan counts through the watch: moves cover the tile.
        let mut w = watch();
        let plan: Vec<RegionPlanCounts> = tiles()
            .iter()
            .map(|_| RegionPlanCounts {
                cells: 100,
                video_owned: 0,
                lossless: 10,
                lossless_bytes: 4000,
                moved: 50,
            })
            .collect();
        let mut snapshot = w.snapshot().clone();
        for t in times(0.0, 0.1, 60.0) {
            snapshot = w
                .frame(None, Some(&plan), &InputRecency::default(), 60, t)
                .clone();
        }
        assert_eq!(snapshot.frame, ContentKind::Scroll);
        assert_eq!(snapshot.features[1].move_coverage, 0.5);
        assert_eq!(snapshot.features[0].lossless_bytes_per_cell, 400.0);
    }

    #[test]
    fn stable_busy_rect_without_input_is_video() {
        let mut w = watch();
        let player = Rect::new(500.0, 300.0, 1280.0, 720.0);
        let mut snapshot = w.snapshot().clone();
        for t in times(0.0, 1.5, 60.0) {
            // A 60 fps video: most frames change a sub rect of the player.
            let d = (((t * 60.0) as i64) % 3) as f64 * 8.0;
            snapshot = w
                .frame(
                    Some(&[inset(player, d)]),
                    None,
                    &InputRecency::default(),
                    60,
                    t,
                )
                .clone();
        }
        assert_eq!(snapshot.frame, ContentKind::Video);
        assert!(snapshot.features[0].changed_bounds_stable);
        assert!(snapshot.features[0].change_duty >= 0.8);
        assert!(close(snapshot.cadence_hz, 60.0, 1.5));
        // Canvas: video owned cells alone say video.
        let mut c = RuleContentClassifier::new();
        let owned = signals(|s| {
            s.changed_fraction = 0.05;
            s.change_duty = 0.3;
            s.video_cell_fraction = 0.2;
        });
        assert_eq!(c.classify(&owned, 0.0), ContentKind::Video);
        // Held 500 ms after the last match, then text.
        let small = signals(|s| {
            s.changed_fraction = 0.01;
            s.change_duty = 0.3;
        });
        assert_eq!(c.classify(&small, 0.4), ContentKind::Video);
        assert_eq!(c.classify(&small, 0.6), ContentKind::Text);
    }

    #[test]
    fn full_screen_change_with_gamepad_is_game() {
        let mut w = watch();
        let mut input = InputRecency::default();
        let mut snapshot = w.snapshot().clone();
        // The duty reaches 0.9 after 0.9 s, then the game rule holds 1 s.
        for t in times(0.0, 2.5, 60.0) {
            input.relative_at = Some(t);
            snapshot = w.frame(None, None, &input, 60, t).clone();
            if t < 1.8 {
                assert_ne!(
                    snapshot.frame,
                    ContentKind::Game,
                    "busy for 1 s first, t={t}"
                );
            }
        }
        assert_eq!(snapshot.frame, ContentKind::Game);
        assert_eq!(snapshot.tiles, [ContentKind::Game, ContentKind::Game]);
    }

    #[test]
    fn full_screen_change_without_input_is_video() {
        let mut w = watch();
        let mut snapshot = w.snapshot().clone();
        for t in times(0.0, 1.5, 60.0) {
            snapshot = w.frame(None, None, &InputRecency::default(), 60, t).clone();
        }
        assert_eq!(snapshot.frame, ContentKind::Video);
    }

    /// Inputs alternating at 10 Hz between a scroll and typing give at most
    /// 2 kind changes in any second.
    #[test]
    fn kind_does_not_flip_faster_than_the_dwell() {
        let mut c = RuleContentClassifier::new();
        let mut changes: Vec<f64> = Vec::new();
        let mut last = ContentKind::Text;
        for t in times(0.0, 4.0, 120.0) {
            let scrolling = ((t * 10.0) as i64) % 2 == 0;
            let s = if scrolling {
                signals(|s| {
                    s.changed_fraction = 0.5;
                    s.change_duty = 1.0;
                    s.scroll_recent = true;
                })
            } else {
                signals(|s| {
                    s.changed_fraction = 0.01;
                    s.change_duty = 0.5;
                    s.keyboard_recent = true;
                })
            };
            let kind = c.classify(&s, t);
            if kind != last {
                changes.push(t);
                last = kind;
            }
        }
        assert!(changes.len() > 2, "it does follow the input");
        for &t in &changes {
            let in_second = changes
                .iter()
                .filter(|&&c| c >= t && c < t + 1.0 - 1e-6)
                .count();
            assert!(in_second <= 2, "changes at {changes:?}");
        }
    }

    /// Shadow mode asks admission nothing new; `Act` maps the kind.
    #[test]
    fn log_mode_changes_no_admission_class() {
        let snapshot = ContentSnapshot {
            frame: ContentKind::Video,
            tiles: vec![ContentKind::Video, ContentKind::Text],
            features: Vec::new(),
            cadence_hz: 0.0,
        };
        use ContentClassifierMode as M;
        assert_eq!(
            ContentPolicy::admission_class(M::Log, Some(&snapshot), None),
            None
        );
        assert_eq!(
            ContentPolicy::admission_class(M::Off, Some(&snapshot), None),
            None
        );
        assert_eq!(
            ContentPolicy::admission_class(M::Act, Some(&snapshot), None),
            Some(ContentClass::Motion)
        );
        assert_eq!(ContentPolicy::admission_class(M::Act, None, None), None);
        assert_eq!(
            ContentPolicy::admission_class(M::Act, Some(&snapshot), Some(ContentClass::Keyframe)),
            None,
            "a reset keeps Keyframe"
        );
        assert_eq!(ContentClassifierMode::from_setting("act"), M::Act);
        assert_eq!(ContentClassifierMode::from_setting("loud"), M::Log);
    }

    #[test]
    fn tracker_duty_cadence_and_bounds() {
        let mut tracker = ContentSignalTracker::new(Rect::new(0.0, 0.0, 1000.0, 1000.0));
        let band = [Rect::new(0.0, 0.0, 500.0, 200.0)];
        let mut m = tracker.frame(Some(&band), 60, 0.0);
        assert!(close(m.fraction, 0.1, 1e-9));
        assert!(!m.stable, "one changed frame");
        // 30 changed frames in the second at 60 fps: duty 0.5.
        for i in 1..30 {
            m = tracker.frame(Some(&band), 60, f64::from(i) / 30.0);
        }
        assert!(close(m.duty, 0.5, 0.02));
        assert!(close(m.cadence_hz, 30.0, 1.0));
        assert!(m.stable);
        // A frame with nothing changed, and rects outside the region, count no change.
        m = tracker.frame(Some(&[Rect::new(2000.0, 0.0, 10.0, 10.0)]), 60, 1.0);
        assert_eq!(m.fraction, 0.0);
        // A moving change is not stable.
        m = tracker.frame(Some(&[Rect::new(600.0, 600.0, 100.0, 100.0)]), 60, 1.01);
        assert!(!m.stable);
        // An idle second empties the window.
        m = tracker.idle(60, 2.5);
        assert_eq!(m.duty, 0.0);
    }

    /// The window half of the Swift test; `InputRecencyRecorder` (which maps
    /// injected input events to the recency) is Mac code and stays there.
    #[test]
    fn input_recency_windows() {
        assert_eq!(InputRecency::default(), InputRecency::default());
        let r = InputRecency {
            key_at: Some(10.0),
            scroll_at: Some(10.0),
            relative_at: Some(10.5),
        };
        assert!(r.keyboard_recent(10.29));
        assert!(!r.keyboard_recent(10.31));
        assert!(r.scroll_recent(10.19));
        assert!(!r.scroll_recent(10.21));
        assert!(r.relative_recent(11.49));
        assert!(!r.relative_recent(11.51));
        assert!(!InputRecency::default().keyboard_recent(0.0));
    }

    /// From ContentPolicyTests.swift: one assertion per row of plan F2's table.
    #[test]
    fn policy_table() {
        // text: 4:4:4 preferred, refine on, fps at the ceiling.
        assert_eq!(
            ContentPolicy::settings(ContentKind::Text, 0.0),
            RegionSettings {
                prefers444: true,
                fps_cap: None,
                refine: RefineMode::On,
                sharp_budget_ms: None,
                weight_floor: None,
                fec_floor: None
            }
        );
        // scroll: 4:2:0 fine, refine after the stop.
        assert_eq!(
            ContentPolicy::settings(ContentKind::Scroll, 0.0),
            RegionSettings {
                prefers444: false,
                fps_cap: None,
                refine: RefineMode::AfterStop,
                sharp_budget_ms: None,
                weight_floor: Some(0.35),
                fec_floor: None
            }
        );
        // video: 4:2:0, fps cap 60 when the change cadence is at most 60, no refine, sharp budget 150.
        assert_eq!(
            ContentPolicy::settings(ContentKind::Video, 30.0),
            RegionSettings {
                prefers444: false,
                fps_cap: Some(60),
                refine: RefineMode::Off,
                sharp_budget_ms: Some(150),
                weight_floor: None,
                fec_floor: None
            }
        );
        assert_eq!(
            ContentPolicy::settings(ContentKind::Video, 120.0).fps_cap,
            None,
            "a 120 Hz video keeps the ceiling"
        );
        // static: refine to sharp, then idle.
        assert_eq!(
            ContentPolicy::settings(ContentKind::Static, 0.0).refine,
            RefineMode::ToSharpThenIdle
        );
        // game: 4:2:0, fps at the ceiling, sharp budget 40, no refine bursts, FEC floor 0.10.
        assert_eq!(
            ContentPolicy::settings(ContentKind::Game, 0.0),
            RegionSettings {
                prefers444: false,
                fps_cap: None,
                refine: RefineMode::Off,
                sharp_budget_ms: Some(40),
                weight_floor: Some(0.35),
                fec_floor: Some(0.10)
            }
        );
        // Admission classes of `act`.
        assert_eq!(
            ContentPolicy::admission_class_for(ContentKind::Static),
            ContentClass::Still
        );
        assert_eq!(
            ContentPolicy::admission_class_for(ContentKind::Text),
            ContentClass::Typing
        );
        for kind in [ContentKind::Scroll, ContentKind::Video, ContentKind::Game] {
            assert_eq!(
                ContentPolicy::admission_class_for(kind),
                ContentClass::Motion
            );
        }
        assert!(!ContentPolicy::refine_allowed(ContentKind::Video));
        assert!(ContentPolicy::refine_allowed(ContentKind::Scroll));
        assert_eq!(
            ContentKind::ALL.map(ContentKind::raw),
            [0, 1, 2, 3, 4],
            "StreamMode.content values"
        );
        assert_eq!(ContentKind::from_raw(3), Some(ContentKind::Video));
        assert_eq!(ContentKind::from_raw(5), None);
    }

    /// Not in the Swift suite: the log line format.
    #[test]
    fn log_text_format() {
        let s = signals(|s| {
            s.changed_fraction = 0.1234;
            s.change_duty = 0.5;
            s.lossless_bytes_per_cell = 400.0;
            s.keyboard_recent = true;
        });
        assert_eq!(
            s.log_text(),
            "changed=0.123 duty=0.50 video=0.00 lossless_bpc=400 move=0.00 stable=0 key=1 scroll=0 rel=0"
        );
    }
}
