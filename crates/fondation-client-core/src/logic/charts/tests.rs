//! The cases of `DataVisualsTests.swift`, then cases for the rules without a Swift test.

use super::*;

const HUES: [ChartHue; 9] = [
    ChartHue::Orange,
    ChartHue::Red,
    ChartHue::Teal,
    ChartHue::Purple,
    ChartHue::Mint,
    ChartHue::Green,
    ChartHue::Blue,
    ChartHue::Indigo,
    ChartHue::Graphite,
];

fn english() -> ChartNumberLocale {
    ChartNumberLocale {
        decimal_separator: ".".into(),
        grouping_separator: ",".into(),
        minus_sign: "-".into(),
        minimum_grouping_digits: 1,
        secondary_group: 3,
    }
}

fn daily(values: &[f64]) -> Vec<ChartTrendPoint> {
    let point = |(i, v): (usize, &f64)| ChartTrendPoint {
        date_ms: i as i64 * 86_400_000,
        value: *v,
        low: None,
        high: None,
    };
    values.iter().enumerate().map(point).collect()
}

#[test]
fn ink_reads_on_the_card_in_both_modes() {
    for hue in HUES {
        for (dark, card) in [(false, 0xFFFFFF), (true, 0x1C1C1E)] {
            let ratio = chart_contrast(chart_hue_colors(hue, dark).ink, card);
            assert!(ratio >= 4.5, "{hue:?} {dark} {ratio}");
        }
    }
}

#[test]
fn marks_reach_graphic_contrast_on_the_card() {
    for hue in HUES {
        for (dark, card) in [(false, 0xFFFFFF), (true, 0x1C1C1E)] {
            let ratio = chart_contrast(chart_hue_colors(hue, dark).mark, card);
            assert!(ratio >= 3.0, "{hue:?} {dark} {ratio}");
        }
    }
}

#[test]
fn secondary_text_reads_on_card_and_page() {
    for dark in [false, true] {
        for desktop in [false, true] {
            let s = chart_surface(None, dark, desktop);
            assert!(chart_contrast(s.secondary, s.card) >= 4.5);
            assert!(chart_contrast(s.secondary, s.page) >= 4.5);
        }
    }
}

#[test]
fn contrast_matches_known_values() {
    assert!((chart_contrast(0x000000, 0xFFFFFF) - 21.0).abs() < 0.01);
    assert!((chart_contrast(0x777777, 0xFFFFFF) - 4.48).abs() < 0.02);
}

#[test]
fn surface_follows_the_theme() {
    let theme = ChartThemeColors {
        canvas: 0xFAF9F5,
        grouped_card: 0xF0EEE6,
        sidebar: 0xF5F4ED,
        card_bg: 0xE0E0E0,
        text_strong: 0x111111,
        fg_muted: 0x555555,
    };
    let light = chart_surface(Some(theme.clone()), false, true);
    assert_eq!(light.page, 0xF0EEE6, "the darkest of the three");
    assert_eq!(light.inset, light.page);
    assert_eq!(light.card, 0xFFFFFF, "the card of the theme is too dark");
    let near_white = ChartThemeColors {
        card_bg: 0xFDFDFC,
        ..theme.clone()
    };
    assert_eq!(chart_surface(Some(near_white), false, true).card, 0xFDFDFC);
    let dark = chart_surface(Some(theme), true, false);
    assert_eq!((dark.page, dark.card), (0xFAF9F5, 0xF0EEE6));
    assert_eq!(dark.inset, 0xF1EFE8);
    assert_eq!((dark.primary, dark.secondary), (0x111111, 0x555555));
}

#[test]
fn delta_direction_tone_and_text() {
    let up = chart_delta(110.0, 100.0, Some(true), 0.01, None);
    assert_eq!(up.direction, ChartDeltaDirection::Up);
    assert_eq!(up.tone, ChartDeltaTone::Better);
    assert_eq!(up.percent_text, "+10%");
    assert_eq!(up.spoken, "10 percent higher than usual");
    assert_eq!(up.symbol, "arrow.up.right");

    let rhr = chart_delta(58.0, 61.0, Some(false), 0.01, Some("vs last week".into()));
    assert_eq!(rhr.direction, ChartDeltaDirection::Down);
    assert_eq!(rhr.tone, ChartDeltaTone::Better);
    assert_eq!(rhr.percent_text, "-4.9%");
    assert_eq!(rhr.subtitle.as_deref(), Some("vs last week"));
    assert_eq!(rhr.spoken, "5 percent lower than last week");

    let flat = chart_delta(100.4, 100.0, Some(true), 0.01, Some("vs usual".into()));
    assert_eq!(flat.direction, ChartDeltaDirection::Flat);
    assert_eq!(flat.tone, ChartDeltaTone::Neutral);
    assert_eq!(flat.percent_text, "0%");
    assert_eq!(
        (flat.title.as_str(), flat.subtitle.as_deref()),
        ("Same as", Some("usual"))
    );
    assert_eq!(flat.spoken, "about the same as usual");

    let neutral = chart_delta(80.0, 82.0, None, 0.01, None);
    assert_eq!(neutral.tone, ChartDeltaTone::Neutral);

    let zero = chart_delta(5.0, 0.0, Some(true), 0.01, None);
    assert_eq!(zero.percent, None);
    assert_eq!((zero.percent_text.as_str(), zero.spoken.as_str()), ("", ""));
    assert_eq!(
        chart_delta(105.0, 100.0, None, 0.01, None).percent_text,
        "+5%"
    );
}

#[test]
fn minutes_format() {
    let parts = chart_minutes_parts(452.0);
    assert_eq!(chart_spoken_value(parts), "7 h 32 min");
    assert_eq!(chart_spoken_value(chart_minutes_parts(45.0)), "45 min");
}

#[test]
fn numbers_follow_the_locale() {
    let text = |v, digits, l: &ChartNumberLocale| {
        chart_spoken_value(chart_value_parts(v, digits, None, l.clone()))
    };
    let en = english();
    assert_eq!(text(8412.0, 0, &en), "8,412");
    assert_eq!(text(1_234_567.891, 2, &en), "1,234,567.89");
    assert_eq!(text(81.44, 1, &en), "81.4");
    assert_eq!(
        (text(-0.4, 0, &en), text(-1234.0, 0, &en)),
        ("0".into(), "-1,234".into())
    );
    // Half to even, as `FormatStyle` rounds.
    assert_eq!(
        (text(2.5, 0, &en), text(3.5, 0, &en)),
        ("2".into(), "4".into())
    );
    let polish = ChartNumberLocale {
        decimal_separator: ",".into(),
        grouping_separator: "\u{A0}".into(),
        minimum_grouping_digits: 2,
        ..english()
    };
    assert_eq!(text(8412.5, 1, &polish), "8412,5");
    assert_eq!(text(18412.0, 0, &polish), "18\u{A0}412");
    let indian = ChartNumberLocale {
        secondary_group: 2,
        ..english()
    };
    assert_eq!(text(1_234_567.0, 0, &indian), "12,34,567");
}

#[test]
fn ring_fraction_clamps_and_percent_rounds() {
    assert_eq!(chart_ring_fraction(50.0, 100.0), 0.5);
    assert_eq!(chart_ring_fraction(150.0, 100.0), 1.0);
    assert_eq!(chart_ring_fraction(-3.0, 100.0), 0.0);
    assert_eq!(chart_ring_fraction(10.0, 0.0), 0.0);
    assert_eq!(chart_ring_percent(112.4, 100.0), 112);
}

#[test]
fn ring_layout_fits_inside_the_radius() {
    for count in 1..=3_u32 {
        let l = chart_ring_layout(120.0, count);
        let n = f64::from(count);
        let used = n * l.stroke + (n - 1.0) * l.gap;
        assert!(used <= 60.0 * 0.45, "{count} rings use {used}");
        assert!(l.stroke >= 4.0);
        assert_eq!(l.insets.len(), count as usize);
        assert_eq!(l.insets[0], l.stroke / 2.0);
        assert_eq!(l.center_padding, n * (l.stroke + l.gap) + 4.0);
    }
}

#[test]
fn trend_average_domain_and_highlight() {
    let points = daily(&[10.0, 20.0, 30.0, 40.0, 50.0]);
    assert_eq!(trend_average(&points), Some(30.0));
    assert_eq!(trend_average(&[]), None);
    let (lo, hi) = trend_domain(&points, true, &[80.0]);
    assert!(lo == 0.0 && hi >= 80.0);
    let (lo, _) = trend_domain(&points, false, &[]);
    assert!(lo > 0.0 && lo < 10.0);
    let options = ChartTrendOptions {
        style: ChartTrendStyle::Bar,
        zero_based: None,
        shows_average: true,
        goal: Some(80.0),
        selection_ms: None,
    };
    let trend = chart_trend(points.iter().rev().copied().collect(), options.clone());
    assert_eq!(trend.points, points, "sorted by date");
    assert_eq!((trend.highlighted, trend.selected), (Some(4), None));
    assert_eq!((trend.y_min, trend.y_max), (0.0, 80.0 * 1.12));
    let scrubbed = ChartTrendOptions {
        selection_ms: Some(86_400_000 * 12 / 10),
        ..options
    };
    let trend = chart_trend(points, scrubbed);
    assert_eq!((trend.highlighted, trend.selected), (Some(1), Some(1)));
}

#[test]
fn empty_trend_has_a_unit_domain() {
    assert_eq!(trend_domain(&[], true, &[]), (0.0, 1.0));
}

#[test]
fn average_label_sits_over_the_lowest_run() {
    let points = daily(&[5.0, 9.0, 1.0, 2.0, 8.0, 7.0, 6.0]);
    assert_eq!(average_label_slot(&points, 2), Some(2));
    assert_eq!(average_label_slot(&points, 1), Some(2));
    assert_eq!(average_label_slot(&points, 20), Some(3));
    assert_eq!(average_label_slot(&daily(&[3.0; 4]), 2), Some(0));
    assert_eq!(average_label_slot(&[], 2), None);
    assert_eq!(average_label_span(7, 300.0, 72.0), 2);
    assert_eq!(average_label_span(14, 300.0, 72.0), 4);
    assert_eq!(average_label_span(0, 300.0, 72.0), 1);
    assert_eq!(chart_average_label_slot(points, 300.0, 64.0), Some(2));
}

#[test]
fn time_column_widens_for_twelve_hour_clocks() {
    assert_eq!(
        chart_time_column_width("12:31\u{202F}AM".into(), true),
        70.0
    );
    assert_eq!(chart_time_column_width("23:00".into(), false), 52.0);
    assert_eq!(chart_time_column_width("2:05 PM".into(), false), 70.0);
}

#[test]
fn sparkline_points_span_the_box() {
    let pts = sparkline_points(&[1.0, 2.0, 3.0], 100.0, 40.0, false);
    assert_eq!(pts.len(), 3);
    assert!(pts[0].y > pts[2].y);
    assert!(
        pts.iter()
            .all(|p| (0.0..=100.0).contains(&p.x) && (0.0..=40.0).contains(&p.y))
    );
    let flat = sparkline_points(&[5.0, 5.0], 100.0, 40.0, false);
    assert!(flat.iter().all(|p| (p.y - 20.0).abs() < 0.01));
    assert!(sparkline_points(&[], 10.0, 10.0, true).is_empty());
    // Zero based and flat: at the top.
    assert_eq!(sparkline_points(&[0.0, 0.0], 10.0, 10.0, true)[0].y, 5.0);
}

#[test]
fn sparkline_line_curves_through_midpoints() {
    let at = |x, y| ChartPoint { x, y };
    let pts = [at(0.0, 0.0), at(10.0, 10.0), at(20.0, 0.0)];
    assert_eq!(
        sparkline_line(&pts),
        [
            ChartPathStep::Move { to: pts[0] },
            ChartPathStep::Line { to: at(5.0, 5.0) },
            ChartPathStep::Quad {
                control: pts[1],
                to: at(15.0, 5.0)
            },
            ChartPathStep::Quad {
                control: pts[2],
                to: pts[2]
            },
        ]
    );
    let two = chart_sparkline(
        vec![1.0, f64::NAN, 3.0],
        ChartSparklineStyle::Line,
        100.0,
        40.0,
        None,
    );
    assert_eq!(
        (two.points.len(), two.line.len(), two.area.len()),
        (2, 2, 5)
    );
    let one = chart_sparkline(vec![1.0], ChartSparklineStyle::Line, 100.0, 40.0, None);
    assert_eq!((one.line.len(), one.area.len()), (1, 0));
}

#[test]
fn sparkline_bars_reach_the_bottom() {
    let s = chart_sparkline(vec![2.0, 4.0], ChartSparklineStyle::Bars, 100.0, 40.0, None);
    assert_eq!(s.bars.len(), 2);
    assert!(s.bars.iter().all(|b| (b.y + b.height - 40.0).abs() < 1e-9));
    assert!((s.bars[0].x + s.bars[0].width / 2.0 - 25.0).abs() < 1e-9);
    assert!(!s.bars[0].last && s.bars[1].last);
}

#[test]
fn dial_turns_from_the_bottom_left() {
    let d = chart_dial(0.5, vec![0.5, 2.0], 100.0, 120.0, 10.0);
    assert_eq!(
        (d.radius, d.start_angle, d.fill_sweep),
        (50.0, 135.0, 135.0)
    );
    // The middle of the sweep points straight up.
    let t = &d.ticks[0];
    assert!((t.from.x - 50.0).abs() < 1e-9 && (t.from.y - 17.0).abs() < 1e-9);
    assert!((t.to.y - 3.0).abs() < 1e-9);
    // A tick past the end stays at the end, bottom right.
    assert!(d.ticks[1].to.x > 50.0 && d.ticks[1].to.y > 60.0);
    assert_eq!(d.spoken, "50 percent");
    for bad in [f64::NAN, f64::INFINITY, -1.0] {
        assert_eq!(chart_dial(bad, vec![], 10.0, 10.0, 1.0).fill_sweep, 0.0);
    }
}

#[test]
fn comparison_fractions() {
    let c = chart_comparison_fractions(50.0, 100.0);
    assert_eq!((c.current, c.usual), (0.5, 1.0));
    let z = chart_comparison_fractions(0.0, 0.0);
    assert_eq!((z.current, z.usual), (0.0, 0.0));
}
