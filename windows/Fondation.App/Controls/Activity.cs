using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Path = Microsoft.UI.Xaml.Shapes.Path;
using Windows.System;

namespace Fondation.App.Controls;

/// <summary>An entry of a menu of the list pages (AUMenuItem).</summary>
public sealed record ActivityMenuItem(string Id, string Title)
{
    public AppIcon Icon { get; init; }

    /// <summary>In small at the end of the line.</summary>
    public string Value { get; init; } = "";
    public bool Checked { get; init; }
    public bool SeparatorBefore { get; init; }
    public IReadOnlyList<ActivityMenuItem>? Items { get; init; }
    public Action? Run { get; init; }

    /// <summary>Red.</summary>
    public bool Destructive { get; init; }

    /// <summary>
    /// The words of a second click, in red: "Delete now". The Mac swaps the title and keeps the menu open; a
    /// menu of Windows closes at a click, so they are the one item of a submenu.
    /// </summary>
    public string Confirm { get; init; } = "";

    /// <summary>What opens beside the item: its own items, or the second click.</summary>
    internal IReadOnlyList<ActivityMenuItem>? Below =>
        Items ?? (Confirm.Length > 0 ? new[] { new ActivityMenuItem(Id + ".confirm", Confirm) { Destructive = true, Run = Run } } : null);

    /// <summary>What the item does in a sentence, under the pointer.</summary>
    public string Tip { get; init; } = "";

    /// <summary>A line that only says something.</summary>
    public bool Disabled { get; init; }

    /// <summary>auChoice: a submenu of which one option is chosen.</summary>
    public static ActivityMenuItem Choice(string title, IReadOnlyList<(string Value, string Label, AppIcon Icon)> options, string value, Action<string> set, AppIcon icon = AppIcon.None) => new(title, title)
    {
        Icon = icon, Value = options.FirstOrDefault(o => o.Value == value).Label ?? "",
        Items = [.. options.Select(o => new ActivityMenuItem($"{title}.{o.Value}", o.Label) { Icon = o.Icon, Checked = o.Value == value, Run = () => set(o.Value) })],
    };
}

/// <summary>The controls of the pages Pull requests, Issues and Usage (AU of ActivityPages.swift). Their colors are the same in every theme.</summary>
public static class Activity
{
    public const double PageWidth = 1104;

    /// <summary>The lists read 30 rows, then 30 more when 8 are left below.</summary>
    public const int PageSize = 30, AskBefore = 8;

    /// <summary>AUControlChrome: a button with a thin border and a light line at its top.</summary>
    public static SoftButton Button(string title, Action? click = null, AppIcon icon = AppIcon.None, double height = 28, bool primary = false, bool chevron = false)
    {
        var ink = primary ? Tokens.Fixed(0xFFFFFF) : Tokens.Brush("AuFg");
        var b = new SoftButton
        {
            MinHeight = height, Padding = new Thickness(icon == AppIcon.None ? 10 : 8, 0, 10, 0),
            Content = Kit.Row(6, icon == AppIcon.None ? null : Kit.Icon(icon, 14).With(i => i.Foreground = primary ? ink : Tokens.Brush("AuMuted")),
                title.Length == 0 ? null : Kit.Text(title, 14, "AuFg", FontWeights.Medium).With(t => t.Foreground = ink),
                chevron ? Kit.Icon(AppIcon.Expand, 12).With(i => { i.Foreground = ink; i.Opacity = 0.8; }) : null),
        }.Colors(primary ? "AuBlue" : "AuControl", "AuFgHover", primary ? null : "AuControlBorder");
        if (click is not null) b.Does(click);
        return title.Length == 0 ? b : b.Named(title);
    }

    /// <summary>AUGhostIconButton.</summary>
    public static SoftButton IconButton(AppIcon icon, string label, Action click, double size = 14) =>
        SoftButton.OfIcon(icon, label, click, 28, size, "AuMuted").With(b => b.HoverFill = Tokens.Brush("AuFgHover"));

    /// <summary>AUSearchField.</summary>
    public static TextBox Search(string placeholder, Action<string> changed, double height = 34, bool autofocus = true)
    {
        var box = Fields.Text("", placeholder, double.NaN, height: height);
        box.CornerRadius = new CornerRadius(height < 32 ? 7 : 8);
        box.Padding = new Thickness(height < 32 ? 27 : 32, height < 32 ? 3 : 6, 8, 0);
        box.Background = Tokens.Brush("AuControl");
        box.BorderBrush = Tokens.Brush("AuControlBorder");
        box.TextChanged += (_, _) => changed(box.Text);
        box.KeyDown += (_, e) => { if (e.Key == VirtualKey.Escape && box.Text.Length > 0) { box.Text = ""; e.Handled = true; } };
        if (autofocus) box.Loaded += (_, _) => box.Focus(FocusState.Programmatic);
        return box;
    }

    /// <summary>The field with its glass, for <see cref="Search"/>.</summary>
    public static Grid WithGlass(TextBox box) => new()
    {
        Children = { box, Kit.Icon(AppIcon.Search, box.Height < 32 ? 14 : 16, "AuFg").With(i => { i.Opacity = 0.85; i.IsHitTestVisible = false; i.HorizontalAlignment = HorizontalAlignment.Left; }).Pad(box.Height < 32 ? 8 : 10, 0, 0, 0) },
    };

    /// <summary>Opens the menu 4 under the button; <paramref name="trailing"/>: their right edges meet.</summary>
    public static void ShowMenu(FrameworkElement at, IReadOnlyList<ActivityMenuItem> items, bool trailing = false)
    {
        var menu = Menu(items, trailing);
        FlyoutHold.Over(at, menu);
        menu.ShowAt(at);
    }

    /// <summary>The same menu, not shown: for a right click.</summary>
    public static MenuFlyout Menu(IReadOnlyList<ActivityMenuItem> items, bool trailing = false)
    {
        var menu = new MenuFlyout { Placement = trailing ? FlyoutPlacementMode.BottomEdgeAlignedRight : FlyoutPlacementMode.BottomEdgeAlignedLeft };
        Add(menu.Items, items);
        return menu;
        static void Add(IList<MenuFlyoutItemBase> into, IReadOnlyList<ActivityMenuItem> items)
        {
            foreach (var i in items)
            {
                if (i.SeparatorBefore) into.Add(new MenuFlyoutSeparator());
                if (i.Below is { } sub)
                {
                    var parent = new MenuFlyoutSubItem { Text = i.Value.Length == 0 ? i.Title : $"{i.Title}   {i.Value}", IsEnabled = !i.Disabled };
                    if (i.Icon != AppIcon.None) parent.Icon = Kit.Icon(i.Icon);
                    Add(parent.Items, sub);
                    into.Add(parent);
                    continue;
                }
                var item = i.Checked ? new ToggleMenuFlyoutItem { IsChecked = true } : new MenuFlyoutItem();
                item.Text = i.Title;
                item.KeyboardAcceleratorTextOverride = i.Value;
                if (i.Icon != AppIcon.None) item.Icon = Kit.Icon(i.Icon);
                item.IsEnabled = !i.Disabled;
                if (i.Destructive) item.Foreground = Tokens.Brush("ToneDanger");
                if (i.Tip.Length > 0) item.Tip(i.Tip);
                item.Id("fd.menu." + i.Id);
                item.Click += (_, _) => i.Run?.Invoke();
                into.Add(item);
            }
        }
    }

    /// <summary>ActivityMenu: a button of 32 that opens a menu; blue when a filter is on.</summary>
    public static SoftButton MenuButton(AppIcon icon, string title, Func<IReadOnlyList<ActivityMenuItem>> items, bool active = false)
    {
        var b = Button(title, icon: icon, height: 32, primary: active, chevron: true);
        return b.Does(() => ShowMenu(b, items()));
    }

    /// <summary>AUStackedIcon: a card on two others that lean.</summary>
    public static Grid StackedIcon(AppIcon icon)
    {
        Border Card(double angle, double x, double y, double scale) => new Border
        {
            Width = 36, Height = 36, CornerRadius = new CornerRadius(6), Background = Tokens.Brush("AuCard"), BorderBrush = Tokens.Brush("AuHairline"), BorderThickness = new Thickness(1),
            RenderTransformOrigin = new(angle < 0 ? 0 : angle > 0 ? 1 : 0.5, angle == 0 ? 0.5 : 1),
            RenderTransform = new CompositeTransform { Rotation = angle, TranslateX = x, TranslateY = y, ScaleX = scale, ScaleY = scale },
        };
        return new Grid { Margin = new Thickness(0, 0, 0, 24), Width = 52, Children = { Card(-10, -2, -1, 0.84), Card(10, 2, -1, 0.84), Card(0, 0, 0, 1).With(c => c.Child = Kit.Icon(icon, 18, "AuFg")) } }.Decorative();
    }

    /// <summary>The drawing of an empty list of pull requests.</summary>
    public static Viewbox PullRequestDrawing()
    {
        Path Line(string data, double opacity, bool filled = false, bool dashed = false) => new Path
        {
            Data = VectorIcon.Geometry(data), Stroke = Tokens.Brush("AuMuted", opacity), StrokeThickness = 2, StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round,
            Fill = filled ? Tokens.Brush("AuMuted", 0.15) : null,
        }.With(p => { if (dashed) { p.StrokeDashArray = [1, 3.5]; p.StrokeDashCap = PenLineCap.Round; } });
        static string Circle(double x, double y, double r) => FormattableString.Invariant($"M{x - r} {y}a{r} {r} 0 1 0 {2 * r} 0a{r} {r} 0 1 0 {-2 * r} 0z");
        return new Viewbox
        {
            Width = 128, Height = 80,
            Child = new Canvas
            {
                Width = 120, Height = 72,
                Children =
                {
                    Line("M10 58h100", 0.3), Line(Circle(10, 58, 5), 0.6, true), Line(Circle(110, 58, 5), 0.6, true), Line("M30 58c0-18 8-26 24-26h4", 0.6),
                    Line("M90 58c0-18-8-26-24-26h-4", 0.5, dashed: true), Line(Circle(60, 32, 4), 0.45),
                },
            },
        }.Decorative();
    }

    /// <summary>AUEmptyState and ActivityEmptyState.</summary>
    public static EmptyState Empty(string title, string message, UIElement visual, (string Title, Action Run)? action = null, (string Title, Action Run)? secondary = null) =>
        new EmptyState(title, message, visual: visual, action: action, secondary: secondary, titleSize: 20).Pad(0, 0, 0, 48);

    /// <summary>AUCardChrome: the cards of the Usage page.</summary>
    public static Border Card(UIElement content, double padding = 16) => Kit.Box(content, "AuUsageCard", "AuUsageCardBorder", 12, new Thickness(padding));

    /// <summary>
    /// AUListFooter: asks for the next page when it comes on screen, tells the end, or offers to try again.
    /// <paramref name="noun"/>: "issues".
    /// </summary>
    public static FrameworkElement ListFooter(ListPhase phase, string noun, Action more)
    {
        if (phase == ListPhase.Failed)
        {
            var label = Texts.List_FailedLabel.Fill(("noun", noun));
            return new SoftButton
            {
                MinHeight = 36, HorizontalAlignment = HorizontalAlignment.Center, Padding = new Thickness(8, 0, 8, 0),
                Content = Kit.Row(4, Kit.Text(Texts.List_Failed, 12, "AuMuted"), Kit.Text(Texts.Connection_Retry, 12, "AuFg").With(t => t.TextDecorations = Windows.UI.Text.TextDecorations.Underline)),
            }.Does(more).Named(label);
        }
        if (phase == ListPhase.End) return new Border { Height = 36, Child = Kit.Text(Texts.List_End, 12, "AuMuted").With(t => { t.Opacity = 0.8; t.HorizontalAlignment = HorizontalAlignment.Center; }) };
        var ring = new ProgressRing { Width = 16, Height = 16, MinWidth = 0, MinHeight = 0 }.Named(Texts.List_LoadingMore.Fill(("noun", noun)));
        var box = new Border { Height = 36, Child = ring };
        var asked = false;
        box.EffectiveViewportChanged += (_, e) =>
        {
            if (asked || e.BringIntoViewDistanceY > 0) return;
            asked = true;
            more();
        };
        return box;
    }
}

public enum ListPhase { Loading, End, Failed }

/// <summary>AUSwitch: the small switch of the list pages.</summary>
public sealed partial class SmallSwitch : UserControl
{
    private readonly Border track, knob;
    private readonly Action<bool> changed;

    public SmallSwitch(bool on, Action<bool> changed, string label)
    {
        IsOn = on;
        this.changed = changed;
        knob = new Border { Width = 14, Height = 14, CornerRadius = new CornerRadius(7), Background = Tokens.Brush("AuSwitchKnob") };
        track = new Border { Width = 30, Height = 18, CornerRadius = new CornerRadius(9), Padding = new Thickness(2), Child = knob };
        Content = track;
        IsTabStop = true;
        UseSystemFocusVisuals = true;
        CornerRadius = new CornerRadius(9);
        HorizontalAlignment = HorizontalAlignment.Left;
        Tapped += (_, _) => Toggle();
        KeyDown += (_, e) => { if (e.Key is VirtualKey.Space or VirtualKey.Enter) { Toggle(); e.Handled = true; } };
        this.Named(label);
        Paint();
    }

    public bool IsOn { get; private set; }

    private void Toggle()
    {
        IsOn = !IsOn;
        Paint();
        changed(IsOn);
    }

    private void Paint()
    {
        track.Background = Tokens.Brush(IsOn ? "AuBlue" : "AuSwitchOff");
        knob.HorizontalAlignment = IsOn ? HorizontalAlignment.Right : HorizontalAlignment.Left;
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);

    private sealed partial class Peer(SmallSwitch owner) : FrameworkElementAutomationPeer(owner), IToggleProvider
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Button;
        protected override object GetPatternCore(PatternInterface pattern) => pattern == PatternInterface.Toggle ? this : base.GetPatternCore(pattern);
        public ToggleState ToggleState => owner.IsOn ? ToggleState.On : ToggleState.Off;
        public void Toggle() => owner.Toggle();
    }
}
