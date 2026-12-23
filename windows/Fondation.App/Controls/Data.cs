using System.Globalization;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Path = Microsoft.UI.Xaml.Shapes.Path;
using uniffi.fondation_client_core;
using Windows.Foundation;
using Windows.System;

namespace Fondation.App.Controls;

/// <summary>The color of a chart, by its token: Hue{name}, and Ink, Wash, Track, Sweep of it.</summary>
public enum Hue { Orange, Red, Teal, Purple, Mint, Green, Blue, Indigo, Graphite, Accent }

/// <summary>Texts, cards and states of the pages of figures (DataVisuals of FondationKit). The arithmetic is the core's.</summary>
internal static class Data
{
    public const double PageMargin = 28, SectionSpacing = 28, GridSpacing = 12, MostWidth = 1040;

    public static string Mark(this Hue hue) => "Hue" + hue;
    public static string Ink(this Hue hue) => "Hue" + hue + "Ink";

    /// <summary>The numbers as this device writes them.</summary>
    public static ChartNumberLocale Locale { get; } = new(
        CultureInfo.CurrentCulture.NumberFormat.NumberDecimalSeparator, CultureInfo.CurrentCulture.NumberFormat.NumberGroupSeparator, CultureInfo.CurrentCulture.NumberFormat.NegativeSign, 1, 3);

    /// <summary>SectionHeader.</summary>
    public static FrameworkElement Section(string title, string subtitle = "", (string Title, Action Run)? action = null) => Kit.Line(8,
        ("*", Kit.Column(2, Kit.Text(title, 15, "DataPrimary", FontWeights.Bold).Heading(2), subtitle.Length == 0 ? null : Kit.Text(subtitle, 10, "DataSecondary"))),
        ("Auto", action is { } a ? SoftButton.Ghost(a.Title, a.Run, size: 11, text: "HueAccentInk").With(b => b.MinHeight = 28) : null)).Pad(4, 0, 4, 0);

    /// <summary>
    /// DataCard: a title in its hue, a time, the content. With <paramref name="open"/> the whole card is a
    /// button. The time goes under the title when the line is too short.
    /// </summary>
    public static FrameworkElement Card(UIElement content, string title = "", AppIcon icon = AppIcon.None, Hue hue = Hue.Accent, string time = "", Action? open = null, double padding = 16)
    {
        FrameworkElement? head = null;
        if (title.Length > 0 || time.Length > 0 || open is not null)
        {
            var name = Kit.Row(6, icon == AppIcon.None ? null : Kit.Icon(icon, 12, hue.Ink()), Kit.Text(title, 11, hue.Ink(), FontWeights.SemiBold).Heading(3));
            var at = time.Length == 0 ? null : Kit.Text(time, 10, "DataSecondary").Digits();
            var words = new WrapRow(6);
            words.Fill([name, at]);
            head = Kit.Line(6, ("*", words), ("Auto", open is null ? null : Kit.Icon(AppIcon.Next, 10, "DataTertiary")));
        }
        var inside = Kit.Column(12, head, content);
        if (open is null) return Kit.Box(inside, "DataCard", "DataHairline", 12, new Thickness(padding), 0.5);
        var b = SoftButton.OfRow(inside, open, radius: 12).Colors("DataCard", "DataHover", "DataHairline").With(c => { c.Padding = new Thickness(padding); c.BorderThickness = new Thickness(0.5); });
        b.RenderTransformOrigin = new Point(0.5, 0.5);
        var scale = new ScaleTransform();
        b.RenderTransform = scale;
        void Press(bool down) { if (!Motion.Reduced) scale.ScaleX = scale.ScaleY = down ? 0.985 : 1; }
        b.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) => Press(true)), true);
        b.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler((_, _) => Press(false)), true);
        b.PointerExited += (_, _) => Press(false);
        return title.Length == 0 ? b : b.Named(title);
    }

    /// <summary>dataInsetSurface: a well in a card.</summary>
    public static Border Inset(UIElement content, double padding = 12) => Kit.Box(content, "DataInset", radius: 10, padding: new Thickness(padding));

    /// <summary>The parts of a figure: "7 h 32 min".</summary>
    public static StackPanel Figure(IEnumerable<ChartValuePart> parts, double size = 17, double unit = 11, string brush = "DataPrimary", bool bold = false) => Kit.Row(3,
        [.. parts.SelectMany(p => new UIElement?[]
        {
            Kit.Text(p.number, size, brush, bold ? FontWeights.Bold : FontWeights.SemiBold).Digits(),
            p.unit is null ? null : Kit.Text(p.unit, unit, "DataSecondary", FontWeights.SemiBold).With(t => t.VerticalAlignment = VerticalAlignment.Bottom).Pad(0, 0, 0, size > 20 ? 4 : 1),
        })]);

    /// <summary>DataCountingValue: counts up to its value when it appears.</summary>
    public static FrameworkElement Counting(double value, Func<double, IReadOnlyList<ChartValuePart>> parts, double size = 17, double unit = 11, string brush = "DataPrimary", bool bold = false)
    {
        var host = new ContentPresenter { HorizontalAlignment = HorizontalAlignment.Left, Content = Figure(parts(value), size, unit, brush, bold) }.Named(Rust.ChartSpokenValue([.. parts(value)]));
        if (Motion.Reduced) return host;
        var done = false;
        Motion.Loop(host, t =>
        {
            if (done) return;
            var p = Math.Min(1, t / 0.8);
            done = p >= 1;
            host.Content = Figure(parts(value * (1 - Math.Pow(1 - p, 3))), size, unit, brush, bold);
        });
        return host;
    }

    /// <summary>DataDeltaLabel: "+12% vs usual".</summary>
    public static FrameworkElement Delta(double current, double usual, bool? higherIsBetter = null, string label = "", Hue? tint = null)
    {
        var d = Rust.ChartDelta(current, usual, higherIsBetter, 0.01, label.Length == 0 ? Texts.Data_VsUsual : label);
        var ink = tint?.Ink() ?? "DataSecondary";
        var icon = d.direction switch { ChartDeltaDirection.Up => AppIcon.UpRight, ChartDeltaDirection.Down => AppIcon.DownRight, _ => AppIcon.GoForward };
        return Kit.Row(4, Kit.Row(2, Kit.Icon(icon, 10, ink), Kit.Text(d.title, 10, ink, FontWeights.SemiBold).Digits()), string.IsNullOrEmpty(d.subtitle) ? null : Kit.Text(d.subtitle, 10, "DataSecondary"))
            .Named(d.spoken);
    }

    public enum TileSize { Hero, Regular, Compact }

    /// <summary>MetricTile: a label, a figure, and how it compares.</summary>
    public static FrameworkElement Tile(string label, double? value, Func<double, IReadOnlyList<ChartValuePart>> parts, TileSize size = TileSize.Regular, UIElement? delta = null, string caption = "", string empty = "")
    {
        var (number, unit) = size switch { TileSize.Hero => (26.0, 11.0), TileSize.Compact => (13.0, 10.0), _ => (17.0, 11.0) };
        return Kit.Column(size == TileSize.Compact ? 2 : 4,
            label.Length == 0 ? null : Kit.Text(label, 10, "DataSecondary"),
            value is { } v ? Counting(v, parts, number, unit, bold: size == TileSize.Hero) : Kit.Text(empty.Length == 0 ? Texts.Data_NoData : empty, size == TileSize.Compact ? 10 : 13, "DataSecondary"),
            value is not null && delta is not null ? delta : caption.Length == 0 ? null : Kit.Text(caption, 10, "DataSecondary"));
    }

    /// <summary>HighlightCard: one sentence, and a small drawing under it.</summary>
    public static FrameworkElement Highlight(string title, AppIcon icon, Hue hue, string sentence, UIElement? visual = null, Action? open = null) =>
        Card(Kit.Column(14, Kit.Text(sentence, 15, "DataPrimary", FontWeights.SemiBold, wrap: true), visual), title, icon, hue, open: open);

    /// <summary>HighlightComparison: this one and the usual one, as two bars.</summary>
    public static FrameworkElement Comparison(Hue hue, double current, string currentText, string currentLabel, double usual, string usualText, string usualLabel)
    {
        var f = Rust.ChartComparisonFractions(current, usual);
        FrameworkElement Bar(double fraction, string text, string label, string ink, SolidColorBrush fill)
        {
            var bar = new Border { Height = 8, CornerRadius = new CornerRadius(4), Background = fill, HorizontalAlignment = HorizontalAlignment.Left };
            var track = new Grid { Children = { bar } };
            track.SizeChanged += (_, e) => bar.Width = Math.Max(8, e.NewSize.Width * fraction);
            return Kit.Column(4, Kit.Row(6, Kit.Text(text, 13, ink, FontWeights.SemiBold).Digits(), Kit.Text(label, 10, "DataSecondary")), track);
        }
        return Kit.Column(10, Bar(f.current, currentText, currentLabel, hue.Ink(), Tokens.Brush(hue.Mark())),
            Bar(f.usual, usualText, usualLabel, "DataPrimary", Tokens.Brush("HueGraphite", Tokens.Dark ? 0.5 : 0.4))).Named($"{currentLabel} {currentText}, {usualLabel} {usualText}");
    }

    /// <summary>DataEmptyState.</summary>
    public static FrameworkElement Empty(string title, string message, AppIcon icon, Hue hue, (string Title, Action Run)? action = null) => new Border
    {
        Padding = new Thickness(20, 28, 20, 28),
        Child = Kit.Column(12,
            new Border { Width = 56, Height = 56, CornerRadius = new CornerRadius(28), Background = Tokens.Brush(hue.Mark() + "Wash"), Child = Kit.Icon(icon, 22, hue.Ink()) },
            Kit.Column(4, Kit.Text(title, 13, "DataPrimary", FontWeights.Bold, wrap: true).With(t => t.TextAlignment = TextAlignment.Center),
                Kit.Text(message, 11, "DataSecondary", wrap: true).With(t => t.TextAlignment = TextAlignment.Center)),
            action is { } a ? SoftButton.Action(a.Title, a.Run, prominent: true).With(b => { b.CornerRadius = new CornerRadius(14); b.HorizontalAlignment = HorizontalAlignment.Center; }) : null),
    };

    /// <summary>DataSkeleton: the shape of a card that loads, crossed by a light.</summary>
    public static FrameworkElement Skeleton(int lines = 2, bool chart = true)
    {
        Border Block(double width, double height) => new() { Width = width, Height = height, CornerRadius = new CornerRadius(6), Background = Tokens.Brush("DataInset"), HorizontalAlignment = double.IsNaN(width) ? HorizontalAlignment.Stretch : HorizontalAlignment.Left };
        var blocks = Kit.Column(10, [Block(90, 12), Block(140, 26), .. Enumerable.Range(0, Math.Max(0, lines - 1)).Select(_ => Block(200, 10)), chart ? Block(double.NaN, 72) : null]);
        var shift = new TranslateTransform();
        var light = new Rectangle { HorizontalAlignment = HorizontalAlignment.Left, RenderTransform = shift, IsHitTestVisible = false };
        var fill = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(1, 0) };
        foreach (var at in new[] { 0.0, 0.5, 1.0 }) fill.GradientStops.Add(new GradientStop { Offset = at });
        light.Fill = fill;
        var box = new Grid { Children = { blocks, light } };
        box.SizeChanged += (_, e) => { light.Width = e.NewSize.Width / 2; box.Clip = new RectangleGeometry { Rect = new Rect(0, 0, e.NewSize.Width, e.NewSize.Height) }; };
        if (Motion.Reduced) light.Shown(false);
        else Motion.Loop(box, t =>
        {
            var c = Tokens.Color("DataSkeletonLight");
            fill.GradientStops[1].Color = c;
            fill.GradientStops[0].Color = fill.GradientStops[2].Color = Windows.UI.Color.FromArgb(0, c.R, c.G, c.B);
            shift.X = -light.ActualWidth + t % 1.4 / 1.4 * (box.ActualWidth + light.ActualWidth);
        });
        return box.Named(Texts.Data_Loading);
    }

    /// <summary>DataErrorState.</summary>
    public static FrameworkElement Error(string message, Action? retry = null) => Kit.Box(Kit.Line(10,
        ("Auto", Kit.Icon(AppIcon.Warning, 13, "DataSecondary")), ("*", Kit.Text(message, 11, "DataPrimary", wrap: true)),
        ("Auto", retry is null ? null : SoftButton.Ghost(Texts.Connection_Retry, retry, size: 11, text: "HueAccentInk").With(b => b.MinHeight = 28))), "DataCard", "DataHairline", 12, new Thickness(16, 8, 16, 8), 0.5);

    /// <summary>TimelineRow: a moment of a day on its rail.</summary>
    public static FrameworkElement Event(string time, string title, string detail = "", Hue hue = Hue.Accent, AppIcon icon = AppIcon.None, bool first = false, bool last = false, UIElement? trailing = null)
    {
        var width = Rust.ChartTimeColumnWidth(time, CultureInfo.CurrentCulture.DateTimeFormat.ShortTimePattern.Contains('t'));
        Border Rail(double height, bool shown) => new() { Width = 2, Height = height, Background = shown ? Tokens.Brush("DataSeparator") : Tokens.Clear, HorizontalAlignment = HorizontalAlignment.Center };
        UIElement dot = icon == AppIcon.None
            ? new Border { Width = 14, Height = 14, CornerRadius = new CornerRadius(7), Background = Tokens.Brush(hue.Mark() + "Wash"), Child = new Ellipse { Width = 8, Height = 8, Fill = Tokens.Brush(hue.Mark()) } }
            : new Border { Width = 22, Height = 22, CornerRadius = new CornerRadius(11), Background = Tokens.Brush(hue.Mark() + "Wash"), Child = Kit.Icon(icon, 11, hue.Ink()) };
        return Kit.Line(12,
            (width.ToString(CultureInfo.InvariantCulture), Kit.Text(time, 10, "DataSecondary").Digits().With(t => { t.HorizontalAlignment = HorizontalAlignment.Right; t.VerticalAlignment = VerticalAlignment.Top; }).Pad(0, 2, 0, 0)),
            ("22", Kit.Stack(0, ("Auto", Rail(4, !first)), ("Auto", dot), ("*", Rail(double.NaN, !last)))),
            ("*", Kit.Column(2, Kit.Text(title, 11, "DataPrimary", FontWeights.SemiBold, wrap: true), detail.Length == 0 ? null : Kit.Text(detail, 10, "DataSecondary", wrap: true)).Pad(0, 0, 0, last ? 0 : 16)),
            ("Auto", trailing));
    }

    internal static PathGeometry Outline(IEnumerable<ChartPathStep> steps)
    {
        var shape = new PathGeometry();
        PathFigure? figure = null;
        static Point P(ChartPoint p) => new(p.x, p.y);
        foreach (var s in steps)
        {
            switch (s)
            {
                case ChartPathStep.Move m: shape.Figures.Add(figure = new PathFigure { StartPoint = P(m.to) }); break;
                case ChartPathStep.Line l: figure?.Segments.Add(new LineSegment { Point = P(l.to) }); break;
                case ChartPathStep.Quad q: figure?.Segments.Add(new QuadraticBezierSegment { Point1 = P(q.control), Point2 = P(q.to) }); break;
                case ChartPathStep.Close: if (figure is not null) figure.IsClosed = true; break;
            }
        }
        return shape;
    }

    /// <summary>From the mark at this opacity down to nothing.</summary>
    internal static LinearGradientBrush Fade(Hue hue, double opacity)
    {
        var c = Tokens.Color(hue.Mark());
        return new LinearGradientBrush
        {
            StartPoint = new Point(0, 0), EndPoint = new Point(0, 1),
            GradientStops =
            {
                new GradientStop { Color = Windows.UI.Color.FromArgb((byte)(opacity * 255), c.R, c.G, c.B), Offset = 0 },
                new GradientStop { Color = Windows.UI.Color.FromArgb(0, c.R, c.G, c.B), Offset = 1 },
            },
        };
    }
}

/// <summary>A drawing made again when its size or the colors change.</summary>
public abstract partial class Drawing : UserControl
{
    private readonly Canvas canvas = new();

    protected Drawing()
    {
        Content = canvas;
        IsTabStop = false;
        SizeChanged += (_, _) => Again();
        this.While(() => { Tokens.Changed += Again; Again(); }, () => Tokens.Changed -= Again);
    }

    protected void Again()
    {
        canvas.Children.Clear();
        if (ActualWidth > 0 && ActualHeight > 0) Draw(canvas.Children, ActualWidth, ActualHeight);
    }

    protected abstract void Draw(UIElementCollection to, double width, double height);

    protected static T At<T>(T element, double x, double y) where T : UIElement
    {
        Canvas.SetLeft(element, x);
        Canvas.SetTop(element, y);
        return element;
    }
}

/// <summary>Sparkline: the way of a figure in a few pixels.</summary>
public sealed partial class Sparkline : Drawing
{
    private readonly List<double> values;
    private readonly Hue hue;
    private readonly bool bars;
    private readonly bool? zeroBased;

    public Sparkline(IEnumerable<double> values, Hue hue, bool bars = false, bool? zeroBased = null, double height = 44)
    {
        (this.values, this.hue, this.bars, this.zeroBased, Height) = ([.. values], hue, bars, zeroBased, height);
        this.Decorative();
    }

    protected override void Draw(UIElementCollection to, double width, double height)
    {
        var s = Rust.ChartSparkline(values, bars ? ChartSparklineStyle.Bars : ChartSparklineStyle.Line, width, height, zeroBased);
        foreach (var b in s.bars)
        {
            to.Add(At(new Rectangle { Width = b.width, Height = Math.Max(0, b.height), RadiusX = b.cornerRadius, RadiusY = b.cornerRadius, Fill = b.last ? Tokens.Brush(hue.Mark()) : Tokens.Brush(hue.Mark(), Tokens.Dark ? 0.78 : 0.55) }, b.x, b.y));
        }
        if (bars || s.points.Count == 0) return;
        to.Add(new Path { Data = Data.Outline(s.area), Fill = Data.Fade(hue, Tokens.Dark ? 0.28 : 0.20) });
        to.Add(new Path { Data = Data.Outline(s.line), Stroke = Tokens.Brush(hue.Mark()), StrokeThickness = 1.75, StrokeLineJoin = PenLineJoin.Round, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round });
        var last = s.points[^1];
        to.Add(At(new Ellipse { Width = 8, Height = 8, Fill = Tokens.Brush(hue.Mark()), Stroke = Tokens.Brush("DataCard"), StrokeThickness = 1.5 }, last.x - 4, last.y - 4));
    }
}

/// <summary>RingGauge: one to three rings, from the outside in; the track always shows.</summary>
public sealed partial class RingGauge : UserControl
{
    public sealed record Ring(string Label, double Value, double Goal, Hue Hue);

    public RingGauge(IReadOnlyList<Ring> rings, double diameter = 120, UIElement? center = null)
    {
        rings = [.. rings.Take(3)];
        var layout = Rust.ChartRingLayout(diameter, (uint)rings.Count);
        var all = new Grid { Width = diameter, Height = diameter };
        for (var i = 0; i < rings.Count; i++)
        {
            var ring = rings[i];
            var size = diameter - 2 * layout.insets[i] + layout.stroke;
            var part = Rust.ChartRingFraction(ring.Value, ring.Goal);
            var around = Math.PI * (size - layout.stroke) / layout.stroke;
            all.Children.Add(new Ellipse { Width = size, Height = size, Stroke = Tokens.Brush(ring.Hue.Mark() + "Track"), StrokeThickness = layout.stroke });
            if (part < 0.001) continue;
            var arc = new Ellipse
            {
                Width = size, Height = size, Stroke = Tokens.Brush(ring.Hue.Mark()), StrokeThickness = layout.stroke, StrokeDashCap = PenLineCap.Round,
                RenderTransformOrigin = new Point(0.5, 0.5), RenderTransform = new RotateTransform { Angle = -90 },
            };
            // The round caps are half a stroke at each end.
            void Fill(double p) => arc.StrokeDashArray = p >= 1 ? null : [Math.Max(0.01, around * p - 1), around * 2];
            var done = Motion.Reduced;
            Fill(done ? part : 0.001);
            if (!done) Motion.Loop(arc, t =>
            {
                if (done) return;
                var p = Math.Min(1, t / 0.9);
                done = p >= 1;
                Fill(part * (1 - Math.Pow(1 - p, 3)));
            });
            all.Children.Add(arc);
        }
        if (center is not null) all.Children.Add(new Border { Padding = new Thickness(layout.centerPadding), Child = center, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center });
        Content = all;
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Left;
        this.Named(string.Join(". ", rings.Select(r => Texts.Data_RingLabel.Fill(("label", r.Label), ("n", Rust.ChartRingPercent(r.Value, r.Goal))))));
    }

    /// <summary>RingGaugeLabeled: one ring with its figure in the middle.</summary>
    public static RingGauge Labeled(Ring ring, string text, string caption = "", double diameter = 96) => new([ring], diameter, Kit.Column(0,
        Kit.Text(text, diameter * 0.24, "DataPrimary", FontWeights.Bold).Digits().With(t => t.HorizontalAlignment = HorizontalAlignment.Center),
        caption.Length == 0 ? null : Kit.Text(caption, Math.Max(10, diameter * 0.1), "DataSecondary", FontWeights.SemiBold).With(t => t.HorizontalAlignment = HorizontalAlignment.Center)));
}

/// <summary>
/// TrendChart: bars or a line over days, an average, a goal, and the point under the pointer. The arrows move
/// it too. The domain, the average and the nearest point are the core's.
/// </summary>
internal sealed partial class TrendChart : Drawing
{
    private readonly List<ChartTrendPoint> points;
    private readonly Hue hue;
    private readonly bool bars, compact;
    private readonly double? goal;
    private readonly Func<double, string> value;
    private long? selected;

    public TrendChart(string title, IEnumerable<ChartTrendPoint> points, Hue hue, bool bars = true, double? goal = null, bool compact = false, double height = 180, Func<double, string>? value = null)
    {
        (this.points, this.hue, this.bars, this.goal, this.compact, Height) = ([.. points], hue, bars, goal, compact, height);
        this.value = value ?? (v => Rust.ChartValueParts(v, 0, null, Data.Locale)[0].number);
        var t = Rust.ChartTrend(this.points, Options());
        this.Named(title + (t.average is { } a ? ". " + Texts.Data_Average.Fill(("value", this.value(a))) : ""));
        if (compact) return;
        IsTabStop = true;
        UseSystemFocusVisuals = true;
        Background = Tokens.Clear;
        PointerMoved += (_, e) => Select(DateAt(e.GetCurrentPoint(this).Position.X));
        PointerExited += (_, _) => Select(null);
        LostFocus += (_, _) => Select(null);
        KeyDown += (_, e) =>
        {
            var by = e.Key switch { VirtualKey.Left => -1, VirtualKey.Right => 1, _ => 0 };
            if (by == 0 || this.points.Count == 0) return;
            var at = selected is { } s ? this.points.FindIndex(p => p.dateMs == s) + by : this.points.Count - 1;
            var point = this.points[Math.Clamp(at, 0, this.points.Count - 1)];
            Select(point.dateMs);
            AutomationProperties.SetItemStatus(this, $"{Day(point.dateMs, true)}, {this.value(point.value)}");
            e.Handled = true;
        };
    }

    private ChartTrendOptions Options() => new(bars ? ChartTrendStyle.Bar : ChartTrendStyle.Line, null, !compact, goal, selected);

    private double Right => compact ? 0 : 40;
    private double Bottom => compact ? 0 : 18;
    private const double Top = 22;

    private long? DateAt(double x)
    {
        if (points.Count == 0) return null;
        var (from, to) = Range();
        return from + (long)((to - from) * Math.Clamp(x / Math.Max(1, ActualWidth - Right), 0, 1));
    }

    private (long From, long To) Range()
    {
        var step = points.Count > 1 ? (points[^1].dateMs - points[0].dateMs) / (points.Count - 1) : 86_400_000;
        return bars ? (points[0].dateMs - step / 2, points[^1].dateMs + step / 2) : (points[0].dateMs, Math.Max(points[0].dateMs + 1, points[^1].dateMs));
    }

    private void Select(long? date)
    {
        var nearest = date is { } d ? points.MinBy(p => Math.Abs(p.dateMs - d))?.dateMs : null;
        if (nearest == selected) return;
        selected = nearest;
        Again();
    }

    private static string Day(long ms, bool weekday = false) =>
        DateTimeOffset.FromUnixTimeMilliseconds(ms).ToLocalTime().ToString(weekday ? "ddd, MMM d" : "MMM d", CultureInfo.GetCultureInfo("en-US"));

    protected override void Draw(UIElementCollection to, double width, double height)
    {
        if (points.Count == 0) return;
        var t = Rust.ChartTrend(points, Options());
        double w = width - Right, top = compact ? 2 : Top, h = height - Bottom - top;
        var (from, until) = Range();
        double X(long ms) => (ms - from) / (double)(until - from) * w;
        double Y(double v) => top + h - (v - t.yMin) / (t.yMax - t.yMin) * h;
        void Rule(double x1, double y1, double x2, double y2, Brush brush, double thick = 1, DoubleCollection? dash = null) =>
            to.Add(new Line { X1 = x1, Y1 = y1, X2 = x2, Y2 = y2, Stroke = brush, StrokeThickness = thick, StrokeDashArray = dash });
        Border Tag(string text, string ink) => Kit.Box(Kit.Text(text, 10, ink, FontWeights.SemiBold).Digits(), "DataCard", radius: 7, padding: new Thickness(4, 0, 4, 0)).With(b => b.Opacity = 0.9);

        if (!compact)
        {
            for (var i = 0; i <= 3; i++)
            {
                var v = t.yMin + (t.yMax - t.yMin) * i / 3;
                Rule(0, Y(v), w, Y(v), Tokens.Brush("DataGrid"), 0.5);
                to.Add(At(Kit.Text(Short(v), 10, "DataSecondary").Digits(), w + 6, Y(v) - 7));
            }
            var labels = Math.Min(5, t.points.Count);
            for (var i = 0; i < labels; i++)
            {
                var p = t.points[labels == 1 ? 0 : i * (t.points.Count - 1) / (labels - 1)];
                to.Add(At(Kit.Text(Day(p.dateMs), 10, "DataSecondary").Digits(), Math.Clamp(X(p.dateMs) - 16, 0, Math.Max(0, w - 34)), height - 14));
            }
        }
        var chosen = t.selected is { } s ? t.points[(int)s] : null;
        if (chosen is not null) Rule(X(chosen.dateMs), top, X(chosen.dateMs), top + h, Tokens.Brush("DataSecondary", 0.35));
        if (bars)
        {
            var wide = Math.Max(1, w / t.points.Count * (compact ? 0.66 : 0.6));
            foreach (var p in t.points)
            {
                var y = Y(Math.Max(t.yMin, p.value));
                var bar = new Border { Width = wide, Height = Math.Max(0, top + h - y), CornerRadius = new CornerRadius(Math.Min(compact ? 2 : 4, wide / 2), Math.Min(compact ? 2 : 4, wide / 2), 0, 0), Background = Tokens.Brush(hue.Mark()) };
                if (chosen is not null && p.dateMs != chosen.dateMs) bar.Opacity = Tokens.Dark ? 0.5 : 0.42;
                to.Add(At(bar, X(p.dateMs) - wide / 2, y));
            }
        }
        else
        {
            if (t.showsBand) foreach (var p in t.points)
            {
                if (p.low is not { } low || p.high is not { } high) continue;
                to.Add(new Line { X1 = X(p.dateMs), X2 = X(p.dateMs), Y1 = Y(low), Y2 = Y(high), Stroke = Tokens.Brush(hue.Mark(), 0.22), StrokeThickness = t.points.Count > 60 ? 2 : 4, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round });
            }
            var at = t.points.Select(p => new Point(X(p.dateMs), Y(p.value))).ToList();
            var line = Smooth(at);
            var area = Smooth(at);
            area.Figures[0].Segments.Add(new LineSegment { Point = new Point(at[^1].X, top + h) });
            area.Figures[0].Segments.Add(new LineSegment { Point = new Point(at[0].X, top + h) });
            to.Add(new Path { Data = area, Fill = Data.Fade(hue, Tokens.Dark ? 0.30 : 0.22) });
            to.Add(new Path { Data = line, Stroke = Tokens.Brush(hue.Mark()), StrokeThickness = compact ? 2 : 2.5, StrokeLineJoin = PenLineJoin.Round, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round });
            if (t.highlighted is { } i)
            {
                double size = compact ? 7 : 10;
                to.Add(At(new Ellipse { Width = size + 4, Height = size + 4, Fill = Tokens.Brush(hue.Mark()), Stroke = Tokens.Brush("DataCard"), StrokeThickness = 2 }, at[(int)i].X - size / 2 - 2, at[(int)i].Y - size / 2 - 2));
            }
        }
        if (compact) return;
        if (t.average is { } average)
        {
            Rule(0, Y(average), w, Y(average), Tokens.Brush("DataSecondary", 0.7), 1, [3, 3]);
            var label = Texts.Data_Avg.Fill(("value", value(average)));
            if (Rust.ChartAverageLabelSlot([.. t.points], w, 70) is { } slot) to.Add(At(Tag(label, "DataSecondary"), Math.Clamp(X(t.points[(int)slot].dateMs) - 35, 0, Math.Max(0, w - 72)), Math.Max(0, Y(average) - 18)));
        }
        if (goal is { } g)
        {
            Rule(0, Y(g), w, Y(g), Tokens.Brush(hue.Ink(), 0.7), 1, [1, 3]);
            to.Add(At(Tag(Texts.Data_Goal.Fill(("value", value(g))), hue.Ink()), Math.Max(0, w - 70), Math.Max(0, Y(g) - 18)));
        }
        if (chosen is null) return;
        var callout = Data.Inset(Kit.Column(1, Kit.Text(Day(chosen.dateMs, true), 10, "DataSecondary", FontWeights.Medium), Kit.Text(value(chosen.value), 11, "DataPrimary", FontWeights.SemiBold).Digits()), 0)
            .With(b => { b.Padding = new Thickness(8, 4, 8, 4); b.CornerRadius = new CornerRadius(8); });
        to.Add(At(callout, Math.Clamp(X(chosen.dateMs) - 40, 0, Math.Max(0, w - 84)), 0));
    }

    /// <summary>"12K".</summary>
    private static string Short(double v) => Math.Abs(v) switch
    {
        >= 1e6 => (v / 1e6).ToString("0.#", CultureInfo.InvariantCulture) + "M",
        >= 1e3 => (v / 1e3).ToString("0.#", CultureInfo.InvariantCulture) + "K",
        >= 10 => v.ToString("0", CultureInfo.InvariantCulture),
        _ => v.ToString("0.#", CultureInfo.InvariantCulture),
    };

    /// <summary>A smooth line that never goes above or below its points (monotone cubic).</summary>
    private static PathGeometry Smooth(List<Point> p)
    {
        var figure = new PathFigure { StartPoint = p[0] };
        var n = p.Count;
        if (n > 1)
        {
            var slope = new double[n - 1];
            for (var i = 0; i < n - 1; i++) slope[i] = (p[i + 1].Y - p[i].Y) / Math.Max(1e-6, p[i + 1].X - p[i].X);
            var m = new double[n];
            (m[0], m[^1]) = (slope[0], slope[^1]);
            for (var i = 1; i < n - 1; i++) m[i] = slope[i - 1] * slope[i] <= 0 ? 0 : 2 * slope[i - 1] * slope[i] / (slope[i - 1] + slope[i]);
            for (var i = 0; i < n - 1; i++)
            {
                var third = (p[i + 1].X - p[i].X) / 3;
                figure.Segments.Add(new BezierSegment
                {
                    Point1 = new Point(p[i].X + third, p[i].Y + m[i] * third), Point2 = new Point(p[i + 1].X - third, p[i + 1].Y - m[i + 1] * third), Point3 = p[i + 1],
                });
            }
        }
        return new PathGeometry { Figures = { figure } };
    }
}
