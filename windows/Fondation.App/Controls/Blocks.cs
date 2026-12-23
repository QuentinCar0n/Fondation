using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Shapes;
using Path = Microsoft.UI.Xaml.Shapes.Path;
using Windows.ApplicationModel.DataTransfer;

namespace Fondation.App.Controls;

/// <summary>FPill: a small capsule in the color of its tone; floating over content it takes Acrylic.</summary>
public sealed partial class Pill : UserControl
{
    public Pill(string text, Tone tone = Tone.Neutral, AppIcon icon = AppIcon.None, bool floating = false)
    {
        var ink = tone.Token();
        var pill = new Border
        {
            MinHeight = 18, CornerRadius = new CornerRadius(9), Padding = new Thickness(8, 0, 8, 0), HorizontalAlignment = HorizontalAlignment.Left,
            Background = Tokens.Brush(ink, floating ? tone == Tone.Neutral ? 0 : 0.18 : tone == Tone.Neutral ? 0.14 : 0.16),
            Child = Kit.Row(4, icon == AppIcon.None ? null : Kit.Icon(icon, 11, ink), Kit.Text(text, 11, ink, FontWeights.Medium)),
        };
        Content = floating ? new Border { CornerRadius = new CornerRadius(9), Background = Glass.Brush(), HorizontalAlignment = HorizontalAlignment.Left, Child = pill } : pill;
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Center;
        this.Named(text);
    }
}

/// <summary>What floats over content (GlassSurface.swift): Acrylic, as opaque as the setting says.</summary>
public static class Glass
{
    private static readonly Dictionary<string, AcrylicBrush> Brushes = [];
    private static double opacity = 80;

    static Glass() => Tokens.Changed += Follow;

    /// <summary>40 to 100 percent, 80 at first: <c>pref.appearance.glassOpacity</c>.</summary>
    public static double Opacity
    {
        get => opacity;
        set { opacity = value; Follow(); }
    }

    /// <summary>One brush for each tint, that follows the token and the setting.</summary>
    public static Brush Brush(string tint = "GlassTint")
    {
        if (Brushes.TryGetValue(tint, out var brush)) return brush;
        Brushes[tint] = brush = new AcrylicBrush();
        Follow();
        return brush;
    }

    private static void Follow()
    {
        foreach (var (tint, brush) in Brushes)
        {
            brush.TintColor = brush.FallbackColor = Tokens.Color(tint);
            // Clear glass under 60, regular to 80, then a backing that closes: 0.9 at 100.
            brush.TintOpacity = opacity < 60 ? 0.35 : opacity <= 80 ? 0.62 : 0.62 + (opacity - 80) / 20 * 0.28;
        }
    }

    /// <summary>
    /// The surface of the composer: Acrylic, a light line at the top, a border, a shadow
    /// (frostedComposerSurface).
    /// </summary>
    public static Border Composer(UIElement child, double radius = 16) => new Border
    {
        Background = Brush("NewComposerBg"), BorderBrush = Tokens.Brush("GlassBorder"), BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(radius), Child = child,
    }.With(b => Motion.Shadow(b, 24));
}

/// <summary>FEmptyState, DataEmptyState, AUEmptyState: a mark, a title, a sentence, up to two buttons.</summary>
public sealed partial class EmptyState : UserControl
{
    public EmptyState(string title, string message = "", AppIcon icon = AppIcon.None, UIElement? visual = null,
        (string Title, Action Run)? action = null, (string Title, Action Run)? secondary = null, double titleSize = 17)
    {
        var buttons = Kit.Row(8, secondary is { } s ? SoftButton.Action(s.Title, s.Run, icon: AppIcon.Clear) : null, action is { } a ? SoftButton.Action(a.Title, a.Run) : null);
        buttons.HorizontalAlignment = HorizontalAlignment.Center;
        Content = Kit.Column(0,
            visual ?? (icon == AppIcon.None ? null : Kit.Icon(icon, 36, "TextMuted")),
            Kit.Text(title, titleSize, "Fg", FontWeights.SemiBold, wrap: true).Pad(0, 12, 0, 0).Heading(2),
            message.Length == 0 ? null : Kit.Text(message, 14, "FgMuted", wrap: true).With(t => { t.MaxWidth = 384; t.TextAlignment = TextAlignment.Center; }).Pad(0, 4, 0, 0),
            buttons.Children.Count == 0 ? null : buttons.Pad(0, 20, 0, 0));
        foreach (var c in ((StackPanel)Content).Children.Cast<FrameworkElement>()) c.HorizontalAlignment = HorizontalAlignment.Center;
        HorizontalAlignment = HorizontalAlignment.Center;
        VerticalAlignment = VerticalAlignment.Center;
        IsTabStop = false;
    }
}

/// <summary>FErrorDetailsBox: the raw text of an error, to select and copy.</summary>
public sealed partial class DetailsBox : UserControl
{
    public DetailsBox(string details)
    {
        var copy = SoftButton.Ghost(Texts.Error_Copy).Named(Texts.Error_CopyDetails);
        copy.Click += async (_, _) =>
        {
            var data = new DataPackage();
            data.SetText(details);
            Clipboard.SetContent(data);
            Say(Texts.Error_Copied);
            await Task.Delay(1600);
            Say(Texts.Error_Copy);
        };
        void Say(string text) => ((TextBlock)((StackPanel)copy.Content).Children[0]).Text = text;
        Content = Kit.Box(Kit.Column(6,
            Kit.Text(details, 12, "FgMuted", wrap: true, mono: true).With(t => t.IsTextSelectionEnabled = true), copy), "Fg06", radius: 8, padding: new Thickness(10));
        IsTabStop = false;
    }
}

/// <summary>FInlineError: a red mark, what went wrong, why, Retry, and the raw text behind Details.</summary>
public sealed partial class InlineError : UserControl
{
    public InlineError(string title, string cause = "", string details = "", Action? retry = null)
    {
        var box = details.Length == 0 ? null : new DetailsBox(details).Shown(false);
        var why = cause.Length == 0 ? null : Kit.Text(cause, 13, "FgMuted");
        SoftButton? toggle = null;
        if (box is not null)
        {
            var chevron = Kit.Icon(AppIcon.Next, 10, "AccentText");
            toggle = new SoftButton
            {
                MinHeight = 24, Padding = new Thickness(6, 0, 6, 0), CornerRadius = new CornerRadius(5),
                Content = Kit.Row(4, Kit.Text(Texts.Error_Details, 12, "AccentText", FontWeights.Medium), chevron),
            }.Named(Texts.Error_ShowDetails);
            toggle.Does(() =>
            {
                var open = box.Visibility == Visibility.Collapsed;
                box.Shown(open);
                if (open) Motion.FadeIn(box);
                Motion.Turn(chevron, open ? 90 : 0);
                if (why is not null) why.TextWrapping = open ? TextWrapping.Wrap : TextWrapping.NoWrap;
                toggle.Named(open ? Texts.Error_HideDetails : Texts.Error_ShowDetails);
            });
        }
        var buttons = Kit.Row(8, retry is null ? null : SoftButton.Retry(retry), toggle);
        Content = Kit.Line(8,
            ("Auto", Kit.Icon(AppIcon.Warning, 14, "ToneDanger").With(i => { i.IconVariant = FluentIcons.Common.IconVariant.Filled; i.VerticalAlignment = VerticalAlignment.Top; }).Pad(0, 3, 0, 0)),
            ("*", Kit.Column(6, Kit.Text(title, 14, "Fg", FontWeights.SemiBold, wrap: true), why, buttons.Children.Count == 0 ? null : buttons, box)));
        IsTabStop = false;
        AutomationProperties.SetLiveSetting(this, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        this.Named($"{title}. {cause}");
    }
}

/// <summary>StatusCapsule: the state of the connection above the composer, with one action.</summary>
public sealed partial class StatusCapsule : UserControl
{
    public enum Kind { Progress, Failure, Success }

    public StatusCapsule(Kind kind, string title, string detail = "", (string Title, Action Run)? action = null)
    {
        var token = kind switch { Kind.Progress => "CapsuleProgress", Kind.Failure => "CapsuleFailure", _ => "CapsuleSuccess" };
        var mark = new Grid { Width = 14, Height = 14 };
        if (kind == Kind.Success) mark.Children.Add(Kit.Icon(AppIcon.CheckCircle, 13, token).With(i => i.IconVariant = FluentIcons.Common.IconVariant.Filled));
        else
        {
            var ring = new Ellipse { Width = 14, Height = 14, Fill = Tokens.Brush(token), Opacity = 0, RenderTransformOrigin = new(0.5, 0.5), RenderTransform = new ScaleTransform() };
            mark.Children.Add(ring);
            mark.Children.Add(new Ellipse { Width = 6, Height = 6, Fill = Tokens.Brush(token) });
            // 1.4 s: the ring grows and fades.
            if (kind == Kind.Progress) Motion.Loop(ring, t =>
            {
                if (Motion.Reduced) return;
                var p = 1 - Math.Pow(1 - t % 1.4 / 1.4, 2);
                ((ScaleTransform)ring.RenderTransform).ScaleX = ((ScaleTransform)ring.RenderTransform).ScaleY = 0.43 + 0.57 * p;
                ring.Opacity = 0.45 * (1 - p);
            });
        }
        var button = action is { } a ? new SoftButton
        {
            MinHeight = 24, CornerRadius = new CornerRadius(12), Padding = new Thickness(12, 0, 12, 0), Content = Kit.Text(a.Title, 13, "TextStrong", FontWeights.SemiBold),
        }.Colors("CapsuleAction", "Fg06").Does(a.Run).Named(a.Title == Texts.Connection_Retry ? Texts.Connection_RetryNow : a.Title) : null;
        Content = new Border
        {
            MinHeight = 32, CornerRadius = new CornerRadius(16), Padding = new Thickness(12, 0, action is null ? 12 : 4, 0), HorizontalAlignment = HorizontalAlignment.Center,
            Background = Glass.Brush(), BorderBrush = Tokens.Brush("GlassBorder"), BorderThickness = new Thickness(1),
            Child = Kit.Row(8, mark, Kit.Text(title, 13, "TextStrong", FontWeights.Medium).With(t => t.Opacity = 0.92),
                detail.Length == 0 ? null : Kit.Text(detail, 13, "FgMuted").Digits(), button),
        }.With(b => Motion.Shadow(b, 16));
        IsTabStop = false;
        Transitions = Motion.Reduced ? [] : [new EntranceThemeTransition { FromVerticalOffset = 8 }];
        AutomationProperties.SetLiveSetting(this, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
    }
}

/// <summary>FondationWordmark: the name in two colors.</summary>
public sealed partial class Wordmark : UserControl
{
    public Wordmark(double size = 14, bool ultra = true, bool decorative = false)
    {
        var text = new TextBlock { FontSize = size, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
        // -0.3 at 14: in thousandths of the size.
        text.CharacterSpacing = (int)Math.Round(-0.3 * Math.Max(1, size / 14) / size * 1000);
        text.Inlines.Add(new Run { Text = "Fondation", Foreground = Tokens.Brush("TextStrong") });
        if (ultra) text.Inlines.Add(new Run { Text = " Ultra", Foreground = Tokens.Brush("Accent") });
        Content = text;
        IsTabStop = false;
        if (decorative) this.Decorative(); else this.Named(ultra ? "Fondation Ultra" : "Fondation");
    }
}

/// <summary>One cap per key: Ctrl, Shift, K.</summary>
public sealed partial class KeyCaps : UserControl
{
    public KeyCaps(IEnumerable<string> keys, string fill = "SettingsKbd", string ink = "SettingsMuted")
    {
        Content = Kit.Row(4, [.. keys.Select(k => Kit.Box(Kit.Text(k, 12, ink, FontWeights.Medium).With(t => t.HorizontalAlignment = HorizontalAlignment.Center), fill,
            radius: 4, padding: new Thickness(4, 0, 4, 0)).With(b => { b.MinWidth = 20; b.MinHeight = 20; }))]);
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Center;
        this.Named(string.Join('+', keys));
    }
}

/// <summary>EffortBars: five rising bars, as many filled as the level.</summary>
public sealed partial class EffortBars : UserControl
{
    public EffortBars(int level)
    {
        Content = Kit.Row(1.5, [.. Enumerable.Range(0, 5).Select(i => new Border
        {
            Width = 2.5, Height = 4 + 2 * i, CornerRadius = new CornerRadius(1), VerticalAlignment = VerticalAlignment.Bottom, Background = Tokens.Brush("FgMuted"),
            Opacity = i < level ? 0.9 : 0.25,
        })]).With(r => r.Height = 12);
        IsTabStop = false;
        this.Decorative();
    }
}

/// <summary>A drawing of <see cref="Vectors"/>: a logo, a type of file.</summary>
public sealed partial class VectorIcon : UserControl
{
    public VectorIcon(VectorDrawing drawing, double size = 16, Brush? fill = null)
    {
        var canvas = new Canvas { Width = drawing.Box, Height = drawing.Box };
        foreach (var layer in drawing.Layers)
        {
            canvas.Children.Add(new Path
            {
                Data = Geometry((layer.EvenOdd ? "F0 " : "F1 ") + layer.Data), Opacity = layer.Opacity,
                Fill = layer.Color is { } own ? Tokens.Fixed(own) : fill ?? Tokens.Brush("Fg"),
                RenderTransform = new TranslateTransform { X = -drawing.Origin, Y = -drawing.Origin },
            });
        }
        Content = new Viewbox { Width = size, Height = size, Child = canvas };
        IsTabStop = false;
        VerticalAlignment = VerticalAlignment.Center;
        this.Decorative();
    }

    /// <summary>The icon of a file, in the tint of its type.</summary>
    public static VectorIcon OfFile(string name, double size = 16)
    {
        var kind = Vectors.FileKind(name);
        var (light, dark) = Vectors.FileTint(kind);
        return new VectorIcon(Vectors.File(kind), size, Tokens.Fixed(Tokens.Dark ? dark : light));
    }

    public static Geometry Geometry(string data) =>
        (Geometry)Microsoft.UI.Xaml.Markup.XamlBindingHelper.ConvertValue(typeof(Geometry), data);
}

/// <summary>A text whose found parts have a mark behind them (SHighlightedText).</summary>
public static class Highlight
{
    public static TextBlock Text(string text, string query, double size = 14, string brush = "SettingsStrong", Windows.UI.Text.FontWeight? weight = null, bool wrap = false)
    {
        var block = Kit.Text(text, size, brush, weight, wrap);
        Set(block, query);
        return block;
    }

    public static void Set(TextBlock block, string query)
    {
        block.TextHighlighters.Clear();
        query = query.Trim();
        if (query.Length == 0) return;
        var marks = new TextHighlighter { Background = Tokens.Brush("SettingsHighlight"), Foreground = block.Foreground };
        var compare = System.Globalization.CultureInfo.CurrentCulture.CompareInfo;
        const System.Globalization.CompareOptions Loose = System.Globalization.CompareOptions.IgnoreCase | System.Globalization.CompareOptions.IgnoreNonSpace;
        for (var at = 0; at < block.Text.Length;)
        {
            var found = compare.IndexOf(block.Text.AsSpan(at), query, Loose, out var length);
            if (found < 0 || length == 0) break;
            marks.Ranges.Add(new TextRange(at + found, length));
            at += found + length;
        }
        if (marks.Ranges.Count > 0) block.TextHighlighters.Add(marks);
    }
}
