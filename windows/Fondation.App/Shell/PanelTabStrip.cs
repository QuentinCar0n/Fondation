using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Surfaces;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Fondation.App.Shell;

/// <summary>
/// The tabs of the right panel (PanelTabStrip): one chip for each open surface, then the blank tab, then "+". Two
/// arrows step through them when they do not all fit.
/// </summary>
internal sealed partial class PanelTabStrip : UserControl
{
    private const string Blank = "";
    private const double ArrowsWidth = 46;
    private readonly AppServices services;
    private readonly ShellViewModel shell;
    private readonly StackPanel tabs = new() { Orientation = Orientation.Horizontal, Spacing = 4 };
    private readonly ScrollViewer scroller;
    private readonly StackPanel arrows;
    private readonly SoftButton left, right, add;
    private readonly Dictionary<string, SoftButton> chips = [];
    private bool renaming;
    private string drawn = "";
    private int target;

    public PanelTabStrip(AppServices services)
    {
        this.services = services;
        shell = services.Shell;
        IsTabStop = false;
        scroller = new ScrollViewer
        {
            Content = tabs, HorizontalScrollMode = ScrollMode.Enabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden, IsTabStop = false,
            VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalAlignment = VerticalAlignment.Center,
        };
        left = Arrow(AppIcon.Previous, Texts.Panel_ScrollLeft, -1);
        right = Arrow(AppIcon.Next, Texts.Panel_ScrollRight, 1);
        arrows = Kit.Row(0, left, right).With(r => { r.Padding = new Thickness(6, 0, 0, 0); r.Background = Tokens.Brush("Canvas"); r.HorizontalAlignment = HorizontalAlignment.Right; r.VerticalAlignment = VerticalAlignment.Center; })
            .Named(Texts.Panel_ScrollTabs, "fd.panel.tabs.scroll").Shown(false);
        add = SoftButton.OfIcon(AppIcon.Add, Texts.Panel_NewTab, () => shell.Panel = shell.Panel.OpenBlank(), iconSize: 14).Named(Texts.Panel_NewTab, "fd.panel.newTab");
        // The strip is as wide as its tabs: "+" stays beside the last one.
        var line = Kit.Line(4, ("Auto", new Grid { Children = { scroller, arrows } }), ("Auto", add), ("*", null));
        Content = line;
        SizeChanged += (_, _) => { scroller.MaxWidth = Math.Max(0, ActualWidth - 32); Overflow(); };
        tabs.SizeChanged += (_, _) => Overflow();
        scroller.ViewChanged += (_, _) => Overflow();
    }

    /// <summary>What takes the clicks in the title bar.</summary>
    public IReadOnlyList<FrameworkElement> Controls => [scroller, arrows, add];

    private SoftButton Arrow(AppIcon icon, string name, int step) =>
        SoftButton.OfIcon(icon, name, () => Step(step), 20, 10).Id(step < 0 ? "fd.panel.tabs.left" : "fd.panel.tabs.right");

    private void Overflow()
    {
        // The last tab must come out from under the arrows: room for them at the end.
        var over = tabs.ActualWidth - tabs.Padding.Right > scroller.MaxWidth + 1 && scroller.MaxWidth > 0;
        arrows.Shown(over);
        var room = over ? ArrowsWidth : 0;
        if (tabs.Padding.Right != room) tabs.Padding = new Thickness(0, 0, room, 0);
        if (!over) return;
        left.IsEnabled = scroller.HorizontalOffset > 1;
        right.IsEnabled = scroller.HorizontalOffset < scroller.ScrollableWidth - 1;
        foreach (var b in new[] { left, right }) b.Opacity = b.IsEnabled ? 1 : 0.4;
    }

    private void Step(int by)
    {
        target = Math.Clamp(target + by, 0, Math.Max(0, tabs.Children.Count - 1));
        // To the left: its start at the edge. To the right: its end clear of the arrows.
        Reveal((FrameworkElement)tabs.Children[target], by);
    }

    private void Reveal(FrameworkElement tab, int side)
    {
        var start = tab.TransformToVisual(tabs).TransformPoint(default).X;
        var end = start + tab.ActualWidth + tabs.Padding.Right;
        double at = scroller.HorizontalOffset, width = scroller.ActualWidth;
        if (side < 0 || (side == 0 && start < at)) at = start;
        else if (side > 0 || end > at + width) at = Math.Max(0, end - width);
        scroller.ChangeView(at, null, null, Motion.Reduced);
    }

    public string LabelOf(string id) => services.Registry.SurfaceOf(id) is { } s ? services.TabLabel(s) : id;

    public void Show()
    {
        var panel = shell.Panel;
        add.Tip(services.Keys.WithHint(Texts.Panel_NewTab, "rightPanel.new"));
        // The chips are made again only when one of them says something else.
        var state = $"{string.Join('|', panel.Tabs.Select(LabelOf))} {string.Join('|', panel.Tabs)} {panel.Active} {panel.BlankShown} {panel.BlankActive} {renaming}";
        if (state == drawn) return;
        drawn = state;
        var focused = chips.Values.Any(c => c.FocusState != FocusState.Unfocused);
        chips.Clear();
        tabs.Children.Clear();
        for (var i = 0; i < panel.Tabs.Count; i++) if (services.Registry.SurfaceOf(panel.Tabs[i]) is { } s) tabs.Children.Add(Surface(s, i, panel));
        if (panel.BlankShown)
        {
            var menu = new MenuFlyout { Items = { Item(Texts.Panel_Close, () => shell.Panel = shell.Panel.CloseBlank()) } };
            tabs.Children.Add(Chip(Blank, "new", AppIcon.Add, Texts.Panel_NewTab, null, panel.BlankActive, () => shell.Panel = shell.Panel.SelectBlank(), () => shell.Panel = shell.Panel.CloseBlank(), menu));
        }
        var active = panel.BlankActive ? Blank : panel.Active;
        if (!chips.TryGetValue(active, out var now)) return;
        target = tabs.Children.IndexOf((UIElement)now.Parent);
        now.Loaded += (_, _) =>
        {
            Overflow();
            scroller.UpdateLayout();
            Reveal((FrameworkElement)now.Parent, 0);
            if (focused) now.Focus(FocusState.Programmatic);
        };
    }

    private Grid Surface(SurfaceSpec s, int index, PanelTabs panel)
    {
        var (id, label) = (s.Id, services.TabLabel(s));
        void Close() => shell.Panel = shell.Panel.CloseTab(id);
        var menu = new MenuFlyout();
        foreach (var (title, run) in s.TabMenu?.Invoke(services) ?? (id == "browser" ? Browser() : [])) menu.Items.Add(Item(title, run));
        if (s.NameKey is not null) menu.Items.Add(Item(Texts.Panel_Rename, () => Rename(true)));
        menu.Items.Add(Item(Texts.Panel_Close, Close));
        menu.Items.Add(Item(Texts.Panel_CloseOthers, panel.Tabs.Count > 1 ? () => shell.Panel = shell.Panel.CloseOthers(id) : null));
        menu.Items.Add(Item(Texts.Panel_CloseRight, index < panel.Tabs.Count - 1 ? () => shell.Panel = shell.Panel.CloseToRight(id) : null));
        menu.Items.Add(Item(Texts.Panel_CloseAll, () => shell.Panel = shell.Panel.CloseAll()));
        if (s.PopsOut)
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            menu.Items.Add(Item(Texts.Panel_OpenInWindow, () => services.OpenSurfaceWindow(s)));
        }
        var field = renaming && s.NameKey is not null ? NameField(s, label) : null;
        var chip = Chip(id, id, s.Icon, label, field, panel.Active == id && !panel.BlankActive, () => shell.Panel = shell.Panel.Select(id), Close, menu);
        if (s.NameKey is not null) chip.DoubleTapped += (_, _) => Rename(true);
        return chip;
    }

    /// <summary>The Mac names "Duplicate" and never wired it: the line stays off.</summary>
    private IEnumerable<(string, Action?)> Browser()
    {
        if (services.Offer is not { } offer) return [];
        return [(Texts.Panel_Duplicate, null), (offer.BrowserMuted ? Texts.Panel_Unmute : Texts.Panel_Mute, () => { offer.BrowserMuted = !offer.BrowserMuted; Show(); })];
    }

    private static MenuFlyoutItem Item(string title, Action? run)
    {
        var item = new MenuFlyoutItem { Text = title, IsEnabled = run is not null };
        if (run is not null) item.Click += (_, _) => run();
        return item;
    }

    private Grid Chip(string key, string id, AppIcon icon, string title, TextBox? field, bool active, Action choose, Action close, MenuFlyout menu)
    {
        var ink = active ? "Fg" : "FgMuted";
        var tab = new SoftButton
        {
            MinHeight = 28, CornerRadius = new CornerRadius(6), Padding = new Thickness(6, 0, 26, 0), ContextFlyout = menu,
            Content = Kit.Row(4, new Border { Width = 16, Height = 16, Child = Kit.Icon(icon, 12, ink) }, field is null ? Kit.Text(title, 12, ink) : null),
        }.Colors(active ? "FgActiveTab" : null, active ? "FgActiveTab" : "Fg04").Does(choose).Named(title, "fd.panel.tab." + id).State(active ? Texts.Question_Selected : "").Chosen(active);
        chips[key] = tab;
        var name = Texts.Panel_CloseTab.Fill(("title", title));
        var cross = SoftButton.OfIcon(AppIcon.CloseTab, name, close, 16, 9).Named(name, "fd.panel.tabClose." + id)
            .With(b => { b.HorizontalAlignment = HorizontalAlignment.Right; b.VerticalAlignment = VerticalAlignment.Center; b.Margin = new Thickness(0, 0, 6, 0); b.CornerRadius = new CornerRadius(4); });
        // The blank tab keeps its cross while it is chosen.
        var rest = key == Blank && active ? 1.0 : 0.0;
        cross.Opacity = rest;
        var both = new Grid { Children = { tab, cross } };
        if (field is not null) both.Children.Add(field);
        both.PointerEntered += (_, _) => cross.Opacity = 1;
        both.PointerExited += (_, _) => cross.Opacity = cross.FocusState == FocusState.Unfocused ? rest : 1;
        cross.GotFocus += (_, _) => cross.Opacity = 1;
        cross.LostFocus += (_, _) => cross.Opacity = rest;
        both.PointerReleased += (_, e) => { if (e.GetCurrentPoint(both).Properties.PointerUpdateKind == Microsoft.UI.Input.PointerUpdateKind.MiddleButtonReleased) close(); };
        return both;
    }

    private void Rename(bool on)
    {
        renaming = on;
        Show();
    }

    /// <summary>"Device tab name": Enter and leaving the field keep it, Escape does not; an empty one is the name of the surface.</summary>
    private TextBox NameField(SurfaceSpec s, string label)
    {
        var field = new TextBox
        {
            Text = label, FontSize = 12, Width = 110, Height = 20, MinHeight = 0, MinWidth = 0, Padding = new Thickness(4, 1, 4, 0), CornerRadius = new CornerRadius(4), BorderThickness = new Thickness(1),
            Background = Tokens.Brush("Fg06"), BorderBrush = Tokens.Brush("Fg", 0.2), Foreground = Tokens.Brush("Fg"), Margin = new Thickness(26, 0, 26, 0),
        }.Named(Texts.Panel_DeviceName, "fd.panel.tabName");
        var done = false;
        void End(bool keep)
        {
            if (done) return;
            done = true;
            if (keep) services.Prefs.Set(s.NameKey!, field.Text.Trim());
            Rename(false);
        }
        field.KeyDown += (_, e) =>
        {
            if (e.Key is not (VirtualKey.Enter or VirtualKey.Escape)) return;
            e.Handled = true;
            End(e.Key == VirtualKey.Enter);
        };
        field.Loaded += (_, _) => { field.Focus(FocusState.Programmatic); field.SelectAll(); field.LostFocus += (_, _) => End(true); };
        return field;
    }
}
