using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Windows.System;

namespace Fondation.App.Controls;

/// <summary>What the rows of a settings page share: the search that marks their titles.</summary>
public static class SettingsSearch
{
    private static string query = "";
    public static event Action? Changed;

    /// <summary>What is typed in the search of the settings; every title marks it.</summary>
    public static string Query
    {
        get => query;
        set { if (query == value) return; query = value; Changed?.Invoke(); }
    }

    /// <summary>The id a search result scrolls to: the title in small letters.</summary>
    public static string Anchor(string title) => "srow:" + title.ToLowerInvariant();

    internal static TextBlock Title(string text, double size = 14)
    {
        var block = Highlight.Text(text, query, size, wrap: true);
        void Mark() => Highlight.Set(block, query);
        return block.While(() => { Changed += Mark; Mark(); }, () => Changed -= Mark);
    }
}

/// <summary>The long explanations of the open page: they are behind its info button, not over the rows (PageInfo).</summary>
public static class PageNotes
{
    public static List<(string Title, string Text)> List { get; } = [];

    internal static void Add(string title, string text)
    {
        if (!List.Contains((title, text))) List.Add((title, text));
    }
}

/// <summary>
/// A group of rows with its title (SSection): <c>new SettingsSection("Sidebar") { rows }</c>. A line between two rows.
/// </summary>
public sealed partial class SettingsSection : UserControl, System.Collections.IEnumerable
{
    private readonly StackPanel rows = new();
    private readonly double inset;
    private readonly List<(Border? Line, UIElement Row)> lines = [];

    /// <param name="flush">No box and full lines: the detail pane of a provider.</param>
    public SettingsSection(string title = "", string subtitle = "", AppIcon icon = AppIcon.None, UIElement? accessory = null, double gap = 24, bool flush = false)
    {
        inset = flush ? 0 : 12;
        if (subtitle.Length > 0 && Rust.SplitPageInfo(subtitle) is { more: { } more } split)
        {
            PageNotes.Add(title, more);
            subtitle = split.inline ?? "";
        }
        var head = title.Length + subtitle.Length == 0 && accessory is null ? null : Kit.Column(2,
            title.Length == 0 && accessory is null ? null : Kit.Line(8,
                ("Auto", icon == AppIcon.None ? null : Kit.Icon(icon, 14, "SettingsMuted")),
                ("*", Kit.Text(title, 13, "SettingsMuted", FontWeights.SemiBold).Heading(2)), ("Auto", accessory)).With(g => g.MinHeight = 22),
            subtitle.Length == 0 ? null : Kit.Text(subtitle, 12, "SettingsNavMuted", wrap: true)).Pad(12, 0, 12, 6);
        var body = flush ? (FrameworkElement)rows : Kit.Box(rows, "GroupFill", "GroupBorder", 10);
        Content = Kit.Column(0, head, body);
        Margin = new Thickness(0, 0, 0, gap);
        IsTabStop = false;
        if (title.Length > 0) this.Named(title);
    }

    public void Add(UIElement row)
    {
        var line = rows.Children.Count > 0 ? Kit.Rule("SettingsRowDivider", inset) : null;
        if (line is not null) rows.Children.Add(line);
        rows.Children.Add(row);
        lines.Add((line, row));
        // A row that hides takes its line with it.
        row.RegisterPropertyChangedCallback(VisibilityProperty, (_, _) => Rule());
        if (row.Visibility == Visibility.Collapsed) Rule();
    }

    private void Rule()
    {
        var first = true;
        foreach (var (line, row) in lines)
        {
            var shown = row.Visibility == Visibility.Visible;
            line?.Shown(shown && !first);
            if (shown) first = false;
        }
    }

    public void Clear()
    {
        rows.Children.Clear();
        lines.Clear();
    }

    public System.Collections.IEnumerator GetEnumerator() => rows.Children.GetEnumerator();
}

/// <summary>One setting: a title, a sentence, and its control at the end of the line (SRow).</summary>
public sealed partial class SettingsRow : UserControl
{
    private readonly TextBlock detail;
    private readonly StackPanel heading;

    public SettingsRow(string title, string detail = "", FrameworkElement? control = null, AppIcon icon = AppIcon.None, string badge = "", UIElement? extra = null)
    {
        Title = title;
        this.detail = Kit.Text(detail, 13, "SettingsMuted", wrap: true).With(t => { t.MaxWidth = 640; t.HorizontalAlignment = HorizontalAlignment.Left; }).Shown(detail.Length > 0);
        heading = Kit.Row(7, icon == AppIcon.None ? null : Kit.Icon(icon, 14, "SettingsMuted"), SettingsSearch.Title(title), badge.Length == 0 ? null : new Pill(badge), extra)
            .With(r => r.MinHeight = 20);
        Content = Kit.Line(24, ("*", Kit.Column(2, heading, this.detail).With(c => c.VerticalAlignment = VerticalAlignment.Center)),
            ("Auto", control?.With(c => c.VerticalAlignment = VerticalAlignment.Center))).With(g => { g.Padding = new Thickness(12, 8, 12, 8); g.MinHeight = 36; });
        IsTabStop = false;
        this.Id(SettingsSearch.Anchor(title));
        if (control is not null && AutomationProperties.GetName(control).Length == 0) AutomationProperties.SetName(control, title);
        if (control is not null && detail.Length > 0) AutomationProperties.SetHelpText(control, detail);
    }

    public string Title { get; }

    public string Detail
    {
        get => detail.Text;
        set { detail.Text = value; detail.Shown(value.Length > 0); }
    }

    /// <summary>The arrow after the title while the value is not the default (SResetIcon).</summary>
    public SettingsRow WithReset(string label, Func<bool> changed, Action reset, Action<Action> follow)
    {
        var arrow = SoftButton.OfIcon(AppIcon.Reset, label, reset, 18, 12, "SettingsMuted").Shown(changed());
        heading.Children.Insert(heading.Children.Count > 0 ? 1 : 0, arrow);
        follow(() => arrow.Shown(changed()));
        return this;
    }
}

/// <summary>A row whose content is under its text (SStackRow); it can fold (SDetailsRow, SDisclosureRow).</summary>
public sealed partial class SettingsStackRow : UserControl
{
    public SettingsStackRow(string title, string detail, UIElement content, UIElement? accessory = null, bool collapsible = false, bool insetContent = true, bool open = false)
    {
        IsTabStop = false;
        this.Id(SettingsSearch.Anchor(title));
        if (!collapsible)
        {
            Content = Kit.Column(10, Kit.Line(24, ("*", Kit.Column(2, SettingsSearch.Title(title), detail.Length == 0 ? null : Kit.Text(detail, 13, "SettingsMuted", wrap: true))),
                ("Auto", accessory)), content).With(c => { c.Padding = new Thickness(12, 10, 12, 10); c.MinHeight = 36; });
            return;
        }
        var chevron = Kit.Icon(AppIcon.Next, 11, "SettingsMuted");
        var body = new Border { Child = content, Padding = insetContent ? new Thickness(12, 0, 12, 12) : new Thickness(0, 0, 0, 4) }.Shown(open);
        var head = SoftButton.OfRow(Kit.Line(8, ("Auto", SettingsSearch.Title(title)), ("*", Kit.Text(detail, 13, "SettingsMuted")), ("Auto", chevron))
            .With(g => g.Padding = new Thickness(12, 0, 12, 0)), height: 40, radius: 0);
        var name = detail.Length == 0 ? title : $"{title}, {detail}";
        void Say() => head.Named(name).State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        head.Does(() =>
        {
            open = !open;
            body.Shown(open);
            if (open) Motion.FadeIn(body);
            Motion.Turn(chevron, open ? 90 : 0);
            Say();
        });
        Say();
        if (open) Motion.Turn(chevron, 90);
        Content = Kit.Column(0, accessory is null ? head : new Grid { Children = { head, new Border { Child = accessory, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 0, 32, 0) } } }, body);
    }

    /// <summary>"Advanced": the rows that few need (SAdvanced).</summary>
    public static UIElement Advanced(params UIElement[] rows) => Advanced(false, rows);

    public static UIElement Advanced(bool shown, params UIElement[] rows)
    {
        var chevron = Kit.Icon(AppIcon.Next, 10, "SettingsMuted");
        var body = new StackPanel().Shown(shown);
        foreach (var r in rows) { body.Children.Add(Kit.Rule("SettingsRowDivider")); body.Children.Add(r); }
        var head = SoftButton.OfRow(Kit.Row(6, chevron, Kit.Text(Texts.Setting_Advanced, 13, "SettingsMuted", FontWeights.Medium)).With(r => r.Padding = new Thickness(16, 0, 16, 0)), height: 40, radius: 0)
            .Named(Texts.Setting_Advanced).State(shown ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        if (shown) Motion.Turn(chevron, 90);
        return Kit.Column(0, head.Does(() =>
        {
            var open = body.Visibility == Visibility.Collapsed;
            body.Shown(open);
            Motion.Turn(chevron, open ? 90 : 0);
            head.State(open ? Texts.Setting_Expanded : Texts.Setting_Collapsed);
        }), body);
    }
}

/// <summary>A short choice shown whole (SSegmented, and the tabs of the Usage page with <c>tabs</c>).</summary>
public sealed partial class Segmented : UserControl
{
    private readonly List<(string Id, SoftButton Button, TextBlock Text)> parts = [];
    private readonly bool tabs;
    private string value;

    public Segmented(IReadOnlyList<(string Id, string Title)> options, string value, Action<string> changed, string label = "", bool tabs = false)
    {
        this.value = value;
        this.tabs = tabs;
        var line = new Grid { ColumnSpacing = tabs ? 2 : 0 };
        foreach (var (id, title) in options)
        {
            var text = Kit.Text(title, tabs ? 14 : 13, tabs ? "AuMuted" : "SegmentText", tabs ? FontWeights.Medium : FontWeights.Normal);
            var b = new SoftButton { MinHeight = 24, CornerRadius = new CornerRadius(tabs ? 6 : 5.5), Padding = new Thickness(tabs ? 11 : 12, 0, tabs ? 11 : 12, 0), Content = text, HorizontalAlignment = HorizontalAlignment.Stretch };
            b.Does(() => Choose(id, changed));
            b.Named(title);
            line.ColumnDefinitions.Add(new ColumnDefinition { Width = tabs ? GridLength.Auto : new GridLength(1, GridUnitType.Star) });
            Grid.SetColumn(b, line.ColumnDefinitions.Count - 1);
            line.Children.Add(b);
            parts.Add((id, b, text));
        }
        // All as wide as the widest label.
        if (!tabs) line.Loaded += (_, _) => { var w = parts.Max(p => p.Button.DesiredSize.Width); foreach (var p in parts) p.Button.MinWidth = Math.Ceiling(w); };
        Content = Kit.Box(line, tabs ? "AuTabTrack" : "SegmentTrack", radius: tabs ? 8 : 5.5, padding: new Thickness(tabs ? 2 : 0));
        HorizontalAlignment = HorizontalAlignment.Left;
        IsTabStop = false;
        KeyDown += (_, e) =>
        {
            var by = e.Key switch { VirtualKey.Left => -1, VirtualKey.Right => 1, _ => 0 };
            var at = parts.FindIndex(p => p.Id == this.value) + by;
            if (by == 0 || at < 0 || at >= parts.Count) return;
            Choose(parts[at].Id, changed);
            parts[at].Button.Focus(FocusState.Keyboard);
            e.Handled = true;
        };
        if (label.Length > 0) this.Named(label);
        Paint();
    }

    public string Value
    {
        get => value;
        set { this.value = value; Paint(); }
    }

    private void Choose(string id, Action<string> changed)
    {
        if (value == id) return;
        value = id;
        Paint();
        changed(id);
    }

    private void Paint()
    {
        foreach (var (id, button, text) in parts)
        {
            var on = id == value;
            if (tabs) button.Colors(on ? "AuTabThumb" : null, "SegmentHover");
            else button.Colors(on ? "Accent" : null, "SegmentHover");
            text.Foreground = Tokens.Brush(on ? tabs ? "AuFg" : "OnAccent" : tabs ? "AuMuted" : "SegmentText");
            AutomationProperties.SetItemStatus(button, on ? "selected" : "");
        }
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);

    /// <summary>One value for the screen reader and the tests: the chosen option.</summary>
    private sealed partial class Peer(Segmented owner) : FrameworkElementAutomationPeer(owner), IValueProvider
    {
        protected override AutomationControlType GetAutomationControlTypeCore() => AutomationControlType.Tab;
        protected override string GetClassNameCore() => nameof(Segmented);
        protected override object GetPatternCore(PatternInterface pattern) => pattern == PatternInterface.Value ? this : base.GetPatternCore(pattern);
        public bool IsReadOnly => false;
        public string Value => owner.parts.Find(p => p.Id == owner.value).Text?.Text ?? "";
        public void SetValue(string title)
        {
            var part = owner.parts.Find(p => p.Text.Text == title);
            if (part.Button is not null) new ButtonAutomationPeer(part.Button).Invoke();
        }
    }
}
