using Fondation.App.Controls;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;

namespace Fondation.App.AutomationViews;

/// <summary>The small drawings the pages of the automations share (AutomationsUI.swift, the building blocks of AutomationPage.swift).</summary>
internal static class Pieces
{
    /// <summary>The sign of the template on its two colors; pale while the automation is off.</summary>
    public static Border Glyph(string glyph, IReadOnlyList<string> tint, double size, bool dimmed = false)
    {
        var colors = tint.Count == 0 ? [0xFF8E8E93, 0xFF8E8E93] : tint.Select(Hex).ToList();
        if (dimmed) colors = [.. colors.Select(Pale)];
        var fill = new LinearGradientBrush { StartPoint = new(0, 0), EndPoint = new(1, 1) };
        for (var i = 0; i < colors.Count; i++) fill.GradientStops.Add(new GradientStop { Color = Tokens.Rgb(colors[i]), Offset = colors.Count == 1 ? 0 : (double)i / (colors.Count - 1) });
        return new Border
        {
            Width = size, Height = size, CornerRadius = new CornerRadius(size * 0.28), Background = fill, Opacity = dimmed ? 0.7 : 1,
            Child = new TextBlock
            {
                Text = glyph, FontSize = size * 0.55, Foreground = Tokens.Fixed(0xFFFFFF), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
                TextLineBounds = TextLineBounds.Tight, IsTextScaleFactorEnabled = false,
            }.Decorative(),
        }.Decorative();
    }

    private static uint Hex(string text) =>
        text.Trim('#', ' ') is { Length: 6 } h && uint.TryParse(h, System.Globalization.NumberStyles.HexNumber, null, out var v) ? v | 0xFF000000 : 0xFF8E8E93;

    /// <summary>A fifth of the color is left (saturation 0.2).</summary>
    private static uint Pale(uint c)
    {
        double r = (c >> 16) & 0xFF, g = (c >> 8) & 0xFF, b = c & 0xFF, gray = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        uint Part(double v) => (uint)Math.Clamp(gray + (v - gray) * 0.2, 0, 255);
        return 0xFF000000 | Part(r) << 16 | Part(g) << 8 | Part(b);
    }

    public static Border ReviewBadge(long count, double scale = 1) => new Border
    {
        MinWidth = 17 * scale, MinHeight = 16 * scale, CornerRadius = new CornerRadius(8 * scale), Padding = new Thickness(5 * scale, 0, 5 * scale, 0), Background = Tokens.Brush("AutoPinkFill"), VerticalAlignment = VerticalAlignment.Center,
        Child = Kit.Text(count.ToString(), 10.5 * scale, "OnAutoPink", FontWeights.SemiBold).Digits().With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.HighContrastAdjustment = ElementHighContrastAdjustment.None; }).Decorative(),
    }.Named(Texts.Automation_Waiting.Fill(("n", count)));

    private static (string Label, string Ink) Words(AutomationItemStatus status) => status switch
    {
        AutomationItemStatus.Fixed => (Texts.Automation_Fixed, "AutoOk"),
        AutomationItemStatus.Failed => (Texts.Automation_Failed, "AutoBad"),
        AutomationItemStatus.Blocked => (Texts.Automation_Blocked, "AutoWarn"),
        AutomationItemStatus.Skipped => (Texts.Automation_Skipped, "ToneNeutral"),
        AutomationItemStatus.Running => (Texts.Automation_StatusRunning, "AutoRunning"),
        AutomationItemStatus.Queued => (Texts.Automation_Queued, "ToneNeutral"),
        _ => (Texts.Automation_Unknown, "ToneNeutral"),
    };

    public static Border Tag(AutomationItemStatus status)
    {
        var (label, ink) = Words(status);
        return new Border { CornerRadius = new CornerRadius(9), Padding = new Thickness(8, 2.5, 8, 2.5), VerticalAlignment = VerticalAlignment.Center, Background = Tokens.Brush(ink, 0.14), Child = Kit.Text(label, 11, ink, FontWeights.SemiBold) };
    }

    /// <summary>A small button with a border: PDF, PR, Retry.</summary>
    public static SoftButton Button(string title, Action click, bool prominent = false, string id = "")
    {
        var b = new SoftButton
        {
            MinHeight = 22, Padding = new Thickness(10, 0, 10, 0), CornerRadius = new CornerRadius(6),
            Content = Kit.Text(title, 11.5, prominent ? "OnAutoPink" : "Fg", prominent ? FontWeights.SemiBold : FontWeights.Medium).With(t => { if (prominent) t.HighContrastAdjustment = ElementHighContrastAdjustment.None; }),
        };
        b.Colors(prominent ? "AutoPinkFill" : "Pill", "Fg06", prominent ? null : "Hairline");
        return b.Does(click).Named(title, id.Length == 0 ? null : id);
    }

    public static TextBlock Number(long number) => Kit.Text($"#{number}", 11.5, "TextMuted", mono: true).With(t => t.Width = 44);

    public static FrameworkElement SectionHead(string title, int? count = null, string trailing = "") => Kit.Line(7,
        ("Auto", Kit.Text(title, 13, "Fg", FontWeights.SemiBold).Heading(2)), ("*", count is { } n ? Kit.Text(n.ToString(), 13, "TextMuted") : new Border()),
        ("Auto", trailing.Length == 0 ? null : Kit.Text(trailing, 11.5, "TextMuted"))).Pad(0, 0, 0, 7);

    /// <summary>Rows in a card, a line between two of them.</summary>
    public static Border Card(IEnumerable<UIElement> rows)
    {
        var column = new StackPanel();
        foreach (var r in rows)
        {
            if (column.Children.Count > 0) column.Children.Add(Kit.Rule());
            column.Children.Add(r);
        }
        return Kit.Box(column, "CardBg", "Hairline", 10);
    }

    public static TextBlock EmptyRow(string text) => Kit.Text(text, 12.5, "TextMuted", wrap: true).Pad(12, 12, 12, 12);

    public static ProgressRing Ring(double size = 14) => new() { Width = size, Height = size, MinWidth = 0, MinHeight = 0, VerticalAlignment = VerticalAlignment.Center };
}

/// <summary>A row that shows a veil and its hidden button while the pointer or the keyboard is in it.</summary>
internal sealed partial class HoverRow : GroupView
{
    private readonly Border veil;
    private readonly UIElement? shown;
    private bool over;

    public HoverRow(UIElement content, Thickness padding, UIElement? shown = null, double opacity = 0.025)
    {
        this.shown = shown;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        veil = new Border { Background = Tokens.Brush("Fg", opacity), Opacity = 0 };
        if (shown is not null) shown.Opacity = 0;
        Content = new Grid { Background = Tokens.Clear, Children = { veil, new Border { Child = content, Padding = padding } } };
        PointerEntered += (_, _) => { over = true; Paint(); };
        PointerExited += (_, _) => { over = false; Paint(); };
        GotFocus += (_, _) => Paint(true);
        LostFocus += (_, _) => Paint();
    }

    private void Paint(bool focus = false)
    {
        veil.Opacity = over ? 1 : 0;
        // Never out of reach of the keyboard: it shows when the focus comes to it.
        if (shown is not null) shown.Opacity = over || focus ? 1 : 0;
    }
}

/// <summary>"Workflow run" over a thread that a workflow started: opens the page on that run (WorkflowThreadLinkChip).</summary>
internal sealed partial class WorkflowChip : UserControl
{
    public WorkflowChip(AppServices services, string threadId)
    {
        IsTabStop = false;
        HorizontalAlignment = HorizontalAlignment.Right;
        Content = new SoftButton
        {
            MinHeight = 20, Padding = new Thickness(7, 0, 7, 0), CornerRadius = new CornerRadius(10),
            Content = Kit.Row(4, Kit.Icon(AppIcon.Workflow, 11, "FgMuted"), Kit.Text(Texts.Workflow_Chip, 11, "FgMuted", FontWeights.Medium)),
        }.Colors(null, "Fg06", "Hairline").Does(() => services.Workflows?.OpenThreadRun(threadId)).Tip(Texts.Workflow_ChipTip).Named(Texts.Workflow_ChipName, "fd.thread.workflow");
    }
}
