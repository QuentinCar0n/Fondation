using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;

namespace Fondation.App.Controls;

/// <summary>
/// The mark of Fondation, two blades and a facet of light (FondationWorkingMark.swift). Working, each blade
/// turns once around the spine and rests. The other 22 motions of the Swift file have no caller there.
/// </summary>
public sealed partial class FondationMark : UserControl
{
    // In the 100 x 100 space of the drawing: the spine is x = 50, the bounds 35.5, 9, 29 x 82.
    private static readonly Point[] Left = [new(48.4, 9), new(35.5, 65), new(36.6, 72.5), new(48.4, 91)];
    private static readonly Point[] Right = [new(51.6, 9), new(64.5, 65), new(63.4, 72.5), new(51.6, 91)];
    private static readonly Point[] Facet = [new(48.4, 9), new(44.5, 26), new(48.4, 30)];
    private const double Period = 2.6, Turn = 1.25, Stagger = 0.22, Perspective = 0.45;

    private readonly double size;
    private readonly Polygon left, right, facet;

    public FondationMark(double size = 28, string brush = "Fg", bool working = false)
    {
        this.size = size;
        left = Blade(brush, 0.92, 0.50);
        right = Blade(brush, 1.00, 0.72);
        facet = new Polygon { Fill = Tokens.Fixed(0xFFFFFF) };
        Content = new Canvas { Width = size, Height = size, Children = { left, right, facet } };
        IsTabStop = false;
        this.Decorative();
        Draw(0, 0, 1, 1, 0.5);
        if (working) Motion.Loop(this, t =>
        {
            if (Motion.Reduced) return;
            double Angle(double delay) => Ease(Phase(t, delay) * Period / Turn) * 2 * Math.PI;
            double a = Angle(0), b = Angle(Stagger);
            Draw(a, b, Light(a), Light(b), 0.5 * Light(a));
        });
    }

    private static double Light(double angle) => 0.45 + 0.55 * (Math.Cos(angle) > 0 ? Math.Cos(angle) : 0.75 * Math.Abs(Math.Cos(angle)));

    /// <summary>Smootherstep, 0 to 1.</summary>
    internal static double Ease(double x)
    {
        x = Math.Clamp(x, 0, 1);
        return x * x * x * (x * (6 * x - 15) + 10);
    }

    internal static double Phase(double t, double delay)
    {
        var p = (t - delay) % Period;
        return (p < 0 ? p + Period : p) / Period;
    }

    private static Polygon Blade(string brush, double top, double bottom)
    {
        // A gradient follows its token as the brushes do.
        var fill = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(0, 1) };
        void Color()
        {
            var c = Tokens.Color(brush);
            Windows.UI.Color At(double o) => Windows.UI.Color.FromArgb((byte)Math.Round(c.A * o), c.R, c.G, c.B);
            fill.GradientStops.Clear();
            fill.GradientStops.Add(new GradientStop { Color = At(top), Offset = 0 });
            fill.GradientStops.Add(new GradientStop { Color = At(bottom), Offset = 1 });
        }
        Color();
        var blade = new Polygon { Fill = fill };
        return blade.While(() => { Tokens.Changed += Color; Color(); }, () => Tokens.Changed -= Color);
    }

    private void Draw(double a, double b, double lightLeft, double lightRight, double lightFacet)
    {
        Put(left, Left, a);
        Put(right, Right, b);
        Put(facet, Facet, a);
        (left.Opacity, right.Opacity, facet.Opacity) = (lightLeft, lightRight, lightFacet);
    }

    /// <summary>The points turned around the spine and seen in perspective.</summary>
    private void Put(Polygon shape, Point[] points, double angle)
    {
        var scale = Math.Min(size / 29, size / 82);
        var at = new PointCollection();
        foreach (var p in points)
        {
            double x = (p.X - 50) * scale, y = (p.Y - 50) * scale;
            var near = 1 / (1 - x * Math.Sin(angle) * Perspective / size);
            at.Add(new Point(size / 2 + x * Math.Cos(angle) * near, size / 2 + y * near));
        }
        shape.Points = at;
    }
}

/// <summary>A text a band of light crosses (ShimmerText).</summary>
public sealed partial class ShimmerText : UserControl
{
    private readonly TextBlock text;

    public ShimmerText(string words, double size, string basis = "TextMuted", string light = "Fg", double period = 2.4, double width = 0.2,
        Windows.UI.Text.FontWeight? weight = null, bool mono = false)
    {
        text = Kit.Text(words, size, light, weight ?? FontWeights.Medium, mono: mono);
        text.Opacity = 0.9;
        Content = text;
        IsTabStop = false;
        if (Motion.Reduced) return;
        text.Opacity = 1;
        var brush = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(1, 0) };
        var stops = Enumerable.Range(0, 3).Select(_ => new GradientStop()).ToArray();
        foreach (var s in stops) brush.GradientStops.Add(s);
        text.Foreground = brush;
        Motion.Loop(this, t =>
        {
            var center = -0.4 + 1.8 * (t % period / period);
            var (dark, bright) = (Tokens.Color(basis), Tokens.Color(light));
            (stops[0].Color, stops[1].Color, stops[2].Color) = (dark, bright, dark);
            (stops[0].Offset, stops[1].Offset, stops[2].Offset) = (center - width, center, center + width);
        });
    }

    public string Words { get => text.Text; set => text.Text = value; }
}

/// <summary>SpinningDots: a dotted circle that turns once in 2.4 s.</summary>
public sealed partial class SpinningDots : UserControl
{
    public SpinningDots(string brush = "Working", double size = 11)
    {
        var turn = new RotateTransform();
        Content = new Ellipse
        {
            Width = size, Height = size, Stroke = Tokens.Brush(brush), StrokeThickness = 1.6, StrokeDashArray = [0.1, 1.9], StrokeDashCap = PenLineCap.Round,
            RenderTransformOrigin = new Point(0.5, 0.5), RenderTransform = turn,
        };
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Center;
        this.Decorative();
        Motion.Loop(this, t => turn.Angle = t / 2.4 * 360);
    }
}

public enum StepState { Pending, Active, Done }

/// <summary>FStepIndicator: a step of a plan. <c>still</c>: active in a plan nobody works on.</summary>
public sealed partial class StepIndicator : UserControl
{
    public StepIndicator(StepState state, double size = 13, bool still = false)
    {
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Center;
        this.Decorative();
        if (state == StepState.Done) Content = Kit.Icon(AppIcon.CheckCircle, size, "TextDim");
        else if (state == StepState.Pending) Content = new Ellipse
        {
            Width = size - 1.2, Height = size - 1.2, Stroke = Tokens.Brush("TextDim"), StrokeThickness = 1.1, StrokeDashArray = [1.6 / 1.1, 2.2 / 1.1], StrokeDashCap = PenLineCap.Round,
        };
        else if (still) Content = Kit.Icon(AppIcon.More, size, "Fg");
        else Content = Spinner(size - 1.3, 1.3, 0.30, "TextDim", 0.45, "Fg", 360, this);
    }

    /// <summary>A track, and an arc of this part of it that turns.</summary>
    internal static Grid Spinner(double size, double width, double part, string track, double trackOpacity, string arc, double degreesPerSecond, FrameworkElement owner)
    {
        var turn = new RotateTransform { Angle = -90 };
        var line = new Ellipse
        {
            Width = size, Height = size, Stroke = Tokens.Brush(arc), StrokeThickness = width, StrokeDashCap = PenLineCap.Round,
            RenderTransformOrigin = new Point(0.5, 0.5), RenderTransform = turn,
        };
        var around = Math.PI * (size - width) / width;
        line.StrokeDashArray = [around * part, around];
        Motion.Loop(owner, t => turn.Angle = -90 + t * degreesPerSecond);
        return new Grid
        {
            Width = size, Height = size,
            Children = { new Ellipse { Width = size, Height = size, Stroke = Tokens.Brush(track), StrokeThickness = width, Opacity = trackOpacity }, line },
        };
    }
}

/// <summary>
/// The live row at the end of a thread, in one of five styles (AgentThinkingIndicator.swift). <c>style</c> is
/// the one the core resolved: fondation, claude, codex, conductor or minimal.
/// </summary>
public sealed partial class WorkingRow : UserControl
{
    private static readonly string[] Verbs =
    [
        "Thinking", "Pondering", "Musing", "Cogitating", "Percolating", "Brewing", "Mulling", "Noodling", "Simmering", "Synthesizing", "Ruminating",
        "Marinating", "Conjuring", "Tinkering", "Moseying", "Puttering", "Wrangling", "Crafting", "Spelunking", "Finagling", "Hatching", "Ideating",
    ];
    private static readonly string[] Sparks = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"];

    private readonly Func<double, long?> elapsed;
    private readonly Func<int?> tokens;

    /// <param name="elapsed">Seconds since the turn started, from the seconds this row has lived; null: unknown.</param>
    public WorkingRow(string style, int seed, Func<double, long?> elapsed, Func<int?>? tokens = null, double size = 14)
    {
        this.elapsed = elapsed;
        this.tokens = tokens ?? (() => null);
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Left;
        this.Named(Texts.Working_Working);
        Content = style switch { "claude" => Claude(size, seed), "codex" => Codex(size), "conductor" => Conductor(size), "minimal" => Minimal(size), _ => Fondation(size) };
        Tick(this, t => AutomationProperties.SetItemStatus(this, Timer(t)));
    }

    /// <summary>The timer goes on when movements are off: once a second.</summary>
    private static void Tick(FrameworkElement owner, Action<double> draw)
    {
        var from = Environment.TickCount64;
        var clock = owner.DispatcherQueue.CreateTimer();
        clock.Interval = TimeSpan.FromSeconds(1);
        void Go() => draw((Environment.TickCount64 - from) / 1000.0);
        clock.Tick += (_, _) => Go();
        owner.While(() => { Go(); clock.Start(); }, clock.Stop);
    }

    private string Timer(double t) => elapsed(t) is { } s ? Rust.ElapsedTimer(s) : "";

    private TextBlock Clock(double size, string brush, Func<double, string>? text = null)
    {
        var block = Kit.Text("", size, brush).Digits();
        Tick(block, t => block.Text = (text ?? Timer)(t));
        return block;
    }

    private static Grid Slot(UIElement child) => new() { Width = 16, VerticalAlignment = VerticalAlignment.Center, Children = { child } };

    private StackPanel Fondation(double size) => Kit.Row(7, Slot(new FondationMark(size + 4, "Fg", true)),
        new ShimmerText(Texts.Working_Working, size - 0.5), Clock(size - 1.5, "TextDim"));

    private StackPanel Minimal(double size) => Kit.Row(7, Slot(StepIndicator.Spinner(size - 2, 1.6, 0.28, "TextDim", 0.35, "FgMuted", 400, this)),
        Kit.Text(Texts.Working_Working, size - 0.5, "FgMuted"), Clock(size - 1.5, "TextDim"));

    private StackPanel Codex(double size)
    {
        var dot = Kit.Text("•", size, "Fg", FontWeights.SemiBold, mono: true);
        Motion.Loop(dot, t => dot.Opacity = Motion.Reduced ? 1 : 0.35 + 0.65 * (0.5 + 0.5 * Math.Cos(2 * Math.PI * t / 1.6)));
        return Kit.Row(7, Slot(dot), new ShimmerText(Texts.Working_Working, size, period: 2.2, width: 0.18, weight: FontWeights.SemiBold, mono: true),
            Clock(size - 1, "TextDim", t => Timer(t) is { Length: > 0 } s ? Texts.Working_CodexHint.Fill(("timer", s)) : Texts.Working_CodexHintNoTime)
                .With(c => c.FontFamily = Families.Mono));
    }

    private StackPanel Claude(double size, int seed)
    {
        var orange = Tokens.Fixed(0xD97857);
        var spark = Kit.Text("✻", size + 2, "Claude", FontWeights.SemiBold, mono: true).With(s => { s.Foreground = orange; s.IsColorFontEnabled = false; s.FontFamily = new FontFamily("Segoe UI Symbol"); });
        var verb = Kit.Text("", size, "Claude", FontWeights.Medium).With(v => { v.Foreground = orange; v.Opacity = 0.9; });
        Motion.Loop(spark, t =>
        {
            if (!Motion.Reduced) spark.Text = Sparks[(int)(t * 8) % Sparks.Length];
            var next = Verbs[((int)(t / 3.2) + seed) % Verbs.Length] + "…";
            if (verb.Text != next) verb.Text = next;
        });
        var hint = new TextBlock { FontSize = size - 1, Foreground = Tokens.Brush("TextDim"), VerticalAlignment = VerticalAlignment.Center }.Digits();
        Tick(hint, t =>
        {
            var parts = new[] { Timer(t), tokens() is { } n ? $"↑ {(n < 1000 ? n.ToString() : (n / 1000.0).ToString("0.0", System.Globalization.CultureInfo.InvariantCulture) + "k")} tokens" : "" };
            hint.Inlines.Clear();
            hint.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = "(" + string.Join(" · ", parts.Where(p => p.Length > 0).Append("")) });
            hint.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = "esc", FontWeight = FontWeights.SemiBold });
            hint.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = Texts.Working_Interrupt });
        });
        return Kit.Row(8, Slot(spark), verb, hint);
    }

    private Border Conductor(double size)
    {
        const uint indigo = 0x7D73FA, cyan = 0x45C7DB;
        var d = size + 3;
        var orbit = new Canvas { Width = d, Height = d, VerticalAlignment = VerticalAlignment.Center };
        Ellipse Dot(double part, uint color) => new() { Width = d * part, Height = d * part, Fill = Tokens.Fixed(color) };
        void Center(Ellipse e, double x, double y) { Canvas.SetLeft(e, x - e.Width / 2); Canvas.SetTop(e, y - e.Height / 2); }
        var core = Dot(0.26, indigo);
        var dots = Enumerable.Range(0, 3).Select(i => Dot(0.20, i == 0 ? cyan : indigo).With(e => e.Opacity = 0.55 + 0.45 * (3 - i) / 3)).ToArray();
        orbit.Children.Add(core);
        Center(core, d / 2, d / 2);
        foreach (var e in dots) orbit.Children.Add(e);
        var fill = new LinearGradientBrush { StartPoint = new Point(0, 0.5), EndPoint = new Point(1, 0.5), MappingMode = BrushMappingMode.RelativeToBoundingBox };
        foreach (var (c, o, at) in new[] { (indigo, 0.16, 0.0), (cyan, 0.10, 0.5), (indigo, 0.16, 1.0) })
        {
            fill.GradientStops.Add(new GradientStop { Color = Tokens.Rgb(((uint)Math.Round(o * 255) << 24) | c), Offset = at });
        }
        Motion.Loop(orbit, t =>
        {
            var angle = Motion.Reduced ? 0.6 : t * 2.6;
            for (var i = 0; i < 3; i++)
            {
                var a = angle + i * 2 * Math.PI / 3;
                Center(dots[i], d / 2 + Math.Cos(a) * d * 0.34, d / 2 + Math.Sin(a) * d * 0.34 * 0.9);
            }
            var p = Motion.Reduced ? 0.25 : t % 3 / 3;
            (fill.StartPoint, fill.EndPoint) = (new Point(-1 + 2 * p, 0.5), new Point(2 * p, 0.5));
        });
        return new Border
        {
            CornerRadius = new CornerRadius(d), Padding = new Thickness(6, 4, 11, 4), Background = fill, BorderThickness = new Thickness(1), BorderBrush = Tokens.Fixed(cyan, 0.4),
            Child = Kit.Row(7, orbit, Kit.Text(Texts.Working_Working, size - 0.5, "Fg", FontWeights.SemiBold), Clock(size - 1.5, "FgMuted")),
        };
    }

    /// <summary>The same row as a sample: 12 s and more, as many tokens as it takes (WorkingIndicatorPreview).</summary>
    public static WorkingRow Preview(string style)
    {
        long now = 12;
        return new WorkingRow(style, 3, t => now = 12 + (long)t % 48, () => (int)(380 + now * 41), 12.5).With(r => r.Decorative());
    }
}

/// <summary>
/// FondationWorkingStatus and FActivityRow: the mark, the step in words, the timer, and what it works on behind a chevron.
/// </summary>
public sealed partial class ActivityRow : UserControl
{
    public ActivityRow(string label, string detail, Func<double, long?> elapsed, double size = 13)
    {
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Left;
        var clock = Kit.Text("", size - 1, "TextDim").Digits();
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromSeconds(1);
        var from = Environment.TickCount64;
        void Say() => clock.Text = elapsed((Environment.TickCount64 - from) / 1000.0) is { } s ? Rust.ElapsedTimer(s) : "";
        timer.Tick += (_, _) => Say();
        this.While(() => { Say(); timer.Start(); }, timer.Stop);
        var line = Kit.Row(8, new Grid { Width = 16, Children = { new FondationMark(size + 3, "TextMuted", true) } }, new ShimmerText(label, size), clock);
        if (detail.Length == 0) Content = line;
        else
        {
            var chevron = Kit.Icon(AppIcon.Next, 9, "TextDim");
            var body = Kit.Text(detail, size - 1.5, "TextDim", wrap: true, mono: true).With(t => { t.MaxLines = 3; t.IsTextSelectionEnabled = true; }).Pad(23, 3, 0, 0).Shown(false);
            line.Children.Add(chevron);
            var head = new SoftButton { Content = line, HoverFill = Tokens.Clear, CornerRadius = new CornerRadius(4) }.Named(label).State(Texts.Setting_Collapsed);
            head.Does(() =>
            {
                var open = body.Visibility == Visibility.Collapsed;
                body.Shown(open);
                Motion.Turn(chevron, open ? 90 : 0);
                head.State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
            });
            Content = Kit.Column(0, head, body);
        }
        this.Named(label);
        Motion.FadeIn(this);
    }
}

/// <summary>FInlineNotice: a small capsule between two messages; its text opens under it.</summary>
public sealed partial class NoticeChip : UserControl
{
    public NoticeChip(string label, string body = "", bool warning = false)
    {
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Left;
        var chevron = body.Length == 0 ? null : Kit.Icon(AppIcon.Expand, 9, "TextDim");
        var icon = Kit.Icon(warning ? AppIcon.Warning : AppIcon.Info, 11, warning ? "ToneWarning" : "TextDim").With(i => i.Opacity = warning ? 0.85 : 1);
        var chip = new SoftButton
        {
            Padding = new Thickness(9, 4, 9, 4), CornerRadius = new CornerRadius(14), Content = Kit.Row(6, icon, Kit.Text(label, 12.5, "TextMuted"), chevron), IsHitTestVisible = body.Length > 0,
            IsTabStop = body.Length > 0,
        }.Colors("Fg04", "Fg04", "Hairline").Named(label);
        if (chevron is null) { Content = chip; return; }
        var text = Kit.Text(body, 12.5, "TextMuted", wrap: true).With(t => t.IsTextSelectionEnabled = true).Pad(26, 4, 8, 0).Shown(false);
        chip.State(Texts.Setting_Collapsed).Does(() =>
        {
            var open = text.Visibility == Visibility.Collapsed;
            text.Shown(open);
            if (open) Motion.FadeIn(text);
            Motion.Turn(chevron, open ? 180 : 0);
            chip.State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        });
        Content = Kit.Column(0, chip, text);
    }
}

/// <summary>WorkedForRow: "Worked for 3m 5s", and the steps behind it.</summary>
public sealed partial class WorkedForRow : UserControl
{
    public WorkedForRow(string label, Func<IEnumerable<UIElement>> steps, bool open = false, Action<bool>? toggled = null)
    {
        IsTabStop = false;
        var chevron = Kit.Icon(AppIcon.Next, 10, "TextDim");
        var body = new Border
        {
            BorderBrush = Tokens.Brush("Divider"), BorderThickness = new Thickness(1, 0, 0, 0), Padding = new Thickness(11, 4, 0, 4),
            Child = new StackPanel { Spacing = 10 }.Named(Texts.Fold_ToolCalls),
        }.Shown(false);
        var head = new SoftButton
        {
            Padding = new Thickness(0, 6, 0, 6), HoverFill = Tokens.Clear, CornerRadius = new CornerRadius(4), Content = Kit.Row(6, Kit.Text(label, 13, "TextMuted"), chevron),
        }.Named(label);
        void Show(bool on)
        {
            open = on;
            var list = (StackPanel)body.Child;
            // Made when it opens: most folds never do.
            if (on && list.Children.Count == 0) list.Fill(steps());
            body.Shown(on);
            Motion.Turn(chevron, on ? 90 : 0);
            head.State(on ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        }
        head.Does(() => { Show(!open); toggled?.Invoke(open); });
        Show(open);
        Content = Kit.Column(0, head, body);
    }

    /// <summary>The words of the row. <c>codex</c>: with the Codex theme.</summary>
    public static string Label(bool running, long ms, bool codex = false, bool bot = false)
    {
        if (bot) return running ? Texts.Working_Working : Texts.Fold_Worked;
        return (running ? codex ? Texts.Fold_WorkingCodex : Texts.Fold_WorkingFor : Texts.Fold_WorkedFor).Fill(("duration", Rust.FormatDuration(ms)));
    }
}
