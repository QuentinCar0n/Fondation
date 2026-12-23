//! `ProgressArc.swift`, `RingGauge.swift`, `Sparkline.swift` and the time column of
//! `Timeline.swift`: geometry. Angles are degrees, clockwise from the right, y goes down.

use super::values::ULP;

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct ChartPoint {
    pub x: f64,
    pub y: f64,
}

/// One drawing step of a path.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum ChartPathStep {
    Move { to: ChartPoint },
    Line { to: ChartPoint },
    Quad { control: ChartPoint, to: ChartPoint },
    Close,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartSegment {
    pub from: ChartPoint,
    pub to: ChartPoint,
}

/// An open dial: a 270 degree arc with its gap at the bottom.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartDial {
    /// 0 to 1; NaN and infinity give 0.
    pub fraction: f64,
    pub center: ChartPoint,
    pub radius: f64,
    pub start_angle: f64,
    /// Sweep of the whole track.
    pub track_sweep: f64,
    /// Sweep of the filled part; 0 draws nothing.
    pub fill_sweep: f64,
    pub ticks: Vec<ChartSegment>,
    /// Value for a screen reader ("72 percent").
    pub spoken: String,
}

/// Start of the dial and its sweep.
const DIAL_START: f64 = 135.0;
const DIAL_SWEEP: f64 = 270.0;

fn unit(v: f64) -> f64 {
    if v.is_finite() {
        v.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

/// `ProgressArc` in a box: `width` and `height` are those of the arc itself (the view minus half a
/// line on each side). `ticks` are positions from 0 to 1.
#[uniffi::export]
pub fn chart_dial(
    fraction: f64,
    ticks: Vec<f64>,
    width: f64,
    height: f64,
    line_width: f64,
) -> ChartDial {
    let fraction = unit(fraction);
    let radius = width.min(height) / 2.0;
    let center = ChartPoint {
        x: width / 2.0,
        y: height / 2.0,
    };
    let length = line_width + 4.0;
    let ticks = ticks
        .into_iter()
        .map(|at| {
            let a = (DIAL_START + DIAL_SWEEP * at.clamp(0.0, 1.0)).to_radians();
            let on_ray = |r: f64| ChartPoint {
                x: center.x + a.cos() * r,
                y: center.y + a.sin() * r,
            };
            ChartSegment {
                from: on_ray(radius - length / 2.0),
                to: on_ray(radius + length / 2.0),
            }
        })
        .collect();
    ChartDial {
        fraction,
        center,
        radius,
        start_angle: DIAL_START,
        track_sweep: DIAL_SWEEP,
        // The view hides a fill this small (its round cap would still show).
        fill_sweep: if fraction > 0.001 {
            DIAL_SWEEP * fraction
        } else {
            0.0
        },
        ticks,
        spoken: format!("{} percent", (fraction * 100.0).round() as i64),
    }
}

/// `RingMath.fraction`: how much of a ring is drawn. Full over the goal, nothing without a goal.
#[uniffi::export]
pub fn chart_ring_fraction(value: f64, goal: f64) -> f64 {
    if goal > 0.0 && value.is_finite() {
        (value / goal).clamp(0.0, 1.0)
    } else {
        0.0
    }
}

/// `RingMath.percent`: percent of the goal, over 100 above the goal.
#[uniffi::export]
pub fn chart_ring_percent(value: f64, goal: f64) -> i64 {
    if goal > 0.0 {
        (value / goal * 100.0).round() as i64
    } else {
        0
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartRingLayout {
    pub stroke: f64,
    pub gap: f64,
    /// Inset of the middle of each stroke, outermost ring first.
    pub insets: Vec<f64>,
    pub center_padding: f64,
}

/// `RingMath.layout` and the insets of `RingGauge` (which draws three rings at most).
#[uniffi::export]
pub fn chart_ring_layout(diameter: f64, count: u32) -> ChartRingLayout {
    let (stroke, gap) = if count <= 1 {
        ((diameter * 0.1).max(4.0), 0.0)
    } else {
        let n = f64::from(count);
        let band = diameter / 2.0 * 0.42;
        let gap = (band * 0.1).max(2.0);
        (((band - gap * (n - 1.0)) / n).max(4.0), gap)
    };
    ChartRingLayout {
        stroke,
        gap,
        insets: (0..count)
            .map(|i| f64::from(i) * (stroke + gap) + stroke / 2.0)
            .collect(),
        center_padding: f64::from(count) * (stroke + gap) + 4.0,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChartSparklineStyle {
    Line,
    Bars,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct ChartBar {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub corner_radius: f64,
    /// The last bar is drawn in the full color.
    pub last: bool,
}

/// A sparkline laid out in its box: `line` and `area` for a line, `bars` for bars.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartSparkline {
    pub points: Vec<ChartPoint>,
    pub line: Vec<ChartPathStep>,
    pub area: Vec<ChartPathStep>,
    pub bars: Vec<ChartBar>,
}

/// `Sparkline`. `zero_based` defaults to true for bars and false for a line. Values that are not
/// finite are dropped.
#[uniffi::export]
pub fn chart_sparkline(
    values: Vec<f64>,
    style: ChartSparklineStyle,
    width: f64,
    height: f64,
    zero_based: Option<bool>,
) -> ChartSparkline {
    let values: Vec<f64> = values.into_iter().filter(|v| v.is_finite()).collect();
    let bars = style == ChartSparklineStyle::Bars;
    let points = sparkline_points(&values, width, height, zero_based.unwrap_or(bars));
    if bars {
        let slot = width / values.len().max(1) as f64;
        let w = (slot * 0.62).max(1.0);
        let last = points.len().saturating_sub(1);
        let bars = points.iter().enumerate().map(|(i, p)| {
            let h = (height - p.y).max(1.0);
            ChartBar {
                x: p.x - w / 2.0,
                y: (height + p.y) / 2.0 - h / 2.0,
                width: w,
                height: h,
                corner_radius: (slot * 0.3).min(1.5),
                last: i == last,
            }
        });
        ChartSparkline {
            bars: bars.collect(),
            line: Vec::new(),
            area: Vec::new(),
            points,
        }
    } else {
        ChartSparkline {
            line: sparkline_line(&points),
            area: sparkline_area(&points, height),
            bars: Vec::new(),
            points,
        }
    }
}

/// `SparklineMath.points`.
pub(crate) fn sparkline_points(
    values: &[f64],
    width: f64,
    height: f64,
    zero_based: bool,
) -> Vec<ChartPoint> {
    if values.is_empty() || width <= 0.0 || height <= 0.0 {
        return Vec::new();
    }
    let mut lo = values.iter().copied().fold(f64::INFINITY, f64::min);
    let mut hi = values.iter().copied().fold(f64::NEG_INFINITY, f64::max);
    if zero_based {
        lo = lo.min(0.0);
    } else {
        // A small wobble is not stretched to the full height: the span is at least 20 % of the
        // level.
        let min_span = (lo + hi).abs() / 2.0 * 0.2;
        if hi - lo < min_span {
            let mid = (lo + hi) / 2.0;
            lo = mid - min_span / 2.0;
            hi = mid + min_span / 2.0;
        }
    }
    let span = hi - lo;
    let inset = 2.5;
    let h = height - inset * 2.0;
    let n = values.len() as f64;
    let point = |(i, v): (usize, &f64)| {
        let i = i as f64;
        let x = if values.len() == 1 {
            width / 2.0
        } else if zero_based {
            (i + 0.5) * width / n
        } else {
            inset + i * (width - inset * 2.0) / (n - 1.0)
        };
        let t = if span > ULP {
            (v - lo) / span
        } else if zero_based && hi > 0.0 {
            1.0
        } else {
            0.5
        };
        ChartPoint {
            x,
            y: inset + h * (1.0 - t),
        }
    };
    values.iter().enumerate().map(point).collect()
}

/// `SparklineMath.line`: midpoint quadratic curves, no overshoot past the data.
pub(crate) fn sparkline_line(points: &[ChartPoint]) -> Vec<ChartPathStep> {
    let Some(first) = points.first() else {
        return Vec::new();
    };
    let mut path = vec![ChartPathStep::Move { to: *first }];
    if points.len() <= 2 {
        path.extend(points[1..].iter().map(|p| ChartPathStep::Line { to: *p }));
        return path;
    }
    for i in 1..points.len() {
        let (prev, cur) = (points[i - 1], points[i]);
        let mid = ChartPoint {
            x: (prev.x + cur.x) / 2.0,
            y: (prev.y + cur.y) / 2.0,
        };
        path.push(if i == 1 {
            ChartPathStep::Line { to: mid }
        } else {
            ChartPathStep::Quad {
                control: prev,
                to: mid,
            }
        });
        if i == points.len() - 1 {
            path.push(ChartPathStep::Quad {
                control: cur,
                to: cur,
            });
        }
    }
    path
}

/// `SparklineMath.area`: the line closed on the bottom, nothing under two points.
fn sparkline_area(points: &[ChartPoint], height: f64) -> Vec<ChartPathStep> {
    let [first, .., last] = points else {
        return Vec::new();
    };
    let mut path = sparkline_line(points);
    path.push(ChartPathStep::Line {
        to: ChartPoint {
            x: last.x,
            y: height,
        },
    });
    path.push(ChartPathStep::Line {
        to: ChartPoint {
            x: first.x,
            y: height,
        },
    });
    path.push(ChartPathStep::Close);
    path
}

/// `TimelineRowMetrics`: width of the time column of a day timeline before text scaling. A 12 hour
/// locale, or a time that holds a letter, needs the wide column.
#[uniffi::export]
pub fn chart_time_column_width(time: String, twelve_hour_locale: bool) -> f64 {
    if twelve_hour_locale || time.chars().any(char::is_alphabetic) {
        70.0
    } else {
        52.0
    }
}
