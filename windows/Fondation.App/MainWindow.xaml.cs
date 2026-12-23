using Fondation.App.Settings;
using Fondation.App.Shell;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Input;
using Windows.Graphics;
using Windows.System;

namespace Fondation.App;

/// <summary>
/// The main window (FondationMacRootView): sidebar, content, right panel, each in its own view. This
/// class holds what is of the window: its place, its title bar, its columns, its shortcuts.
/// </summary>
public sealed partial class MainWindow : Window
{
    /// <summary>The right panel is 539 wide, and leaves this much to the content.</summary>
    private const double PanelWidth = 539, MinContent = 320;

    private readonly AppServices services;
    private readonly ShellViewModel shell;
    private readonly SidebarView sidebar;
    private readonly ContentView content;
    private RightPanelView? panel;
    private RectInt32 restored;

    public MainWindow(AppServices services)
    {
        this.services = services;
        shell = services.Shell;
        InitializeComponent();
        SidebarHost.Content = sidebar = new SidebarView(services);
        ContentHost.Content = content = new ContentView(services);

        ExtendsContentIntoTitleBar = true;
        AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        SetTitleBar(DragBand);
        services.Theme.Attach(this);
        Place();
        AddShortcuts();
        FollowGrip();
        ApplyColumns();
        shell.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName is nameof(ShellViewModel.SidebarVisible) or nameof(ShellViewModel.RightPanelVisible)) ApplyColumns();
        };
        Root.SizeChanged += (_, _) => ApplyColumns();
        Root.LayoutUpdated += (_, _) => CutTitleBar();
        AppWindow.Changed += (_, e) => { if (e.DidPositionChange || e.DidSizeChange) RememberBounds(); };
        Closed += (_, _) => SavePlace();
    }

    private double Scale => Root.XamlRoot?.RasterizationScale ?? GetDpiScale();

    public void ShowInFront()
    {
        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } p) p.Restore();
        Activate();
        SetForegroundWindow(WinRT.Interop.WindowNative.GetWindowHandle(this));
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
        var scale = GetDpiScale();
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
        services.Settings.Update(s => s with
        {
            Window = new WindowPlace(restored.X, restored.Y, restored.Width, restored.Height, maximized),
        });
    }

    // Columns

    private void ApplyColumns()
    {
        var width = shell.SidebarVisible ? services.Settings.Current.SidebarWidth : 0;
        SidebarColumn.Width = new GridLength(width);
        SidebarHost.Visibility = SidebarLine.Visibility = Grip.Visibility = shell.SidebarVisible ? Visibility.Visible : Visibility.Collapsed;

        if (shell.RightPanelVisible) PanelHost.Content = panel ??= new RightPanelView(services);
        PanelHost.Visibility = PanelLine.Visibility = shell.RightPanelVisible ? Visibility.Visible : Visibility.Collapsed;
        var room = Math.Max(0, Root.ActualWidth - width - MinContent);
        PanelColumn.Width = new GridLength(shell.RightPanelVisible ? Math.Min(PanelWidth, room) : 0);

        var inset = AppWindow.TitleBar.RightInset / Scale;
        content.SetCaptionInset(shell.RightPanelVisible ? 0 : inset);
        panel?.SetCaptionInset(inset);
    }

    private void FollowGrip()
    {
        var start = 0.0;
        Grip.Started += () => start = SidebarColumn.Width.Value;
        Grip.Moved += by => SidebarColumn.Width = new GridLength(Math.Clamp(start + by, AppSettings.MinSidebar, AppSettings.MaxSidebar));
        Grip.Ended += () =>
        {
            services.Settings.Update(s => s with { SidebarWidth = Math.Round(SidebarColumn.Width.Value) });
            ApplyColumns();
        };
    }

    // Title bar

    private RectInt32[] cut = [];

    /// <summary>The buttons in the title bar band get their clicks; the rest of the band drags the window.</summary>
    private void CutTitleBar()
    {
        if (Root.XamlRoot is null) return;
        IEnumerable<FrameworkElement> controls = [.. sidebar.TitleBarControls, .. content.TitleBarControls, .. panel?.TitleBarControls ?? []];
        var rects = controls.Where(c => c.ActualWidth > 0 && IsShown(c)).Select(c =>
        {
            var r = c.TransformToVisual(Root).TransformBounds(new Windows.Foundation.Rect(0, 0, c.ActualWidth, c.ActualHeight));
            return new RectInt32((int)(r.X * Scale), (int)(r.Y * Scale), (int)Math.Ceiling(r.Width * Scale), (int)Math.Ceiling(r.Height * Scale));
        }).ToArray();
        if (rects.SequenceEqual(cut)) return;
        cut = rects;
        InputNonClientPointerSource.GetForWindowId(AppWindow.Id).SetRegionRects(NonClientRegionKind.Passthrough, rects);
    }

    private bool IsShown(FrameworkElement element)
    {
        for (DependencyObject? e = element; e is not null && e != Root; e = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(e))
        {
            if (e is UIElement { Visibility: Visibility.Collapsed }) return false;
        }
        return true;
    }

    // Shortcuts: the Mac's, with Ctrl for Command.

    private void AddShortcuts()
    {
        const VirtualKeyModifiers ctrl = VirtualKeyModifiers.Control, alt = VirtualKeyModifiers.Menu;
        void Add(VirtualKey key, VirtualKeyModifiers with, Action run)
        {
            var a = new KeyboardAccelerator { Key = key, Modifiers = with };
            a.Invoked += (_, e) => { run(); e.Handled = true; };
            Root.KeyboardAccelerators.Add(a);
        }
        Root.KeyboardAcceleratorPlacementMode = KeyboardAcceleratorPlacementMode.Hidden;
        Add(VirtualKey.B, ctrl, () => shell.ToggleSidebarCommand.Execute(null));
        Add(VirtualKey.B, ctrl | alt, () => shell.ToggleRightPanelCommand.Execute(null));
        Add(VirtualKey.N, ctrl, () => shell.NewChatCommand.Execute(null));
        Add(VirtualKey.F, ctrl, () => { shell.SidebarVisible = true; sidebar.StartSearch(); });
        // The comma: VK_OEM_COMMA has no name in VirtualKey.
        Add((VirtualKey)0xBC, ctrl, services.ShowSettings);
        Add(VirtualKey.Left, alt, () => { if (shell.GoBackCommand.CanExecute(null)) shell.GoBackCommand.Execute(null); });
        Add(VirtualKey.Right, alt, () => { if (shell.GoForwardCommand.CanExecute(null)) shell.GoForwardCommand.Execute(null); });
    }

    private double GetDpiScale() => GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(nint window);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(nint window);
}
