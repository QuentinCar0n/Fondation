using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Shell;

/// <summary>
/// The right panel: a tab for each open surface, a blank tab that lists them, and the chosen one below. A
/// surface keeps its view while its tab is open.
/// </summary>
public sealed partial class RightPanelView : GroupView, ITitleBarContent
{
    private readonly AppServices services;
    private readonly ShellViewModel shell;
    private readonly PanelTabStrip strip;
    private readonly SoftButton maximize;
    private readonly Grid header;
    private readonly ContentPresenter body = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
    private readonly Dictionary<string, UIElement> views = [];
    private SurfaceLauncher? launcher;

    public RightPanelView(AppServices services)
    {
        this.services = services;
        shell = services.Shell;
        IsTabStop = false;
        var (keys, commands) = (services.Keys, services.Commands);
        strip = new PanelTabStrip(services);
        maximize = SoftButton.OfIcon(AppIcon.Maximize, Texts.Shell_MaximizePanel, () => commands.Run("rightPanel.toggleMaximized"), iconSize: 15).Id("fd.panel.maximize");
        var hide = SoftButton.OfIcon(AppIcon.ToggleRightPanel, keys.WithHint(Texts.Shell_ToggleRightPanel, "rightPanel.toggle"), () => commands.Run("rightPanel.toggle"), iconSize: 15, active: true)
            .Named(Texts.Shell_ToggleRightPanel, "fd.panel.hide");
        var rule = new Border { Width = 1, Height = 16, Background = Tokens.Brush("FgMuted", 0.25), Margin = new Thickness(4, 0, 4, 0) };
        var buttons = Kit.Row(2, [.. services.Registry.Make(Slot.PanelActions), maximize, rule, hide]).With(r => r.VerticalAlignment = VerticalAlignment.Center);
        header = Kit.Line(8, ("*", strip), ("Auto", buttons)).With(g => g.Height = 52);
        TitleBarControls = [.. strip.Controls, buttons];
        Content = Kit.Stack(0, ("Auto", header), ("Auto", Kit.Box(null).With(b => { b.Height = 1; b.Background = Tokens.Brush("FgMuted", 0.12); })), ("*", body)).With(g => g.Background = Tokens.Brush("Canvas"));
        this.Id("fd.panel");
        shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.Panel)) Show(); };
        services.Registry.TabsChanged += Show;
        services.Prefs.Changed += key => { if (services.Registry.Surfaces.Any(s => s.NameKey == key)) services.Post(Show); };
        Show();
    }

    public IReadOnlyList<FrameworkElement> TitleBarControls { get; }

    public void SetCaptionInset(double width) => header.Padding = new Thickness(8, 0, Math.Max(10, width + 4), 0);

    private void Show()
    {
        var panel = shell.Panel;
        var (name, tip) = panel.Maximized ? (Texts.Shell_RestorePanel, Texts.Shell_RestorePanel) : (Texts.Shell_MaximizePanel, services.Keys.WithHint(Texts.Shell_MaximizePanel, "rightPanel.toggleMaximized"));
        ((RoleIcon)maximize.Content).Role = panel.Maximized ? AppIcon.Restore : AppIcon.Maximize;
        maximize.Background = panel.Maximized ? Tokens.Brush("FgActive") : Tokens.Clear;
        maximize.Tip(tip).Named(name);

        strip.Show();
        this.Named(panel.Tabs.Count == 0 && !panel.BlankActive ? Texts.Panel_Name : Texts.Panel_NameOf.Fill(("tab", panel.BlankActive ? Texts.Panel_NewTab : strip.LabelOf(panel.Active))));

        foreach (var gone in views.Keys.Except(panel.Tabs).ToList()) views.Remove(gone);
        if (!panel.Open) return;
        if (panel.ShowsLauncher)
        {
            if (body.Content is not SurfaceLauncher) body.Content = launcher ??= new SurfaceLauncher(services);
            else launcher?.TakeFocus();
            return;
        }
        if (!views.TryGetValue(panel.Active, out var view)) views[panel.Active] = view = services.Registry.SurfaceOf(panel.Active)?.Create(services) ?? new Placeholder(panel.Active);
        if (!ReferenceEquals(body.Content, view)) body.Content = view;
    }
}
