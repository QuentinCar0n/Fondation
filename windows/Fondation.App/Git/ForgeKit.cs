using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.Markdown;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;
using Windows.System;

namespace Fondation.App.GitViews;

/// <summary>The colors of added and removed lines, as Settings > Diffs says (DiffColors.swift).</summary>
internal static class DiffInk
{
    private static readonly SolidColorBrush AddedBrush = new(), RemovedBrush = new();
    private static readonly Dictionary<(bool, double), SolidColorBrush> Tints = [];

    public static SolidColorBrush Added => AddedBrush;
    public static SolidColorBrush Removed => RemovedBrush;

    /// <summary>The same behind a line.</summary>
    public static SolidColorBrush Tint(bool added, double opacity)
    {
        if (!Tints.TryGetValue((added, opacity), out var b)) Tints[(added, opacity)] = b = new SolidColorBrush((added ? AddedBrush : RemovedBrush).Color) { Opacity = opacity };
        return b;
    }

    public static void Follow(AppServices services)
    {
        void Read()
        {
            var prefs = Rust.DiffPrefs(services.Prefs.State);
            AddedBrush.Color = Tokens.Rgb(prefs.addedColor | 0xFF000000);
            RemovedBrush.Color = Tokens.Rgb(prefs.removedColor | 0xFF000000);
            foreach (var ((added, _), brush) in Tints) brush.Color = (added ? AddedBrush : RemovedBrush).Color;
        }
        services.Prefs.Changed += key => { if (key == "pref.diff.colors") services.Post(Read); };
        Read();
    }
}

/// <summary>
/// A part of a page that is made again only when what it shows changed: <paramref name="key"/> says it. A field
/// being written elsewhere on the page keeps its text and its cursor.
/// </summary>
internal sealed partial class Part : ContentControl, IFlyoutHold
{
    private readonly Func<object?> key;
    private readonly Func<UIElement?> build;
    private object? drawn;
    private bool once;
    private int held;

    public Part(Func<object?> key, Func<UIElement?> build)
    {
        (this.key, this.build) = (key, build);
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
        LostFocus += (_, e) => { if (ReferenceEquals(e.OriginalSource, this)) IsTabStop = false; };
        BringIntoViewRequested += (_, e) => { if (ReferenceEquals(e.OriginalSource, this)) e.Handled = true; };
        Refresh();
    }

    /// <summary>A menu or a panel over a control that goes closes with it: the part waits until it is closed.</summary>
    public void Hold(FlyoutBase flyout)
    {
        held++;
        flyout.Closed += (_, _) => { held--; Refresh(); };
    }

    public void Refresh()
    {
        if (held > 0) return;
        var now = key();
        if (once && Equals(now, drawn)) return;
        (once, drawn) = (true, now);
        var had = Focused();
        if (had is not null)
        {
            // A control that goes with the keyboard on it gives the focus to the next one, and the page jumps there.
            IsTabStop = true;
            Focus(FocusState.Programmatic);
        }
        Content = build();
        this.Shown(Content is not null);
        if (had is { Length: > 0 }) DispatcherQueue.TryEnqueue(() => { if (Find(this, had) is { } same) same.Focus(FocusState.Programmatic); });
    }

    /// <summary>The id of the control inside that has the keyboard, "" for one without an id, null when it is elsewhere.</summary>
    private string? Focused()
    {
        if (XamlRoot is null || FocusManager.GetFocusedElement(XamlRoot) is not DependencyObject focused) return null;
        for (var at = focused; at is not null; at = VisualTreeHelper.GetParent(at)) if (at == this) return focused == this ? null : AutomationProperties.GetAutomationId(focused);
        return null;
    }

    private static Control? Find(DependencyObject under, string id)
    {
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(under); i++)
        {
            var child = VisualTreeHelper.GetChild(under, i);
            if ((child is Control { IsEnabled: true } c && AutomationProperties.GetAutomationId(c) == id ? c : Find(child, id)) is { } found) return found;
        }
        return null;
    }
}

/// <summary>The small pieces the pages of pull requests and issues share (ActivityListChrome, PullRequestDetailPage).</summary>
internal static class ForgeKit
{
    public const uint Merged = 0xA371F7, Amber = 0xD97706, Yellow = 0xE3B341;

    /// <summary>"3h", or "" for a date that cannot be read.</summary>
    public static string Age(string at) => Rust.ForgeDateMs(at) is { } ms ? Rust.RelativeAge(ms, ThreadBannersViewModel.Now) : "";

    /// <summary>The day and the time, for a tooltip.</summary>
    public static string Moment(AppServices services, string at) => Rust.ForgeDateMs(at) is { } ms ? services.Clock.DayTime(ms) : "";

    public static TextBlock Small(string text, string brush = "AuMuted", bool wrap = false) => Kit.Text(text, 12, brush, wrap: wrap);

    public static TextBlock Ink(this TextBlock text, Brush brush)
    {
        text.Foreground = brush;
        return text;
    }

    public static RoleIcon Mark(AppIcon icon, double size, Brush brush) => Kit.Icon(icon, size).With(i => i.Foreground = brush);

    // States

    public static (AppIcon Icon, string Label, Brush Ink) Of(PullStatus status) => status switch
    {
        PullStatus.Merged => (AppIcon.Merge, Texts.List_Merged, Tokens.Fixed(Merged)),
        PullStatus.Closed => (AppIcon.PullClosed, Texts.List_Closed, Tokens.Brush("Removed")),
        PullStatus.Draft => (AppIcon.PullDraft, Texts.List_Draft, Tokens.Brush("AuMuted")),
        _ => (AppIcon.PullRequest, Texts.List_Open, Tokens.Brush("Done")),
    };

    public static (AppIcon Icon, string Label, Brush Ink) OfIssue(bool open) =>
        open ? (AppIcon.IssueOpen, Texts.List_Open, Tokens.Brush("Done")) : (AppIcon.CheckCircle, Texts.List_Closed, Tokens.Fixed(Merged));

    public static FrameworkElement StatusIcon((AppIcon Icon, string Label, Brush Ink) s) =>
        new Border { Width = 16, Height = 16, Child = Mark(s.Icon, 16, s.Ink) }.Tip(s.Label).Named(s.Label);

    /// <summary>+12 −3 in the colors of the diffs.</summary>
    public static StackPanel Lines(uint added, uint removed, double size = 11, double spacing = 4, string minus = "-", double opacity = 1) => Kit.Row(spacing,
        Kit.Text($"+{added}", size, mono: true).Ink(DiffInk.Added).With(t => t.Opacity = opacity), Kit.Text($"{minus}{removed}", size, mono: true).Ink(DiffInk.Removed).With(t => t.Opacity = opacity));

    // Labels

    /// <summary>ActivityLabelChip: a dot and the name.</summary>
    public static FrameworkElement LabelChip(string name) => new Border
    {
        Height = 18 * TextScale, CornerRadius = new CornerRadius(9), Padding = new Thickness(6, 0, 6, 0), Background = Tokens.Brush("AuFg", 0.04), BorderBrush = Tokens.Brush("AuFg", 0.07), BorderThickness = new Thickness(1),
        Child = Kit.Row(4, Dot(Rust.BadgeTint(name), 6), Kit.Text(name, 11, "AuMuted", FontWeights.Medium)),
    };

    public static Border Dot(uint rgb, double size) => new() { Width = size, Height = size, CornerRadius = new CornerRadius(size / 2), Background = Tokens.Fixed(rgb, 0.85), VerticalAlignment = VerticalAlignment.Center };

    /// <summary>At most two labels, then "+3"; the names are in the tooltip.</summary>
    public static StackPanel LabelStrip(IReadOnlyList<string> labels, int most)
    {
        var row = Kit.Row(4, [.. labels.Take(most).Select(LabelChip)]);
        if (labels.Count > most) row.Children.Add(new Border { Height = 18 * TextScale, CornerRadius = new CornerRadius(9), Padding = new Thickness(5, 0, 5, 0), Background = Tokens.Brush("AuFg", 0.04), Child = Kit.Text($"+{labels.Count - Math.Max(0, most)}", 11, "AuMuted", FontWeights.Medium) });
        return row.Tip(string.Join(", ", labels));
    }

    /// <summary>ForgeLabelChip: the name in the color of the host.</summary>
    public static Border ForgeChip(ForgeLabel label)
    {
        var rgb = Rust.ForgeLabelColor(label.color) ?? Rust.BadgeTint(label.name);
        return new Border
        {
            CornerRadius = new CornerRadius(9), Padding = new Thickness(7, 1, 7, 2), Background = Tokens.Fixed(rgb, 0.15),
            Child = Kit.Text(label.name, 11, "AuFg", FontWeights.Medium).With(t => t.Foreground = Readable(rgb)),
        };
    }

    /// <summary>The color of a label, moved toward the text until it reads on the page.</summary>
    private static SolidColorBrush Readable(uint rgb)
    {
        double r = rgb >> 16 & 255, g = rgb >> 8 & 255, b = rgb & 255;
        var light = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;
        var mix = Tokens.Dark ? Math.Clamp(0.55 - light, 0, 0.55) : Math.Clamp(light - 0.35, 0, 0.6);
        var to = Tokens.Dark ? 255.0 : 0.0;
        uint One(double c) => (uint)Math.Clamp(c + (to - c) * mix, 0, 255);
        return Tokens.Fixed(One(r) << 16 | One(g) << 8 | One(b));
    }

    public static WrapRow LabelFlow(IEnumerable<ForgeLabel> labels) => new WrapRow(5).With(w => { foreach (var l in labels) w.Children.Add(ForgeChip(l)); });

    /// <summary>ActivityStateChip.</summary>
    public static FrameworkElement StateChip(AppIcon icon, string title, Brush ink, string tip = "") => new Grid
    {
        Height = 20 * TextScale, VerticalAlignment = VerticalAlignment.Center,
        Children =
        {
            new Border { CornerRadius = new CornerRadius(10), Background = ink, Opacity = 0.10 },
            Kit.Row(4, Mark(icon, 12, ink), Kit.Text(title, 11, "AuFg", FontWeights.Medium).With(t => t.Opacity = 0.78)).Pad(6, 0, 6, 0),
        },
    }.Tip(tip);

    // Lists

    /// <summary>The bars of a list that is read for the first time.</summary>
    public static FrameworkElement Skeleton()
    {
        double[] widths = [0.62, 0.48, 0.71, 0.55, 0.4, 0.66, 0.52, 0.58, 0.45, 0.69];
        Border Bar(double height, double opacity = 1) => new() { Height = height, CornerRadius = new CornerRadius(height / 2), Background = Tokens.Brush("AuFgHighlight"), Opacity = opacity, HorizontalAlignment = HorizontalAlignment.Left };
        var all = Kit.Column(2);
        var bars = new List<(Border Bar, double Part)>();
        for (var i = 0; i < 9; i++)
        {
            var title = Bar(10).With(b => bars.Add((b, widths[i])));
            all.Children.Add(Kit.Line(12, ("15", Bar(15).With(b => { b.Width = 15; b.VerticalAlignment = VerticalAlignment.Top; }).Pad(0, 2, 0, 0)), ("*", Kit.Column(8, title, Bar(8, 0.7).With(b => b.Width = 180)).Pad(0, 4, 0, 0)))
                .With(g => { g.Height = 56; g.Padding = new Thickness(12, 9, 12, 9); }));
        }
        all.SizeChanged += (_, e) => { foreach (var (bar, part) in bars) bar.Width = Math.Max(120, (e.NewSize.Width - 60) * part); };
        all.Loaded += (_, _) => { if (!Motion.Reduced) Motion.To(all, "Opacity", 0.55, TimeSpan.FromMilliseconds(900), 1, forever: true); };
        return new NamedGroup(all).Named(Texts.List_Loading, "fd.list.loading");
    }

    /// <summary>ActivityStaleBanner.</summary>
    public static FrameworkElement Stale(string message, Action retry) => new Border
    {
        MinHeight = 36, CornerRadius = new CornerRadius(8), Padding = new Thickness(12, 0, 12, 0), Margin = new Thickness(0, 0, 0, 8), Background = Tokens.Brush("Removed", 0.06), BorderBrush = Tokens.Brush("Removed", 0.18), BorderThickness = new Thickness(1),
        Child = Kit.Line(8, ("Auto", Mark(AppIcon.Error, 14, Tokens.Brush("Removed"))), ("*", Small(message).Tip(message)), ("Auto", Chrome(Texts.Connection_Retry, retry))),
    };

    /// <summary>A small button with the chrome of the list pages.</summary>
    public static SoftButton Chrome(string title, Action click, AppIcon icon = AppIcon.None, string tip = "", double height = 24) => new SoftButton
    {
        MinHeight = height, Height = height, CornerRadius = new CornerRadius(6), Padding = new Thickness(8, 0, 8, 0),
        Content = Kit.Row(4, icon == AppIcon.None ? null : Kit.Icon(icon, 12, "AuMuted"), Kit.Text(title, 12, "AuFg", FontWeights.Medium)),
    }.Colors("AuControl", "AuFgHover", "AuControlBorder").Does(click).Tip(tip.Length > 0 ? tip : "").Named(title);

    // The page

    /// <summary>ForgeBanner: what an action did.</summary>
    public static FrameworkElement Banner(ForgeBanner banner, Action close)
    {
        var ink = Tokens.Brush(banner.IsError ? "Stop" : "Done");
        var text = Kit.Text(banner.Text, 12, "AuFg", wrap: true).With(t => { t.MaxLines = 3; t.IsTextSelectionEnabled = true; t.TextTrimming = TextTrimming.CharacterEllipsis; });
        var view = new NamedGroup(new Grid
        {
            Children =
            {
                new Border { Background = ink, Opacity = 0.08 },
                Kit.Line(8, ("Auto", Mark(banner.IsError ? AppIcon.Warning : AppIcon.CheckCircle, 14, ink)), ("*", text), ("Auto", SoftButton.OfIcon(AppIcon.Close, Texts.Conflict_Done, close, 20, 12, "AuMuted"))).Pad(24, 8, 24, 8),
            },
        }).Named(banner.Text, "fd.forge.banner");
        AutomationProperties.SetLiveSetting(view, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        return view;
    }

    /// <summary>ForgeSection: a small title, a count on the right, what it holds.</summary>
    public static StackPanel Section(string title, string trailing, params UIElement?[] content) => Kit.Column(8,
        [Kit.Line(6, ("Auto", Kit.Text(title, 12, "AuMuted", FontWeights.SemiBold).Heading(3)), ("*", new Border()), ("Auto", trailing.Length == 0 ? null : Kit.Text(trailing, 12, "TextDim"))), .. content]);

    /// <summary>A text that is a link of the app: "Edit description".</summary>
    public static SoftButton Link(string title, Action click, double size = 12, bool enabled = true) => new SoftButton
    {
        MinHeight = 20, Padding = new Thickness(2, 0, 2, 0), Margin = new Thickness(-2, 0, 0, 0), CornerRadius = new CornerRadius(4), HorizontalAlignment = HorizontalAlignment.Left, IsEnabled = enabled,
        Content = Kit.Text(title, size, "Link"),
    }.Colors(null, "AuFgHover").Does(click).Named(title);

    /// <summary>ForgeHeaderButton: 32 high; <paramref name="active"/> is blue.</summary>
    public static SoftButton Header(string title, Action click, AppIcon icon, bool active = false, bool chevron = false)
    {
        var ink = active ? Tokens.Fixed(0xFFFFFF) : Tokens.Brush("AuFg");
        return new SoftButton
        {
            MinHeight = 32, CornerRadius = new CornerRadius(8), Padding = new Thickness(10, 0, 12, 0),
            Content = Kit.Row(6, Mark(icon, 14, active ? ink : Tokens.Brush("AuMuted")), Kit.Text(title, 14, weight: FontWeights.Medium).Ink(ink), chevron ? Mark(AppIcon.Expand, 12, ink) : null),
        }.Colors(active ? "AuBlue" : "AuControl", "AuFgHover", active ? null : "AuControlBorder").Does(click).Named(title);
    }

    /// <summary>A small icon beside a text, 20 x 20.</summary>
    public static SoftButton Tiny(AppIcon icon, string tip, Action click, double size = 12) => SoftButton.OfIcon(icon, tip, click, 20, size, "AuMuted");

    public static TextBox Editor(string text, string placeholder, string label, double least, double most, double size = 13)
    {
        var box = Fields.Area(text, placeholder, least, label);
        box.Height = double.NaN;
        box.MinHeight = least;
        box.MaxHeight = most;
        box.FontSize = size;
        box.Padding = new Thickness(8, 6, 8, 6);
        box.Background = Tokens.Brush("ComposerBg");
        box.BorderBrush = Tokens.Brush("ComposerBorder");
        ScrollViewer.SetVerticalScrollBarVisibility(box, ScrollBarVisibility.Auto);
        return box;
    }

    /// <summary>What is written, with the line ends of every other text: a TextBox has \r.</summary>
    public static string Lines(this TextBox box) => box.Text.Replace("\r\n", "\n").Replace('\r', '\n');

    /// <summary>The size of text that Windows is set to, read when the app starts as WinUI does.</summary>
    public static readonly double TextScale = new Windows.UI.ViewManagement.UISettings().TextScaleFactor;

    /// <summary>Ctrl+Enter in a field.</summary>
    public static T OnCtrlEnter<T>(this T box, Action run) where T : UIElement
    {
        box.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter || !Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)) return;
            run();
            e.Handled = true;
        };
        return box;
    }

    /// <summary>A text of the host in Markdown.</summary>
    public static MarkdownView Text(AppServices services, string text, double size = 13)
    {
        var view = new MarkdownView(new MarkdownContext(services), size);
        view.Set(text);
        return view;
    }

    public static CheckBox Check(string title, bool on, Action<bool> changed, string label = "")
    {
        var box = new CheckBox { IsChecked = on, Content = title.Length == 0 ? null : Kit.Text(title, 13, "Text"), MinWidth = 0, MinHeight = 24, Padding = new Thickness(title.Length == 0 ? 0 : 6, 0, 0, 0), VerticalContentAlignment = VerticalAlignment.Center };
        box.Click += (_, _) => changed(box.IsChecked == true);
        return box.Named(label.Length > 0 ? label : title);
    }

    public static ProgressRing Ring(double size = 16) => new() { Width = size, Height = size, MinWidth = 0, MinHeight = 0 };

    /// <summary>A panel under a button; it closes with <c>Hide</c>.</summary>
    public static Flyout Popover(FrameworkElement at, UIElement content, double width, FlyoutPlacementMode placement = FlyoutPlacementMode.BottomEdgeAlignedLeft)
    {
        var style = new Style(typeof(FlyoutPresenter)) { BasedOn = (Style)Application.Current.Resources["DefaultFlyoutPresenterStyle"] };
        style.Setters.Add(new Setter(Control.CornerRadiusProperty, new CornerRadius(10)));
        style.Setters.Add(new Setter(FrameworkElement.MaxWidthProperty, width + 34));
        style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(12)));
        var flyout = new Flyout { Content = new Border { Width = width, Child = content }, Placement = placement, FlyoutPresenterStyle = style };
        FlyoutHold.Over(at, flyout);
        flyout.ShowAt(at);
        return flyout;
    }

    /// <summary>The question of an action; its field, when it has one, goes with the answer.</summary>
    public static async Task AskAsync(AppServices services, ForgeAsk ask)
    {
        if (services.MainRoot() is not { } root) return;
        if (ask.Placeholder.Length == 0)
        {
            if (await Dialogs.AskAsync(root, ask.Title, ask.Message, ask.Confirm, ask.Destructive)) await ask.Run("");
            return;
        }
        if (await FieldAsync(root, ask.Title, ask.Message, ask.Placeholder, ask.Confirm) is { } text) await ask.Run(text);
    }

    /// <summary>A question with a field; null when it is cancelled. <paramref name="check"/>: "" closes, else the words that stay in the dialog.</summary>
    public static async Task<string?> FieldAsync(XamlRoot root, string title, string message, string placeholder, string confirm, string text = "", Func<string, Task<string>>? check = null)
    {
        var box = Fields.Text(text, placeholder, double.NaN, height: 32).Id("fd.ask.field");
        var words = Kit.Text(message, 14, "FgMuted", wrap: true).Shown(message.Length > 0);
        var dialog = new ContentDialog
        {
            XamlRoot = root, Title = title, Content = Kit.Column(12, words, box), PrimaryButtonText = confirm, CloseButtonText = Texts.Setting_Cancel, DefaultButton = ContentDialogButton.Primary,
            RequestedTheme = ((FrameworkElement)root.Content).ActualTheme,
        };
        if (check is not null) dialog.PrimaryButtonClick += async (_, e) =>
        {
            var wait = e.GetDeferral();
            var why = await check(box.Text);
            if (why.Length > 0)
            {
                e.Cancel = true;
                words.Text = why;
                words.Foreground = Tokens.Brush("Stop");
                words.Shown(true);
            }
            wait.Complete();
        };
        try { return await dialog.ShowAsync() == ContentDialogResult.Primary ? box.Text : null; }
        // Another dialog is open.
        catch (System.Runtime.InteropServices.COMException) { return null; }
    }
}

/// <summary>Something with a name for the screen reader and the tests.</summary>
internal sealed partial class NamedGroup : GroupView
{
    public NamedGroup(UIElement content)
    {
        Content = content;
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Stretch;
        VerticalContentAlignment = VerticalAlignment.Stretch;
    }
}
