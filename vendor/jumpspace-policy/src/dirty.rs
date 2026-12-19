//! How the encoder bitrate is split between the tiles (spec 4.4.4), ported
//! from the Mac host's `DirtyWeights.swift`.

use crate::Rect;

/// How the encoder bitrate is split between the tiles (spec 4.4.4). Pure, one
/// per encoder set, fed every complete capture frame.
///
/// The dirty area of each tile (the dirty rects of the frame intersected with
/// the tile rect, in capture pixels) gives the tile's share of the frame's
/// dirty area. The shares are smoothed with an exponential moving average of
/// time constant `time_constant` over the frame times (a gap between frames
/// counts as time, so after a long static pause the next frames weigh more).
/// A frame with nothing dirty pulls the shares back to equal, and so does an
/// idle screen (`decay`, no complete frames: the capture only sends idle
/// ones); missing dirty rects (`None`) mean the whole frame is dirty.
///
/// With 2 tiles each weight stays within `floor..=1 - floor`, so a tile that
/// changes little (a small video window) is never starved, and each tile gets
/// at least `MIN_TILE_BITRATE` (`tile_bitrates`). While the last frame touched
/// both tiles (plan E-A8) the floor is `shared_floor` (0.35): a change across
/// the boundary (a scroll, a window drag) keeps both halves near equal
/// quality. `floor_override` (the content policy's `weight_floor`, mode `act`)
/// replaces both. One tile always weighs 1. Other tile counts (none today)
/// get the smoothed shares as is.
#[derive(Debug, Clone, PartialEq)]
pub struct DirtyWeights {
    tiles: Vec<Rect>,
    time_constant: f64,
    floor: f64,
    shared_floor: f64,
    /// The content policy's floor (`ContentPolicy`, mode `act`); `None`: E-A8's rule.
    pub floor_override: Option<f64>,
    all_touched: bool,
    /// Smoothed dirty area shares, unclamped, sum 1.
    shares: Vec<f64>,
    last_frame_at: Option<f64>,
    /// Per frame scratch (areas, then the target shares), kept for its capacity.
    scratch: Vec<f64>,
}

impl DirtyWeights {
    /// Per tile bitrate floor with 2 tiles (half the total when that is lower).
    pub const MIN_TILE_BITRATE: i64 = 2_000_000;
    pub const DEFAULT_TIME_CONSTANT: f64 = 0.250;
    pub const DEFAULT_FLOOR: f64 = 0.2;
    pub const DEFAULT_SHARED_FLOOR: f64 = 0.35;

    /// The default time constant (250 ms), floor (0.2) and shared floor (0.35).
    pub fn new(tiles: Vec<Rect>) -> Self {
        Self::with_params(
            tiles,
            Self::DEFAULT_TIME_CONSTANT,
            Self::DEFAULT_FLOOR,
            Self::DEFAULT_SHARED_FLOOR,
        )
    }

    pub fn with_params(
        tiles: Vec<Rect>,
        time_constant: f64,
        floor: f64,
        shared_floor: f64,
    ) -> Self {
        let count = tiles.len();
        let mut shares = Vec::with_capacity(count);
        fill_equal(&mut shares, count);
        DirtyWeights {
            tiles,
            time_constant,
            floor,
            shared_floor,
            floor_override: None,
            all_touched: false,
            shares,
            last_frame_at: None,
            scratch: Vec::with_capacity(count),
        }
    }

    pub fn tiles(&self) -> &[Rect] {
        &self.tiles
    }

    pub fn time_constant(&self) -> f64 {
        self.time_constant
    }

    pub fn floor(&self) -> f64 {
        self.floor
    }

    pub fn shared_floor(&self) -> f64 {
        self.shared_floor
    }

    /// The last frame touched every tile (`None` dirty rects: the whole frame).
    pub fn all_touched(&self) -> bool {
        self.all_touched
    }

    /// A complete frame at `time` (seconds) with these dirty rects, `None`
    /// for the whole frame. The first frame only sets the time reference (its
    /// rects are not counted: one frame at 60 to 120 fps).
    pub fn frame(&mut self, dirty: Option<&[Rect]>, time: f64) {
        let mut target = std::mem::take(&mut self.scratch);
        target.clear();
        for tile in &self.tiles {
            let area = match dirty {
                Some(rects) => rects
                    .iter()
                    .fold(0.0, |acc, rect| acc + overlap_area(rect, tile)),
                None => overlap_area(tile, tile),
            };
            target.push(area);
        }
        let total = target.iter().fold(0.0, |acc, a| acc + a);
        self.all_touched = self.tiles.len() > 1 && target.iter().all(|&a| a > 0.0);
        if total > 0.0 {
            for share in &mut target {
                *share /= total;
            }
        } else {
            fill_equal(&mut target, self.tiles.len());
        }
        self.step(&target, time);
        self.scratch = target;
    }

    /// No complete frame since the last one, up to `time` (an idle screen):
    /// the shares move toward equal over the same time constant, as frames
    /// with nothing dirty would. Before any frame it does nothing.
    pub fn decay(&mut self, time: f64) {
        if self.last_frame_at.is_none() {
            return;
        }
        self.all_touched = false;
        let mut target = std::mem::take(&mut self.scratch);
        fill_equal(&mut target, self.tiles.len());
        self.step(&target, time);
        self.scratch = target;
    }

    /// Whether every weight is within `tolerance` of equal.
    pub fn is_equal(&self, tolerance: f64) -> bool {
        let w = self.weights();
        let equal = 1.0 / w.len() as f64;
        w.iter().all(|&x| (x - equal).abs() < tolerance)
    }

    fn step(&mut self, target: &[f64], time: f64) {
        let last = self.last_frame_at;
        self.last_frame_at = Some(last.unwrap_or(time).max(time));
        let Some(last) = last else { return };
        if self.time_constant <= 0.0 || self.tiles.is_empty() {
            return;
        }
        let alpha = 1.0 - (-(time - last).max(0.0) / self.time_constant).exp();
        for (share, &goal) in self.shares.iter_mut().zip(target) {
            *share += alpha * (goal - *share);
        }
    }

    /// `total` split by `weights`, rounded, summing to `total`. With 2 tiles
    /// each gets at least `MIN_TILE_BITRATE`, or half of `total` when lower.
    pub fn tile_bitrates(total: i64, weights: &[f64]) -> Vec<i64> {
        match weights.len() {
            0 => Vec::new(),
            1 => vec![total],
            2 => {
                let floor = Self::MIN_TILE_BITRATE.min(total / 2);
                let top = ((total as f64 * weights[0]).round() as i64)
                    .max(floor)
                    .min(total - floor);
                vec![top, total - top]
            }
            _ => weights
                .iter()
                .map(|w| (total as f64 * w).round() as i64)
                .collect(),
        }
    }

    /// Whether the encoders should move from the `applied` weights (set at
    /// `applied_at`, `None`: never) to `next` at `now`: a weight moved by
    /// `step` or more, and `interval` has passed since the last move.
    pub fn needs_resplit(
        applied: &[f64],
        next: &[f64],
        applied_at: Option<f64>,
        now: f64,
        interval: f64,
        step: f64,
    ) -> bool {
        if applied.len() != next.len() {
            return true;
        }
        let moved = next.iter().zip(applied).any(|(n, a)| (n - a).abs() >= step);
        moved && now - applied_at.unwrap_or(f64::NEG_INFINITY) >= interval
    }

    /// The floor of a tile's weight with 2 tiles now (`floor_override`, else
    /// `shared_floor` while the last frame touched both, else `floor`), at most 0.5.
    pub fn current_floor(&self) -> f64 {
        let rule = if self.all_touched {
            self.floor.max(self.shared_floor)
        } else {
            self.floor
        };
        self.floor_override.unwrap_or(rule).min(0.5)
    }

    /// Bitrate share of each tile: sum 1, equal at start and when nothing is dirty.
    pub fn weights(&self) -> Vec<f64> {
        match self.tiles.len() {
            0 => Vec::new(),
            1 => vec![1.0],
            2 => {
                let floor = self.current_floor();
                let top = self.shares[0].max(floor).min(1.0 - floor);
                vec![top, 1.0 - top]
            }
            _ => self.shares.clone(),
        }
    }

    /// Whether the dirty rects touch each tile (a rect across the boundary
    /// touches both); `None`: every tile.
    pub fn touched(&self, dirty: Option<&[Rect]>) -> Vec<bool> {
        self.tiles
            .iter()
            .map(|tile| match dirty {
                Some(rects) => rects.iter().any(|r| overlap_area(r, tile) > 0.0),
                None => true,
            })
            .collect()
    }
}

/// Area of the overlap of two rects, 0 when they do not overlap.
fn overlap_area(a: &Rect, b: &Rect) -> f64 {
    a.intersection(b).map_or(0.0, |r| r.width * r.height)
}

fn fill_equal(out: &mut Vec<f64>, count: usize) {
    out.clear();
    out.resize(count, 1.0 / count.max(1) as f64);
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The two halves of a 2732x2048 frame (`TileLayout`).
    fn tiles() -> Vec<Rect> {
        vec![
            Rect::new(0.0, 0.0, 2732.0, 1024.0),
            Rect::new(0.0, 1024.0, 2732.0, 1024.0),
        ]
    }
    const INTERVAL: f64 = 1.0 / 120.0;

    fn top() -> Rect {
        tiles()[0]
    }

    fn bottom() -> Rect {
        tiles()[1]
    }

    fn close(a: f64, b: f64, accuracy: f64) -> bool {
        (a - b).abs() <= accuracy
    }

    #[test]
    fn equal_at_start_and_when_nothing_is_dirty() {
        let mut w = DirtyWeights::new(tiles());
        assert_eq!(w.weights(), [0.5, 0.5]);
        for i in 0..60 {
            w.frame(Some(&[]), i as f64 * INTERVAL);
        }
        assert_eq!(w.weights(), [0.5, 0.5]);
        // Back to equal after a burst of changes, once nothing is dirty for a while.
        for i in 0..30 {
            w.frame(Some(&[bottom()]), 1.0 + i as f64 * INTERVAL);
        }
        assert!(w.weights()[1] > 0.7);
        for i in 0..240 {
            w.frame(Some(&[]), 2.0 + i as f64 * INTERVAL);
        }
        assert!(close(w.weights()[0], 0.5, 0.001));
        assert!(close(w.weights()[1], 0.5, 0.001));
        assert_eq!(DirtyWeights::new(vec![top()]).weights(), [1.0]);
    }

    #[test]
    fn bottom_only_changes_move_weight_to_the_bottom_within_the_clamp() {
        let mut w = DirtyWeights::new(tiles());
        // A line of text typed in the bottom half.
        let line = Rect::new(200.0, 1500.0, 900.0, 40.0);
        let mut seen: Vec<Vec<f64>> = Vec::new();
        for i in 1..=30 {
            w.frame(Some(&[line]), i as f64 * 0.250 / 30.0);
            seen.push(w.weights());
        }
        assert!(close(w.weights()[0], 0.2, 0.01));
        assert!(close(w.weights()[1], 0.8, 0.01));
        for weights in seen {
            assert!(close(weights.iter().sum::<f64>(), 1.0, 1e-9));
            let min = weights.iter().copied().fold(f64::INFINITY, f64::min);
            let max = weights.iter().copied().fold(f64::NEG_INFINITY, f64::max);
            assert!(min >= 0.2 - 1e-9);
            assert!(max <= 0.8 + 1e-9);
        }
    }

    #[test]
    fn nil_dirty_rects_means_whole_frame() {
        let mut w = DirtyWeights::new(tiles());
        for i in 0..30 {
            w.frame(Some(&[bottom()]), i as f64 * INTERVAL);
        }
        for i in 0..240 {
            w.frame(None, 1.0 + i as f64 * INTERVAL);
        }
        // The whole frame: shares by tile area (1024 and 1024 rows).
        assert!(close(w.weights()[0], 0.5, 0.001));
        assert_eq!(w.touched(None), [true, true]);
    }

    #[test]
    fn touched_tiles_from_rects() {
        let w = DirtyWeights::new(tiles());
        assert_eq!(w.touched(Some(&[])), [false, false]);
        assert_eq!(
            w.touched(Some(&[Rect::new(0.0, 10.0, 50.0, 50.0)])),
            [true, false]
        );
        assert_eq!(
            w.touched(Some(&[Rect::new(0.0, 1500.0, 50.0, 50.0)])),
            [false, true]
        );
        // Across the boundary at row 1024: both.
        assert_eq!(
            w.touched(Some(&[Rect::new(100.0, 1000.0, 50.0, 50.0)])),
            [true, true]
        );
        // Ending exactly on the boundary: the top only.
        assert_eq!(
            w.touched(Some(&[Rect::new(100.0, 1000.0, 50.0, 24.0)])),
            [true, false]
        );
        assert_eq!(DirtyWeights::new(vec![top()]).touched(Some(&[])), [false]);
    }

    #[test]
    fn smoothing_time_constant() {
        // Both tiles change every frame: the shared floor (E-A8) at 0.2 so the
        // 0.75 target stays inside the clamp.
        let mut w = DirtyWeights::with_params(tiles(), 0.250, 0.2, 0.2);
        // A step from equal shares to a quarter top, three quarters bottom
        // (inside the clamp): 63 % of the way after 250 ms of frames.
        let dirty = [
            Rect::new(0.0, 0.0, 683.0, 1024.0),
            Rect::new(0.0, 1024.0, 2049.0, 1024.0),
        ];
        let fps = 60.0;
        w.frame(Some(&dirty), 0.0);
        for i in 1..=(0.250 * fps) as i32 {
            w.frame(Some(&dirty), i as f64 / fps);
        }
        let reached = (w.weights()[1] - 0.5) / (0.75 - 0.5);
        assert!(close(reached, 1.0 - (-1.0f64).exp(), 0.05));
    }

    #[test]
    fn idle_screen_decays_toward_equal() {
        let mut w = DirtyWeights::new(tiles());
        for i in 0..=30 {
            w.frame(Some(&[bottom()]), i as f64 * INTERVAL);
        }
        assert!(close(w.weights()[1], 0.8, 0.001));
        let last = 30.0 * INTERVAL;
        // No complete frame for 1 s: decay steps every 100 ms from the deferred check.
        for k in 1..=10 {
            w.decay(last + k as f64 * 0.1);
        }
        assert!(close(w.weights()[0], 0.5, 0.05));
        assert!(close(w.weights()[1], 0.5, 0.05));
        assert!(w.is_equal(0.05));
        // One step of 250 ms covers 63 % of the way, like frames with nothing dirty.
        let mut a = DirtyWeights::new(tiles());
        let mut b = a.clone();
        let rects = [
            Rect::new(0.0, 1024.0, 2049.0, 1024.0),
            Rect::new(0.0, 0.0, 683.0, 1024.0),
        ];
        for i in 0..=60 {
            a.frame(Some(&rects), i as f64 * INTERVAL);
            b.frame(Some(&rects), i as f64 * INTERVAL);
        }
        a.decay(0.5 + 0.25);
        b.frame(Some(&[]), 0.5 + 0.25);
        assert!(close(a.weights()[1], b.weights()[1], 1e-12));
        // Before any frame: nothing to decay.
        let mut fresh = DirtyWeights::new(tiles());
        fresh.decay(5.0);
        assert_eq!(fresh.weights(), [0.5, 0.5]);
    }

    /// Plan E-A8: 0.35 while the frame touches both tiles, 0.2 once one tile
    /// alone changes; the content policy's floor replaces both.
    #[test]
    fn weight_floor_rises_when_both_tiles_are_touched() {
        let mut w = DirtyWeights::new(tiles());
        // A small change in the top tile and a large one in the bottom tile, every frame.
        let both = [
            Rect::new(0.0, 0.0, 100.0, 100.0),
            Rect::new(0.0, 1024.0, 2732.0, 1024.0),
        ];
        for i in 0..=60 {
            w.frame(Some(&both), i as f64 * INTERVAL);
        }
        assert!(w.all_touched());
        assert_eq!(w.current_floor(), 0.35);
        assert!(close(w.weights()[0], 0.35, 1e-9));
        assert!(close(w.weights()[1], 0.65, 1e-9));
        // The bottom tile alone: back to the 0.2 floor.
        for i in 61..=120 {
            w.frame(Some(&[bottom()]), i as f64 * INTERVAL);
        }
        assert!(!w.all_touched());
        assert!(close(w.weights()[0], 0.2, 1e-9));
        // Whole frame dirty (None) touches both.
        w.frame(None, 121.0 * INTERVAL);
        assert!(w.all_touched());
        // An idle screen touches nothing.
        w.decay(3.0);
        assert!(!w.all_touched());
        // The content policy's floor wins.
        w.floor_override = Some(0.3);
        assert_eq!(w.current_floor(), 0.3);
        // One tile: no floor applies.
        let mut one = DirtyWeights::new(vec![top()]);
        one.frame(None, 0.0);
        assert!(!one.all_touched());
        assert_eq!(one.weights(), [1.0]);
    }

    #[test]
    fn tile_bitrates_have_a2_mbit_floor_and_sum_to_the_total() {
        assert_eq!(
            DirtyWeights::tile_bitrates(20_000_000, &[0.2, 0.8]),
            [4_000_000, 16_000_000]
        );
        // At the 5 Mbit/s rate floor the weak tile keeps 2 Mbit/s.
        assert_eq!(
            DirtyWeights::tile_bitrates(5_000_000, &[0.2, 0.8]),
            [2_000_000, 3_000_000]
        );
        assert_eq!(
            DirtyWeights::tile_bitrates(5_000_000, &[0.8, 0.2]),
            [3_000_000, 2_000_000]
        );
        // Below 4 Mbit/s: half each.
        assert_eq!(
            DirtyWeights::tile_bitrates(3_000_001, &[0.2, 0.8]),
            [1_500_000, 1_500_001]
        );
        assert_eq!(
            DirtyWeights::tile_bitrates(9_999_999, &[1.0 / 3.0, 2.0 / 3.0])
                .iter()
                .sum::<i64>(),
            9_999_999
        );
        assert_eq!(DirtyWeights::tile_bitrates(7_000_000, &[1.0]), [7_000_000]);
        assert_eq!(
            DirtyWeights::tile_bitrates(7_000_000, &[]),
            Vec::<i64>::new()
        );
    }

    #[test]
    fn resplit_needs_a_step_and_the_interval() {
        let applied = [0.5, 0.5];
        assert!(!DirtyWeights::needs_resplit(
            &applied,
            &[0.495, 0.505],
            Some(0.0),
            1.0,
            0.1,
            0.01
        ));
        assert!(DirtyWeights::needs_resplit(
            &applied,
            &[0.49, 0.51],
            Some(0.0),
            0.1,
            0.1,
            0.01
        ));
        assert!(!DirtyWeights::needs_resplit(
            &applied,
            &[0.3, 0.7],
            Some(0.0),
            0.05,
            0.1,
            0.01
        ));
        assert!(DirtyWeights::needs_resplit(
            &applied,
            &[0.3, 0.7],
            None,
            0.0,
            0.1,
            0.01
        ));
        assert!(DirtyWeights::needs_resplit(
            &[],
            &[0.5, 0.5],
            Some(0.0),
            0.0,
            0.1,
            0.01
        ));
    }
}
