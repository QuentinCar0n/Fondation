using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.Controls;

/// <summary>
/// A banner above the composer (ShellBanner): an icon, a title, a detail, buttons, a cross. The buttons go
/// under the text when the line is too short.
/// </summary>
internal sealed partial class ShellBanner : UserControl
{
    private const double Narrow = 560;

    public ShellBanner(ThreadBanner banner, Action<BannerAction> run, Action dismiss, AppIcon icon = AppIcon.None)
    {
        var tint = banner.tone switch { BannerTone.Warning => "Amber", BannerTone.Error => "Removed", _ => "Working" };
        var title = Kit.Text(banner.title, 13, "TextStrong", FontWeights.Medium, wrap: true).With(t => t.MaxLines = 2);
        var detail = banner.detail.Length == 0 ? null : Kit.Text(banner.detail, 12, "FgMuted", wrap: true).With(t => t.MaxLines = 2);
        var more = banner.longDetail.Length == 0 ? null : new ExpandableText(banner.longDetail);
        var buttons = Kit.Row(6, [.. banner.actions.Select(a => new SoftButton
        {
            MinHeight = 24, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0), Content = Kit.Text(a.title, 12, "Fg", FontWeights.Medium),
        }.Colors("Fg06", "Fg08").Does(() => run(a)).Named(a.title, $"fd.banner.{a.verb}"))]);
        var trailing = banner.trailing.Length == 0 ? null : Kit.Text(banner.trailing, 12, "FgMuted").Digits();
        var cross = banner.dismiss.Length == 0 ? null : SoftButton.OfIcon(AppIcon.Close, banner.dismiss, dismiss, 22, 10);

        var words = Kit.Column(2, title, detail, more);
        var end = Kit.Row(6, trailing, buttons, cross).With(e => e.VerticalAlignment = VerticalAlignment.Top);
        var line = Kit.Line(8, ("16", Kit.Icon(icon == AppIcon.None ? IconOf(banner.icon) : icon, 13, tint).With(i => i.VerticalAlignment = VerticalAlignment.Top).Pad(0, 3, 0, 0)), ("*", words), ("Auto", end));
        var all = Kit.Column(6, line);
        Content = new Grid
        {
            Children =
            {
                // The tint and its border over the canvas: the timeline does not show through.
                Kit.Box(null, "Canvas", radius: 10),
                new Border { CornerRadius = new CornerRadius(10), Background = Tokens.Brush(tint, 0.08), BorderBrush = Tokens.Brush(tint, 0.25), BorderThickness = new Thickness(1) },
                new Border { Padding = new Thickness(12, 8, 12, 8), Child = all },
            },
        };
        SizeChanged += (_, e) =>
        {
            var narrow = e.NewSize.Width < Narrow && buttons.Children.Count > 0;
            if (narrow == (buttons.Parent == all)) return;
            ((Panel)buttons.Parent).Children.Remove(buttons);
            if (narrow) all.Children.Add(buttons.Pad(24, 0, 0, 0)); else end.Children.Insert(trailing is null ? 0 : 1, buttons.Pad(0, 0, 0, 0));
        };
        IsTabStop = false;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetLiveSetting(this, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        this.Named(banner.title + (banner.detail.Length == 0 ? "" : ", " + banner.detail), "fd.banner." + banner.id.Split(':')[0]);
    }

    private static AppIcon IconOf(BannerIcon icon) => icon switch
    {
        BannerIcon.Update => AppIcon.Update, BannerIcon.Clock => AppIcon.Clock, BannerIcon.Alarm => AppIcon.Alarm, BannerIcon.Check => AppIcon.CheckCircle,
        BannerIcon.Delegated => AppIcon.Delegated, BannerIcon.Stop => AppIcon.Stop, BannerIcon.Approval => AppIcon.Shield, BannerIcon.Question => AppIcon.Question,
        BannerIcon.Limit => AppIcon.Limit, BannerIcon.MessageFailed => AppIcon.MessageFailed, _ => AppIcon.Warning,
    };
}

/// <summary>A long text cut to a few lines, with "Show more" (ExpandableErrorText).</summary>
public sealed partial class ExpandableText : UserControl
{
    public ExpandableText(string text, int lines = 2, double size = 12, string brush = "FgMuted")
    {
        var block = Kit.Text(text, size, brush, wrap: true).With(t => { t.MaxLines = lines; t.IsTextSelectionEnabled = true; t.TextTrimming = TextTrimming.CharacterEllipsis; });
        var toggle = SoftButton.Ghost(Texts.Error_ShowMore, size: 12, text: "Fg").Shown(false);
        toggle.Does(() =>
        {
            var open = block.MaxLines == 0;
            block.MaxLines = open ? lines : 0;
            var title = open ? Texts.Error_ShowMore : Texts.Error_ShowLess;
            ((TextBlock)((StackPanel)toggle.Content).Children[0]).Text = title;
            toggle.Named(title);
        });
        block.IsTextTrimmedChanged += (_, _) => { if (block.IsTextTrimmed) toggle.Shown(true); };
        Content = Kit.Column(0, block, toggle.Pad(-6, 0, 0, 0));
        IsTabStop = false;
    }
}

/// <summary>
/// Shows the most important of its children, and over them "+2 more" for the others (NoticeStackLimit). Which one is the
/// rule of the core (<c>banner_stack</c>).
/// </summary>
public sealed partial class LimitedStack : UserControl
{
    private readonly StackPanel all = new() { Spacing = 6 };
    private readonly int most;
    private bool open;
    private IReadOnlyList<(FrameworkElement View, int Priority)> items = [];

    public LimitedStack(int most = int.MaxValue)
    {
        this.most = most;
        Content = all;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
    }

    public void Set(IReadOnlyList<(FrameworkElement View, int Priority)> next)
    {
        items = next;
        if (next.Count <= 1) open = false;
        Draw();
    }

    private void Draw()
    {
        all.Children.Clear();
        this.Shown(items.Count > 0);
        if (items.Count == 0) return;
        var stack = Rust.BannerStack([.. items.Select(i => (int?)i.Priority)], open);
        if (stack.chip is { } words) all.Children.Add(Chip(words, stack.chipLabel ?? words));
        foreach (var i in stack.shown.Take(most)) all.Children.Add(items[(int)i].View);
    }

    private SoftButton Chip(string words, string name) => new SoftButton
    {
        MinHeight = 20, Height = 20, CornerRadius = new CornerRadius(10), Padding = new Thickness(8, 0, 8, 0), HorizontalAlignment = HorizontalAlignment.Right,
        Content = Kit.Row(4, Kit.Text(words, 11, "FgMuted", FontWeights.SemiBold).Digits(), Kit.Icon(open ? AppIcon.Expand : AppIcon.Collapse, 9)),
    }.Colors("Canvas", "Fg06", "Border").Does(() => { open = !open; Draw(); }).Named(name, "fd.banner.more");
}
