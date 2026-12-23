using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.System;

namespace Fondation.App.Shell;

/// <summary>
/// The right panel: a tab for each open surface, a blank tab that lists them, and the chosen one below. A
/// surface keeps its view while its tab is open.
/// </summary>
public sealed partial class RightPanelView : UserControl, ITitleBarContent
{
    private readonly AppServices services;
    private readonly ShellViewModel shell;
    private readonly StackPanel tabs = new() { Orientation = Orientation.Horizontal, Spacing = 4 };
    private readonly StackPanel buttons;
    private readonly SoftButton maximize;
    private readonly Grid header;
    private readonly ContentPresenter body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
    private readonly Dictionary<string, UIElement> views = [];

    public RightPanelView(AppServices services)
    {
        this.services = services;
        shell = services.Shell;
        IsTabStop = false;
        var (keys, commands) = (services.Keys, services.Commands);
        var add = SoftButton.OfIcon(AppIcon.Add, keys.WithHint(Texts.Panel_NewTab, "rightPanel.new"), () => commands.Run("rightPanel.new"), iconSize: 14).Named(Texts.Panel_NewTab, "fd.panel.new");
        maximize = SoftButton.OfIcon(AppIcon.Maximize, Texts.Shell_MaximizePanel, () => commands.Run("rightPanel.toggleMaximized"), iconSize: 14).Id("fd.panel.maximize");
        var hide = SoftButton.OfIcon(AppIcon.ToggleRightPanel, keys.WithHint(Texts.Shell_ToggleRightPanel, "rightPanel.toggle"), () => commands.Run("rightPanel.toggle"))
            .Named(Texts.Shell_ToggleRightPanel, "fd.panel.hide");
        buttons = Kit.Row(2, [.. services.Registry.Make(Slot.PanelActions), maximize, hide]);
        var scroller = new ScrollViewer
        {
            Content = Kit.Row(4, tabs, add), HorizontalScrollMode = ScrollMode.Enabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden,
            VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, VerticalAlignment = VerticalAlignment.Center,
        };
        header = Kit.Line(4, ("*", scroller), ("Auto", buttons)).With(g => g.Height = 52);
        TitleBarControls = [scroller, buttons];
        Content = Kit.Stack(0, ("Auto", header), ("*", body)).With(g => g.Background = Tokens.Brush("Canvas"));
        this.Id("fd.panel");
        shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.Panel)) Show(); };
        services.Registry.TabsChanged += Show;
        Show();
    }

    public IReadOnlyList<FrameworkElement> TitleBarControls { get; }

    public void SetCaptionInset(double width) => header.Padding = new Thickness(12, 0, Math.Max(12, width + 4), 0);

    private void Show()
    {
        var panel = shell.Panel;
        var name = panel.Maximized ? Texts.Shell_RestorePanel : services.Keys.WithHint(Texts.Shell_MaximizePanel, "rightPanel.toggleMaximized");
        ((RoleIcon)maximize.Content).Role = panel.Maximized ? AppIcon.Restore : AppIcon.Maximize;
        maximize.Tip(name).Named(panel.Maximized ? Texts.Shell_RestorePanel : Texts.Shell_MaximizePanel);

        tabs.Children.Clear();
        foreach (var id in panel.Tabs)
        {
            if (services.Registry.SurfaceOf(id) is not { } s) continue;
            tabs.Children.Add(Tab("fd.panel.tab." + id, s.Icon, s.TabTitle?.Invoke(services) ?? s.Title, panel.Active == id && !panel.BlankActive,
                () => shell.Panel = shell.Panel.Select(id), () => shell.Panel = shell.Panel.CloseTab(id), s));
        }
        if (panel.BlankShown) tabs.Children.Add(Tab("fd.panel.tab.blank", AppIcon.Add, Texts.Panel_NewTab, panel.BlankActive, () => shell.Panel = shell.Panel.SelectBlank(), () => shell.Panel = shell.Panel.CloseBlank(), null));

        foreach (var gone in views.Keys.Except(panel.Tabs).ToList()) views.Remove(gone);
        if (!panel.Open) return;
        if (panel.ShowsLauncher) { body.Content = Launcher(); return; }
        if (!views.TryGetValue(panel.Active, out var view)) views[panel.Active] = view = services.Registry.SurfaceOf(panel.Active)?.Create(services) ?? new Placeholder(panel.Active);
        if (!ReferenceEquals(body.Content, view)) body.Content = view;
    }

    private Grid Tab(string id, AppIcon icon, string title, bool active, Action choose, Action close, SurfaceSpec? surface)
    {
        var tab = new SoftButton
        {
            MinHeight = 28, CornerRadius = new CornerRadius(6), Padding = new Thickness(6, 0, 24, 0),
            Content = Kit.Row(4, Kit.Icon(icon, 14, active ? "Fg" : "FgMuted"), Kit.Text(title, 12, active ? "Fg" : "FgMuted").With(t => t.MaxWidth = 140)),
        }.Colors(active ? "FgActiveTab" : null, "Fg04").Does(choose).Named(title, id).State(active ? "selected" : "");
        var cross = SoftButton.OfIcon(AppIcon.CloseTab, $"{Texts.Panel_CloseTab}, {title}", close, 16, 10).With(b => { b.HorizontalAlignment = HorizontalAlignment.Right; b.Opacity = active ? 1 : 0; }).Pad(0, 0, 5, 0).Id(id + ".close");
        var both = new Grid { Children = { tab, cross } };
        both.PointerEntered += (_, _) => cross.Opacity = 1;
        both.PointerExited += (_, _) => cross.Opacity = active ? 1 : 0;
        cross.GotFocus += (_, _) => cross.Opacity = 1;
        tab.PointerPressed += (_, _) => { };
        both.PointerReleased += (_, e) => { if (e.GetCurrentPoint(both).Properties.PointerUpdateKind == Microsoft.UI.Input.PointerUpdateKind.MiddleButtonReleased) close(); };
        if (surface is { PopsOut: true })
        {
            var pop = new MenuFlyoutItem { Text = Texts.Panel_OpenInWindow, Icon = Kit.Icon(AppIcon.Open) };
            pop.Click += (_, _) => services.OpenSurfaceWindow(surface);
            var end = new MenuFlyoutItem { Text = Texts.Panel_CloseTab };
            end.Click += (_, _) => close();
            tab.ContextFlyout = new MenuFlyout { Items = { pop, end } };
        }
        return both;
    }

    /// <summary>"Open a surface": the list, and the letter that opens each.</summary>
    private FrameworkElement Launcher()
    {
        var advanced = Rust.IsAdvancedMode(services.Prefs.State);
        var shown = services.Registry.Surfaces.Where(s => advanced || !s.Advanced).ToList();
        var rows = Kit.Column(2, [.. shown.Select(s => SoftButton.OfRow(Kit.Line(10, ("Auto", Kit.Icon(s.Icon, 16)), ("*", Kit.Text(s.Title, 13, "Fg")), ("Auto", Kit.Text(s.Letter.ToString(), 12, "FgMuted")))
            .With(g => g.Padding = new Thickness(10, 0, 10, 0)), () => shell.Panel = shell.Panel.OpenTab(s.Id), 32, 7).Named(s.Title, "fd.panel.launcher." + s.Id))]);
        var all = Kit.Column(12, Kit.Text(Texts.Panel_Surface, 14, "Fg", FontWeights.SemiBold).Heading(2).Pad(10, 0, 0, 0), rows).With(c => { c.Width = 280; c.VerticalAlignment = VerticalAlignment.Center; c.HorizontalAlignment = HorizontalAlignment.Center; });
        all.KeyDown += (_, e) =>
        {
            if (e.Key is < VirtualKey.A or > VirtualKey.Z || shown.Find(s => s.Letter == (char)e.Key) is not { } s) return;
            shell.Panel = shell.Panel.OpenTab(s.Id);
            e.Handled = true;
        };
        all.Loaded += (_, _) => { if (shell.Panel.BlankActive) (rows.Children.FirstOrDefault() as Control)?.Focus(FocusState.Programmatic); };
        return all;
    }
}
