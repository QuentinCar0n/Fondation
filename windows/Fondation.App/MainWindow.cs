using Fondation.App.Commands;
using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Platform;
using Fondation.App.Settings;
using Fondation.App.Shell;
using Fondation.App.Theme;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using uniffi.fondation_client_core;
using Windows.Graphics;

namespace Fondation.App;

/// <summary>
/// The main window (FondationMacRootView): sidebar, content, right panel, and what is open above them. This
/// class holds what is of the window: its place, its title bar, its columns, its focus, its end.
/// </summary>
public sealed partial class MainWindow : Window
{
    /// <summary>The right panel is 539 wide, and leaves this much to the content.</summary>
    private const double PanelWidth = 539, MinContent = 320;

    private readonly AppServices services;
    private readonly ShellViewModel shell;
    private readonly SidebarView sidebar;
    private readonly ContentView content;
    private readonly RightPanelView panel;
    private readonly Grid root, columns;
    private readonly ColumnDefinition sidebarColumn = new(), contentColumn = new() { Width = new GridLength(1, GridUnitType.Star) }, panelColumn = new();
    private readonly Border sidebarLine, panelLine;
    private readonly ResizeGrip grip;
    private readonly TrayIcon tray;
    private readonly AwakeRequest awake = new("Fondation agents are actively running");
    private double sidebarWidth;
    private RectInt32 restored;
    private bool quitting, closed;

    public MainWindow(AppServices services)
    {
        this.services = services;
        shell = services.Shell;
        Title = services.Reader.WindowTitle;
        SystemBackdrop = new MicaBackdrop();
        sidebar = new SidebarView(services);
        content = new ContentView(services);
        panel = new RightPanelView(services);
        sidebarWidth = Math.Clamp(services.Prefs.Number(ShellViewModel.SidebarWidthKey, AppSettings.UsualSidebar), AppSettings.MinSidebar, AppSettings.MaxSidebar);
        sidebarLine = new Border { Width = 1, Background = Tokens.Brush("PanelDivider") };
        panelLine = new Border { Width = 1, Background = Tokens.Brush("PanelDivider") };
        grip = new ResizeGrip(Texts.Shell_ResizeSidebar, AppSettings.MinSidebar, AppSettings.MaxSidebar, AppSettings.UsualSidebar, () => sidebarWidth, (width, last) =>
        {
            sidebarWidth = Math.Round(width);
            sidebarColumn.Width = new GridLength(sidebarWidth);
            if (last) { services.Prefs.Set(ShellViewModel.SidebarWidthKey, sidebarWidth); ApplyColumns(); }
        }).With(g => { g.Width = 8; g.HorizontalAlignment = HorizontalAlignment.Center; }).Pad(-4, 52, -4, 0).Id("fd.sidebar.grip");

        // The band the window is dragged by; what can be clicked in it is cut out below.
        var band = new Grid { Height = 52, VerticalAlignment = VerticalAlignment.Top, Background = Tokens.Clear };
        columns = new Grid
        {
            ColumnDefinitions = { sidebarColumn, new ColumnDefinition { Width = GridLength.Auto }, contentColumn, new ColumnDefinition { Width = GridLength.Auto }, panelColumn },
        };
        Grid.SetColumnSpan(band, 5);
        columns.Children.Add(band);
        foreach (var (view, column) in new (FrameworkElement, int)[] { (sidebar, 0), (sidebarLine, 1), (content, 2), (panelLine, 3), (panel, 4), (grip, 1) })
        {
            Grid.SetColumn(view, column);
            columns.Children.Add(view);
        }
        var bar = new CompatibilityBar(services);
        var window = new Grid().Fill(services.Registry.Make(Slot.Window));
        root = new Grid
        {
            Children = { Kit.Stack(0, ("Auto", bar), ("*", columns)), window, new OverlayHost(services), new Notices.ToastHost(services), new QuitHint(services.Quit) },
        };
        Content = root;

        ExtendsContentIntoTitleBar = true;
        AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        AppWindow.SetIcon(IconFile);
        SetTitleBar(band);
        services.Theme.Attach(this);
        Place();
        _ = new KeyRouter(services, root);
        ApplyColumns();
        shell.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName is nameof(ShellViewModel.SidebarVisible) or nameof(ShellViewModel.Panel)) { ApplyColumns(); Slide(e.PropertyName); }
            if (e.PropertyName == nameof(ShellViewModel.AnyWorking)) KeepAwake();
        };
        services.Daemon.Changed += KeepAwake;
        root.SizeChanged += (_, _) => ApplyColumns();
        root.LayoutUpdated += (_, _) => CutTitleBar();
        AppWindow.Changed += (_, e) => { if (e.DidPositionChange || e.DidSizeChange) RememberBounds(); };

        services.Reader.TitleChanged += () => Title = services.Reader.WindowTitle;
        services.Reader.Said += Say;
        tray = new TrayIcon(Handle, IconFile, TrayMenu, id => services.Commands.Run(id), ShowInFront);
        services.Commands.Handle("window.show", ShowInFront);
        services.Commands.Handle("quit.now", Quit);
        AppWindow.Closing += (_, e) =>
        {
            SavePlace();
            // Closed, the app stays beside the clock: the agents go on, and the icon opens it again.
            if (quitting || !tray.Shown) { services.Composer?.Keep(); return; }
            e.Cancel = true;
            AppWindow.Hide();
            if (services.Settings.Current.ToldAboutTray) return;
            services.Settings.Update(s => s with { ToldAboutTray = true });
            tray.Tell(Texts.Tray_StillRunning, Texts.Tray_StillRunningDetail);
        };
        Closed += (_, _) => { closed = true;  tray.Dispose(); awake.Dispose(); };
        if (services.Keys.Invalid) TellInvalidKeys();
        else services.Keys.Changed += () => { if (services.Keys.Invalid) TellInvalidKeys(); };
    }

    private static string IconFile => System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "Fondation.ico");

    private nint Handle => WinRT.Interop.WindowNative.GetWindowHandle(this);

    private double Scale => root.XamlRoot?.RasterizationScale ?? GetDpiForWindow(Handle) / 96.0;

    public void ShowInFront()
    {
        AppWindow.Show();
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } p) p.Restore();
        Activate();
        SetForegroundWindow(Handle);
    }

    public void Quit()
    {
        quitting = true;
        services.Composer?.Keep();
        Close();
    }

    private IReadOnlyList<MenuEntry> TrayMenu() =>
    [
        new(Texts.Shell_Open, "window.show"), new(Texts.Menu_NewChat, "tray.newChat"), new(Texts.Menu_Settings, "tray.settings"),
        .. services.TrayItems.SelectMany(i => i()).Prepend(MenuEntry.Separator), MenuEntry.Separator, new(Texts.Menu_Quit, "quit.now"),
    ];

    private void TellInvalidKeys() => services.Toasts.Show(ToastKind.Warning, Texts.Keys_Invalid, Texts.Keys_InvalidDetail.Fill(("path", services.Keys.File)),
        new ToastAction(Texts.Keys_OpenFileAction, () => { if (services.Keys.EnsureFile()) services.OpenFile(services.Keys.File); }), stays: true);

    private void KeepAwake() => awake.Set(shell.AnyWorking && services.Daemon.KeepAwakeWhileWorking);

    private void Say(string words)
    {
        if (AutomationPeer.ListenerExists(AutomationEvents.LiveRegionChanged) && (FrameworkElementAutomationPeer.FromElement(content) ?? FrameworkElementAutomationPeer.CreatePeerForElement(content)) is { } peer)
        {
            peer.RaiseNotificationEvent(AutomationNotificationKind.ActionCompleted, AutomationNotificationProcessing.All, words, "fd.thread.announcement");
        }
    }

    // Focus

    /// <summary>F6: from one pane to the next, around.</summary>
    public void FocusPane(bool forward)
    {
        List<FrameworkElement> panes = [.. new FrameworkElement[] { sidebar, content, panel }.Where(p => p.Visibility == Visibility.Visible)];
        var at = -1;
        for (var e = FocusManager.GetFocusedElement(root.XamlRoot) as DependencyObject; e is not null && at < 0; e = VisualTreeHelper.GetParent(e)) at = panes.IndexOf((e as FrameworkElement)!);
        for (var i = 1; i <= panes.Count; i++)
        {
            var pane = panes[((at < 0 ? forward ? -1 : 0 : at) + (forward ? i : -i) + 2 * panes.Count) % panes.Count];
            if (FocusManager.FindFirstFocusableElement(pane) is Control first && first.Focus(FocusState.Keyboard)) return;
        }
    }

    // Place and size

    private void Place()
    {
        var displays = DisplayArea.FindAll();
        var main = DisplayArea.Primary;
        var areas = new List<ScreenArea> { Of(main) };
        // By index: enumerating this list throws in WinRT.
        for (var i = 0; i < displays.Count; i++) if (displays[i].DisplayId.Value != main.DisplayId.Value) areas.Add(Of(displays[i]));
        var saved = services.Settings.Current.Window;
        var scale = GetDpiForWindow(Handle) / 96.0;
        var at = WindowPlacement.Restore(saved, areas, scale);
        AppWindow.MoveAndResize(new RectInt32(at.X, at.Y, at.Width, at.Height));
        restored = new RectInt32(at.X, at.Y, at.Width, at.Height);
        if (AppWindow.Presenter is OverlappedPresenter p)
        {
            p.PreferredMinimumWidth = (int)(WindowPlacement.MinWidth * scale);
            p.PreferredMinimumHeight = (int)(WindowPlacement.MinHeight * scale);
            if (saved?.Maximized == true) p.Maximize();
        }
        static ScreenArea Of(DisplayArea d) => new(d.WorkArea.X, d.WorkArea.Y, d.WorkArea.Width, d.WorkArea.Height);
    }

    private void RememberBounds()
    {
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Restored })
        {
            restored = new RectInt32(AppWindow.Position.X, AppWindow.Position.Y, AppWindow.Size.Width, AppWindow.Size.Height);
        }
    }

    private void SavePlace()
    {
        var maximized = AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Maximized };
        services.Settings.Update(s => s with { Window = new WindowPlace(restored.X, restored.Y, restored.Width, restored.Height, maximized) });
    }

    // Columns

    private void ApplyColumns()
    {
        if (closed) return;
        var tabs = shell.Panel;
        var width = shell.SidebarVisible ? sidebarWidth : 0;
        sidebarColumn.Width = new GridLength(width);
        foreach (var e in new UIElement[] { sidebar, sidebarLine, grip }) e.Shown(shell.SidebarVisible);

        foreach (var e in new UIElement[] { panel, panelLine }) e.Shown(tabs.Open);
        // Maximized, the panel takes the place of the content too.
        var alone = tabs is { Open: true, Maximized: true };
        content.Shown(!alone);
        contentColumn.Width = alone ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
        var room = Math.Max(0, root.ActualWidth - width - MinContent);
        panelColumn.Width = alone ? new GridLength(1, GridUnitType.Star) : new GridLength(tabs.Open ? Math.Min(PanelWidth, room) : 0);

        var inset = AppWindow.TitleBar.RightInset / Scale;
        content.SetCaptionInset(tabs.Open ? 0 : inset);
        panel.SetCaptionInset(inset);
    }

    /// <summary>The column that opens slides in, for as long as the setting says (0 at first: at once).</summary>
    private void Slide(string property)
    {
        var ms = Math.Clamp(services.Prefs.Number("pref.appearance.panelAnimationMs"), 0, 500);
        if (ms == 0 || Motion.Reduced) return;
        var (view, open, from) = property == nameof(ShellViewModel.SidebarVisible) ? ((FrameworkElement)sidebar, shell.SidebarVisible, -sidebarWidth) : (panel, shell.Panel.Open, PanelWidth);
        if (!open) return;
        var move = new TranslateTransform();
        view.RenderTransform = move;
        Motion.To(move, "X", 0, TimeSpan.FromMilliseconds(ms), from);
    }

    // Title bar

    private RectInt32[] cut = [];

    /// <summary>The controls in the band of the title bar get their clicks; the rest of it drags the window.</summary>
    private void CutTitleBar()
    {
        if (closed || root.XamlRoot is null) return;
        IEnumerable<FrameworkElement> controls = shell.Overlays.Top is null ? [.. sidebar.TitleBarControls, .. content.TitleBarControls, .. panel.TitleBarControls] : [];
        var rects = controls.Where(c => c.ActualWidth > 0 && IsShown(c)).Select(c =>
        {
            var r = c.TransformToVisual(root).TransformBounds(new Windows.Foundation.Rect(0, 0, c.ActualWidth, c.ActualHeight));
            return new RectInt32((int)(r.X * Scale), (int)(r.Y * Scale), (int)Math.Ceiling(r.Width * Scale), (int)Math.Ceiling(r.Height * Scale));
        }).ToArray();
        if (rects.SequenceEqual(cut)) return;
        cut = rects;
        InputNonClientPointerSource.GetForWindowId(AppWindow.Id).SetRegionRects(NonClientRegionKind.Passthrough, rects);
    }

    private bool IsShown(FrameworkElement element)
    {
        for (DependencyObject? e = element; e is not null && e != root; e = VisualTreeHelper.GetParent(e)) if (e is UIElement { Visibility: Visibility.Collapsed }) return false;
        return true;
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(nint window);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(nint window);
}

/// <summary>The bar over the whole window when the app and the daemon cannot work together (ProtocolCompatibilityBanner).</summary>
public sealed partial class CompatibilityBar : UserControl
{
    public CompatibilityBar(AppServices services)
    {
        IsTabStop = false;
        void Show()
        {
            var fit = services.Facts.Machine is { } m ? Rust.DaemonFit(m.Protocol, m.MinProtocol) : services.Core.Connection == Core.CoreConnection.Incompatible ? DaemonFit.AppTooOld : DaemonFit.Fits;
            if (fit is DaemonFit.Fits or DaemonFit.Differs) { Content = null; return; }
            var name = services.Facts.Machine?.Name is { Length: > 0 } n ? n : Texts.Compat_ThePc;
            var version = services.Facts.Machine?.Version ?? "";
            var (title, detail) = fit == DaemonFit.DaemonTooOld ? (Texts.Compat_UpdateDaemon, Texts.Compat_UpdateDaemonDetail) : (Texts.Compat_UpdateApp, Texts.Compat_UpdateAppDetail);
            title = title.Replace("{machine}", name);
            Content = Kit.Box(Kit.Line(12, ("Auto", Kit.Icon(AppIcon.Update, 18, "ToneWarning")),
                ("*", Kit.Column(2, Kit.Text(title, 13, "Fg", FontWeights.SemiBold), Kit.Text(detail.Replace("{machine}", name).Replace("{version}", version), 12, "FgMuted", wrap: true)))),
                "Popover", padding: new Thickness(16, 10, 160, 10), radius: 0).Named(title, "protocol-compatibility-banner");
        }
        services.Facts.Changed += Show;
        services.Shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.Link)) Show(); };
        Show();
    }
}
