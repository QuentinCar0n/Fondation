using Fondation.App.Commands;
using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using VirtualKey = Windows.System.VirtualKey;

namespace Fondation.App.Shell;

/// <summary>
/// The left column: title and arrows, search, then what the areas put in its places (AppRegistry, Slot).
/// </summary>
public sealed partial class SidebarView : UserControl, ITitleBarContent
{
    private readonly AppServices services;
    private readonly ShellViewModel shell;
    private readonly SoftButton search, back, forward;
    private readonly TextBox field;
    private readonly StackPanel title;
    private readonly Border wash = new();

    public SidebarView(AppServices services)
    {
        this.services = services;
        shell = services.Shell;
        IsTabStop = false;
        var keys = services.Keys;

        var menu = SoftButton.OfIcon(AppIcon.Menu, Texts.Shell_AppMenu).Id("fd.menu");
        menu.Click += (_, _) => MenuBuilder.Build(services).ShowAt(menu);
        var toggle = SoftButton.OfIcon(AppIcon.ToggleSidebar, keys.WithHint(Texts.Shell_ToggleSidebar, "sidebar.toggle"), () => services.Commands.Run("sidebar.toggle"))
            .Named(Texts.Shell_ToggleSidebar, "fd.sidebar.toggle");
        var home = new SoftButton { MinHeight = 28, Padding = new Thickness(4, 0, 4, 0), Content = new Wordmark(14) }.Does(() => shell.StartDraft()).Tip(Texts.Shell_Home).Named(Texts.Shell_Home, "fd.sidebar.home");
        back = SoftButton.OfIcon(AppIcon.GoBack, keys.WithHint(Texts.Shell_GoBack, "navigation.back"), () => services.Commands.Run("navigation.back"), iconSize: 14).Named(Texts.Shell_GoBack, "fd.nav.back");
        forward = SoftButton.OfIcon(AppIcon.GoForward, keys.WithHint(Texts.Shell_GoForward, "navigation.forward"), () => services.Commands.Run("navigation.forward"), iconSize: 14).Named(Texts.Shell_GoForward, "fd.nav.forward");
        title = Kit.Row(2, [menu, toggle, home, .. services.Registry.Make(Slot.SidebarTitle)]);
        var arrows = Kit.Row(2, back, forward);
        var head = Kit.Line(2, ("*", title), ("Auto", arrows)).With(g => { g.Height = 52; g.Padding = new Thickness(10, 0, 10, 0); });
        // When the room is short the arrows go: the keys stay.
        head.SizeChanged += (_, e) => arrows.Shown(e.NewSize.Width >= title.Children.Sum(c => c.DesiredSize.Width + title.Spacing) + 80);
        TitleBarControls = [title, arrows];

        search = SoftButton.OfRow(Kit.Row(8, Kit.Icon(AppIcon.Search), Kit.Text(Texts.Shell_Search, 14, "FgMuted")).With(r => r.Padding = new Thickness(8, 0, 8, 0)), StartSearch, 30)
            .Named(Texts.Shell_SearchThreads, "fd.sidebar.search");
        field = Fields.Text("", Texts.Shell_Search, double.NaN, height: 32, label: Texts.Shell_SearchThreads).Id("fd.sidebar.searchField").Shown(false);
        field.Background = Tokens.Brush("FieldBg");
        field.TextChanged += (_, _) => shell.Sidebar.Search = field.Text;
        field.LostFocus += (_, _) => { if (field.Text.Length == 0) EndSearch(); };
        field.KeyDown += (_, e) =>
        {
            if (e.Key == VirtualKey.Escape) { EndSearch(); search.Focus(FocusState.Programmatic); e.Handled = true; }
            else if (e.Key == VirtualKey.Enter && shell.Sidebar.FirstThreadId is { } id) { shell.Open(id); e.Handled = true; }
        };
        var compose = SoftButton.OfIcon(AppIcon.NewChat, keys.WithHint(Texts.Shell_NewChat, "chat.new"), () => services.Commands.Run("chat.new")).Named(Texts.Shell_NewChat, "fd.sidebar.newThread");
        var top = Kit.Line(4, ("*", new Grid { Children = { search, field } }), ("Auto", compose)).With(g => { g.MinHeight = 48; g.Padding = new Thickness(10, 0, 6, 0); });

        var list = new ScrollViewer { HorizontalScrollMode = ScrollMode.Disabled, Content = Kit.Column(0, [.. services.Registry.Make(Slot.SidebarList)]), Padding = new Thickness(0, 0, 0, 12) };
        var foot = Kit.Line(4, ("*", Kit.Row(4, [.. services.Registry.Make(Slot.SidebarFooter)])), ("Auto", Kit.Row(4, [.. services.Registry.Make(Slot.AccountBar)])))
            .With(g => { g.MinHeight = 40; g.Padding = new Thickness(10, 0, 10, 0); });
        Content = new Grid
        {
            Children =
            {
                wash,
                Kit.Stack(0, ("Auto", head), ("Auto", top), ("Auto", Kit.Column(0, [.. services.Registry.Make(Slot.SidebarNavigation)])), ("*", list),
                    ("Auto", Kit.Column(0, [.. services.Registry.Make(Slot.SidebarNotice)])), ("Auto", foot)),
            },
        };
        Paint();
        services.Daemon.Changed += Paint;
        Tokens.Changed += Paint;
        shell.GoBackCommand.CanExecuteChanged += (_, _) => Arrows();
        shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.Page)) Arrows(); };
        Arrows();

        AllowDrop = true;
        DragOver += (_, e) => { if (e.DataView.Contains(StandardDataFormats.StorageItems)) e.AcceptedOperation = DataPackageOperation.Link; };
        Drop += async (_, e) => { if (e.DataView.Contains(StandardDataFormats.StorageItems)) await AddFolders(await e.DataView.GetStorageItemsAsync()); };
    }

    public IReadOnlyList<FrameworkElement> TitleBarControls { get; }

    public void StartSearch()
    {
        search.Shown(false);
        field.Shown(true);
        field.Focus(FocusState.Programmatic);
    }

    private void EndSearch()
    {
        field.Text = "";
        field.Shown(false);
        search.Shown(true);
    }

    private void Arrows()
    {
        back.IsEnabled = services.Commands.CanRun("navigation.back");
        forward.IsEnabled = services.Commands.CanRun("navigation.forward");
    }

    /// <summary>
    /// Translucent: Mica shows, under a veil of 86 percent in light mode, as on the Mac. Else the plain color of
    /// the theme. The Claude and Codex themes keep a veil in both modes: Mica has only the tint of the wallpaper.
    /// </summary>
    private void Paint() => wash.Background = !services.Daemon.TranslucentSidebar ? Tokens.Brush("Sidebar")
        : !Tokens.Dark ? Tokens.Brush("Sidebar", 0.86) : services.Theme.Theme != "fondation" ? Tokens.Brush("Sidebar", 0.7) : null;

    /// <summary>A folder dropped here is a project; a file is not, and is told where to go.</summary>
    private async Task AddFolders(IReadOnlyList<IStorageItem> items)
    {
        foreach (var item in items)
        {
            if (item is StorageFolder) await services.Threads.CreateProjectAsync(item.Name, item.Path);
            else { services.Toasts.Show(ToastKind.Info, Texts.Shell_FilesNotProjects, Texts.Shell_FilesNotProjectsDetail); return; }
        }
    }
}

/// <summary>A view with controls in the band the window is dragged by: they must get their clicks.</summary>
public interface ITitleBarContent
{
    IReadOnlyList<FrameworkElement> TitleBarControls { get; }
}

/// <summary>The line above the foot of the sidebar while the daemon does not answer (SidebarStatusBanner).</summary>
public sealed partial class ConnectionLine : UserControl
{
    public ConnectionLine(AppServices services)
    {
        IsTabStop = false;
        var shell = services.Shell;
        // A short cut is not worth a word: it is told after 3 s.
        var delay = DispatcherQueue.CreateTimer();
        delay.Interval = TimeSpan.FromSeconds(3);
        delay.IsRepeating = false;
        delay.Tick += (_, _) => Show(true);
        void Show(bool visible)
        {
            if (!visible) { Content = null; return; }
            var link = shell.Link;
            var offline = link.Phase == LinkPhase.Unavailable;
            var tint = offline ? "Removed" : "Amber";
            var words = link.Phase switch { LinkPhase.Unavailable => Texts.Connection_Offline, LinkPhase.Reconnecting => Texts.Connection_ReconnectingShort, _ => Texts.Connection_Connecting };
            Content = new Border
            {
                MinHeight = 28, Margin = new Thickness(8, 0, 8, 4), CornerRadius = new CornerRadius(8), Background = Tokens.Brush(tint, 0.09), Padding = new Thickness(10, 0, 4, 0),
                Child = Kit.Line(7, ("Auto", new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 6, Height = 6, Fill = Tokens.Brush(tint) }), ("*", Kit.Text(words, 12, "Text", FontWeights.Medium)),
                    ("Auto", SoftButton.Ghost(Texts.Connection_Retry, services.Session.Retry, text: "Fg").With(b => b.MinHeight = 22).Named(Texts.Connection_RetryNow))),
            }.Tip(link.Detail).Named(words, "fd.connection.banner");
        }
        void Follow()
        {
            if (shell.Link.Phase is LinkPhase.Connected or LinkPhase.Unavailable)
            {
                delay.Stop();
                Show(shell.Link.Phase == LinkPhase.Unavailable);
            }
            else if (Content is not null) Show(true);
            else if (!delay.IsRunning) delay.Start();
        }
        shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.Link)) Follow(); };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetLiveSetting(this, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        Follow();
    }
}
