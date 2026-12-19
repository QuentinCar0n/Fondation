//! Video packets shared by the Simulators stream (`fondation-remote` `sim_stream.rs`) and
//! Jumpspace (`desktop/`): the helper packet format, viewer requests and how they combine, the
//! Devices wall bitrate split, and the Jumpspace encoder rules they both use
//! (`jumpspace-policy`, vendored). Pure: no I/O, no runtime (plan task 5.1).

use std::time::{Duration, Instant};

use bytes::Bytes;
pub use jumpspace_policy::Rect;
pub use jumpspace_policy::dirty::DirtyWeights;
pub use jumpspace_policy::stream::{KeyframeDecision, KeyframePolicy};

/// A frame that waited longer than this is dropped: live video never queues up latency.
pub const STALE: Duration = Duration::from_millis(250);

/// One packet from the helper, stamped when it arrived.
#[derive(Clone, Debug)]
pub struct Packet {
    pub kind: u8,
    pub data: Bytes,
    pub at: Instant,
}

impl Packet {
    pub fn is_key(&self) -> bool {
        self.kind == 2 && self.data.first().is_some_and(|f| f & 1 == 1)
    }
}

/// Splits the helper's stdout into packets: `[u8 kind][u32 big-endian length][payload]`
/// (pure, unit-tested). Returns the packets and how many bytes it consumed.
pub fn split_packets(buf: &[u8]) -> (Vec<(u8, &[u8])>, usize) {
    let mut out = Vec::new();
    let mut i = 0;
    while buf.len() >= i + 5 {
        let len = u32::from_be_bytes([buf[i + 1], buf[i + 2], buf[i + 3], buf[i + 4]]) as usize;
        if buf.len() < i + 5 + len {
            break;
        }
        out.push((buf[i], &buf[i + 5..i + 5 + len]));
        i += 5 + len;
    }
    (out, i)
}

/// Bitrate after a lag (down to 60 %) or a calm period (up 15 %, capped by the target)
/// (pure, unit-tested).
pub fn adapt_bitrate(current: u64, target: u64, lagged: bool) -> u64 {
    if lagged {
        (current * 6 / 10).max(400_000)
    } else {
        (current * 115 / 100).min(target)
    }
}

/// Lowest bitrate the helper encodes at.
pub const MIN_BITRATE: u64 = 400_000;

/// What one viewer asks of the encoder.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Want {
    pub fps: u64,
    pub bitrate: u64,
    pub scale: f64,
    /// A tile of the Devices wall (or a jump bar preview): its bitrate is the device's share of
    /// the wall budget, not its own request.
    pub tile: bool,
}

impl Want {
    /// A viewer's request, clamped to what the helper accepts (pure, unit-tested).
    pub fn clamped(fps: Option<u64>, bitrate: Option<u64>, scale: Option<f64>, tile: bool) -> Want {
        Want {
            fps: fps.unwrap_or(60).clamp(5, 60),
            bitrate: bitrate.unwrap_or(6_000_000).clamp(MIN_BITRATE, 20_000_000),
            scale: scale.unwrap_or(1.0).clamp(0.25, 1.0),
            tile,
        }
    }
}

/// The encoder settings for every viewer at once: the highest frame rate, bitrate and size any
/// of them asked for (pure, unit-tested). A tile asks for `wall_share` when the wall assigned
/// one. `None` without viewers.
pub fn combine_wants<'a>(
    wants: impl IntoIterator<Item = &'a Want>,
    wall_share: Option<u64>,
) -> Option<Want> {
    wants
        .into_iter()
        .map(|w| Want {
            bitrate: match (w.tile, wall_share) {
                (true, Some(b)) => b,
                _ => w.bitrate,
            },
            ..*w
        })
        .reduce(|a, b| Want {
            fps: a.fps.max(b.fps),
            bitrate: a.bitrate.max(b.bitrate),
            scale: a.scale.max(b.scale),
            tile: a.tile && b.tile,
        })
}

// ── Devices wall: Jumpspace's tile bitrate split, one tile per device ──

/// Seconds between two moves of the wall shares, and the smallest move worth one.
const RESPLIT_INTERVAL: f64 = 0.5;
const RESPLIT_STEP: f64 = 0.05;

/// The Devices wall seen as a Jumpspace canvas (pure, unit-tested). Device `i` is the tile
/// `(i, 0, 1, 1)`; each frame a device sends is a canvas frame whose only dirty rect is its
/// tile. `DirtyWeights` smooths the shares (250 ms), keeps a floor with two devices and drifts
/// back to equal when the wall is still.
pub struct WallSplit {
    ids: Vec<String>,
    tiles: Vec<Rect>,
    weights: DirtyWeights,
    applied: Vec<f64>,
    applied_at: Option<f64>,
    last_frame: Option<f64>,
    /// Each device's previous frame: an isolated frame is a refresh, not activity.
    previous: Vec<Option<f64>>,
}

/// A device frame counts as activity only within this many seconds of its previous one. A still
/// simulator sends a lone refresh every second or two; Jumpspace's `DirtyWeights` expects a
/// continuous capture and would read each lone frame as the whole wall changing.
const ACTIVE_GAP: f64 = 0.25;

impl WallSplit {
    pub fn new(ids: Vec<String>) -> Self {
        let ids_len = ids.len();
        let tiles: Vec<Rect> = (0..ids.len())
            .map(|i| Rect::new(i as f64, 0.0, 1.0, 1.0))
            .collect();
        WallSplit {
            weights: DirtyWeights::new(tiles.clone()),
            tiles,
            ids,
            applied: Vec::new(),
            applied_at: None,
            last_frame: None,
            previous: vec![None; ids_len],
        }
    }

    pub fn ids(&self) -> &[String] {
        &self.ids
    }

    /// A frame from device `id` at `t` seconds.
    pub fn frame(&mut self, id: &str, t: f64) {
        if let Some(i) = self.ids.iter().position(|d| d == id) {
            let previous = self.previous[i].replace(t);
            if previous.is_some_and(|p| t - p <= ACTIVE_GAP) {
                self.weights.frame(Some(&self.tiles[i..=i]), t);
                self.last_frame = Some(t);
            }
        }
    }

    /// Called about ten times a second. Returns each device's bitrate when the shares moved
    /// enough to move the encoders (Jumpspace's `needs_resplit`).
    pub fn tick(&mut self, t: f64, budget: u64) -> Option<Vec<(String, u64)>> {
        if self.last_frame.is_none_or(|f| t - f > 0.1) {
            self.weights.decay(t);
        }
        let w = self.weights.weights();
        if !DirtyWeights::needs_resplit(
            &self.applied,
            &w,
            self.applied_at,
            t,
            RESPLIT_INTERVAL,
            RESPLIT_STEP,
        ) {
            return None;
        }
        let split = wall_bitrates(budget, &w);
        self.applied = w;
        self.applied_at = Some(t);
        Some(self.ids.iter().cloned().zip(split).collect())
    }
}

/// `budget` split by `weights`, each device at least [`MIN_BITRATE`] (pure, unit-tested).
/// Jumpspace's own `tile_bitrates` floor (2 Mbit/s per screen half) is too high for phone tiles.
pub fn wall_bitrates(budget: u64, weights: &[f64]) -> Vec<u64> {
    weights
        .iter()
        .map(|w| {
            ((budget as f64 * w.clamp(0.0, 1.0)).round() as u64).clamp(MIN_BITRATE, 20_000_000)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_packets_and_keeps_partial_tail() {
        let mut b = vec![2, 0, 0, 0, 3, 1, 2, 3, 3, 0, 0, 0, 2, b'o'];
        let (p, used) = split_packets(&b);
        assert_eq!(p, vec![(2u8, &[1u8, 2, 3][..])]);
        assert_eq!(used, 8);
        b.push(b'k');
        let (p, used) = split_packets(&b);
        assert_eq!(p.len(), 2);
        assert_eq!(p[1], (3u8, &b"ok"[..]));
        assert_eq!(used, b.len());
    }

    #[test]
    fn keyframe_flag() {
        let k = Packet {
            kind: 2,
            data: Bytes::from_static(&[1, 0]),
            at: Instant::now(),
        };
        let d = Packet {
            kind: 2,
            data: Bytes::from_static(&[0, 0]),
            at: Instant::now(),
        };
        assert!(k.is_key());
        assert!(!d.is_key());
    }

    #[test]
    fn bitrate_backs_off_and_recovers() {
        assert_eq!(adapt_bitrate(6_000_000, 6_000_000, true), 3_600_000);
        assert_eq!(adapt_bitrate(500_000, 6_000_000, true), 400_000);
        assert_eq!(adapt_bitrate(3_600_000, 6_000_000, false), 4_140_000);
        assert_eq!(adapt_bitrate(5_900_000, 6_000_000, false), 6_000_000);
    }

    #[test]
    fn viewer_requests_are_clamped() {
        let w = Want::clamped(None, None, None, false);
        assert_eq!((w.fps, w.bitrate, w.scale), (60, 6_000_000, 1.0));
        let w = Want::clamped(Some(1), Some(10), Some(0.01), true);
        assert_eq!((w.fps, w.bitrate, w.scale), (5, 400_000, 0.25));
        let w = Want::clamped(Some(240), Some(99_000_000), Some(3.0), false);
        assert_eq!((w.fps, w.bitrate, w.scale), (60, 20_000_000, 1.0));
    }

    #[test]
    fn encoder_follows_the_most_demanding_viewer() {
        assert_eq!(combine_wants(&[], None), None);
        let tile = Want::clamped(Some(12), Some(900_000), Some(0.35), true);
        let focus = Want::clamped(Some(60), Some(8_000_000), Some(0.75), false);
        let relay = Want::clamped(Some(30), Some(1_500_000), Some(0.5), false);
        assert_eq!(combine_wants(&[tile], None), Some(tile));
        let all = combine_wants(&[tile, focus, relay], None).unwrap();
        assert_eq!((all.fps, all.bitrate, all.scale), (60, 8_000_000, 0.75));
        // The focused view leaves: the encoder drops back to what the others need.
        let rest = combine_wants(&[tile, relay], None).unwrap();
        assert_eq!((rest.fps, rest.bitrate, rest.scale), (30, 1_500_000, 0.5));
    }

    #[test]
    fn a_tile_takes_its_wall_share_but_never_lowers_a_focused_view() {
        let tile = Want::clamped(Some(15), Some(1_200_000), Some(0.35), true);
        let focus = Want::clamped(Some(60), Some(8_000_000), Some(0.75), false);
        assert_eq!(
            combine_wants(&[tile], Some(2_000_000)).unwrap().bitrate,
            2_000_000
        );
        assert_eq!(
            combine_wants(&[tile], Some(500_000)).unwrap().bitrate,
            500_000
        );
        let both = combine_wants(&[tile, focus], Some(500_000)).unwrap();
        assert_eq!((both.bitrate, both.fps, both.tile), (8_000_000, 60, false));
    }

    #[test]
    fn wall_bitrates_follow_the_weights_with_a_floor() {
        assert_eq!(
            wall_bitrates(3_000_000, &[0.5, 0.3, 0.2]),
            vec![1_500_000, 900_000, 600_000]
        );
        assert_eq!(
            wall_bitrates(3_000_000, &[0.98, 0.01, 0.01])[1],
            MIN_BITRATE
        );
        assert!(wall_bitrates(1_000_000, &[]).is_empty());
    }

    #[test]
    fn the_animating_device_gets_the_bits_and_a_still_wall_evens_out() {
        let ids = vec!["a".to_string(), "b".to_string(), "c".to_string()];
        let mut wall = WallSplit::new(ids);
        let budget = 3_600_000;
        // Equal at start.
        let first = wall.tick(0.0, budget).unwrap();
        assert!(first.iter().all(|(_, b)| *b == 1_200_000));
        // Device "a" animates at 15 fps for 2 s, the others are still.
        let mut t = 0.0;
        let mut last = None;
        while t < 2.0 {
            t += 1.0 / 15.0;
            wall.frame("a", t);
            if let Some(s) = wall.tick(t, budget) {
                last = Some(s);
            }
        }
        let split = last.expect("shares moved");
        assert_eq!(split[0].0, "a");
        assert!(split[0].1 > 3_000_000, "{split:?}");
        assert_eq!(split[1].1, MIN_BITRATE);
        // Everything still for 3 s: back toward equal.
        let mut back = None;
        while t < 5.0 {
            t += 0.1;
            if let Some(s) = wall.tick(t, budget) {
                back = Some(s);
            }
        }
        let back = back.expect("shares moved back");
        assert!(
            back.iter()
                .all(|(_, b)| (1_000_000..=1_400_000).contains(b)),
            "{back:?}"
        );
        // Unknown devices are ignored.
        wall.frame("zz", t);
    }

    #[test]
    fn lone_refresh_frames_of_still_devices_do_not_move_the_split() {
        let mut wall = WallSplit::new(vec!["a".into(), "b".into()]);
        let budget = 2_400_000;
        assert!(wall.tick(0.0, budget).is_some());
        // Each still device sends a lone refresh every 2 s, out of step.
        let mut t: f64 = 0.0;
        while t < 10.0 {
            t += 0.1;
            let step = (t * 10.0).round() as i64;
            if step % 20 == 0 {
                wall.frame("a", t);
            }
            if step % 20 == 10 {
                wall.frame("b", t);
            }
            if let Some(s) = wall.tick(t, budget) {
                panic!("shares moved on refresh frames: {s:?}");
            }
        }
    }

    #[test]
    fn keyframe_requests_from_many_viewers_coalesce() {
        // Jumpspace's rule, as the hub drives it: a burst of requests forces one keyframe.
        let mut p = KeyframePolicy::new();
        let mut forced = 0;
        for i in 0..10 {
            let now = 1.0 + i as f64 * 0.01;
            if matches!(
                p.request(now, 0, Some(now), 1.0 / 60.0, false),
                KeyframeDecision::Force { .. }
            ) {
                forced += 1;
            }
        }
        assert_eq!(forced, 1);
        // The owed request is served at the window end unless a keyframe went out.
        assert!(p.due(1.2, 0));
    }
}
