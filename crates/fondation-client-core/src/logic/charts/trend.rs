//! `TrendChart.swift`: the arithmetic behind a bar or line trend.

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChartTrendStyle {
    Bar,
    Line,
}

/// One bucket of a trend, with an optional band.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct ChartTrendPoint {
    pub date_ms: i64,
    pub value: f64,
    pub low: Option<f64>,
    pub high: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartTrendOptions {
    pub style: ChartTrendStyle,
    /// Defaults to true for bars, false for a line.
    pub zero_based: Option<bool>,
    /// The Apple default is true.
    pub shows_average: bool,
    pub goal: Option<f64>,
    pub selection_ms: Option<i64>,
}

/// A trend ready to draw.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChartTrend {
    /// Sorted by date.
    pub points: Vec<ChartTrendPoint>,
    pub average: Option<f64>,
    pub y_min: f64,
    pub y_max: f64,
    /// A line draws the low to high rules.
    pub shows_band: bool,
    /// Index of the marked point: the one nearest to the selection, else the latest.
    pub highlighted: Option<u32>,
    /// Index of the selected point; the other bars are dimmed.
    pub selected: Option<u32>,
}

#[uniffi::export]
pub fn chart_trend(points: Vec<ChartTrendPoint>, options: ChartTrendOptions) -> ChartTrend {
    let mut points = points;
    points.sort_by_key(|p| p.date_ms);
    let average = options
        .shows_average
        .then(|| trend_average(&points))
        .flatten();
    let zero_based = options
        .zero_based
        .unwrap_or(options.style == ChartTrendStyle::Bar);
    let extras: Vec<f64> = [options.goal, average].into_iter().flatten().collect();
    let (y_min, y_max) = trend_domain(&points, zero_based, &extras);
    let selected = options.selection_ms.and_then(|d| trend_nearest(&points, d));
    ChartTrend {
        average,
        y_min,
        y_max,
        shows_band: options.style == ChartTrendStyle::Line
            && points
                .iter()
                .any(|p| p.low.is_some() && p.high.is_some() && p.low != p.high),
        highlighted: match options.selection_ms {
            Some(_) => selected,
            None => trend_latest(&points),
        },
        selected,
        points,
    }
}

/// `TrendMath.average`.
pub(crate) fn trend_average(points: &[ChartTrendPoint]) -> Option<f64> {
    if points.is_empty() {
        return None;
    }
    Some(points.iter().map(|p| p.value).sum::<f64>() / points.len() as f64)
}

/// `TrendMath.yDomain`.
pub(crate) fn trend_domain(
    points: &[ChartTrendPoint],
    zero_based: bool,
    extras: &[f64],
) -> (f64, f64) {
    if points.is_empty() && extras.is_empty() {
        return (0.0, 1.0);
    }
    let extras = || extras.iter().copied();
    let highs = points.iter().map(|p| p.high.unwrap_or(p.value));
    let lows = points.iter().map(|p| p.low.unwrap_or(p.value));
    let top = highs.chain(extras()).fold(f64::NEG_INFINITY, f64::max);
    let bottom = lows.chain(extras()).fold(f64::INFINITY, f64::min);
    if zero_based {
        return (0.0, (top * 1.12).max(1.0));
    }
    let span = (top - bottom).max((top.abs() * 0.02).max(1.0));
    ((bottom - span * 0.15).max(0.0), top + span * 0.15)
}

/// `TrendMath.nearest`: the first one on a tie.
fn trend_nearest(points: &[ChartTrendPoint], date_ms: i64) -> Option<u32> {
    let distance = |p: &ChartTrendPoint| p.date_ms.abs_diff(date_ms);
    let (i, _) = points.iter().enumerate().min_by_key(|(_, p)| distance(p))?;
    Some(i as u32)
}

/// The point with the latest date, the first one of them on a tie.
fn trend_latest(points: &[ChartTrendPoint]) -> Option<u32> {
    let last = points.last()?.date_ms;
    Some(points.iter().position(|p| p.date_ms == last)? as u32)
}

/// Where the average label goes for a plot of this width: `TrendMath.averageLabelSpan` then
/// `averageLabelSlot`. `label_width` is the measured width of the label; the chart adds 8.
#[uniffi::export]
pub fn chart_average_label_slot(
    points: Vec<ChartTrendPoint>,
    plot_width: f64,
    label_width: f64,
) -> Option<u32> {
    let span = average_label_span(points.len(), plot_width, label_width + 8.0);
    average_label_slot(&points, span).map(|i| i as u32)
}

pub(crate) fn average_label_span(count: usize, plot_width: f64, label_width: f64) -> usize {
    if count == 0 || plot_width <= 0.0 {
        return 1;
    }
    let covered = (label_width / (plot_width / count as f64)).ceil() as usize;
    covered.max(1).min(count)
}

/// Middle of the run of `span` points whose highest value is the lowest, the leading run on a tie.
pub(crate) fn average_label_slot(points: &[ChartTrendPoint], span: usize) -> Option<usize> {
    if points.is_empty() {
        return None;
    }
    let n = span.max(1).min(points.len());
    let (mut best, mut best_max) = (0, f64::INFINITY);
    for (start, run) in points.windows(n).enumerate() {
        let top = run
            .iter()
            .map(|p| p.high.unwrap_or(p.value))
            .fold(f64::NEG_INFINITY, f64::max);
        if top < best_max {
            (best, best_max) = (start, top);
        }
    }
    Some(best + (n - 1) / 2)
}
