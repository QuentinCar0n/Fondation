using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Theme;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Fondation.App.Shell;

/// <summary>
/// The left column: title and arrows, search, then what the areas put in its places (AppRegistry, Slot).
/// </summary>
public sealed partial class SidebarView : UserControl, ITitleBarContent
{
    private readonly AppServices services;
    private readonly ShellViewModel shell;
    private readonly SoftButton back, forward;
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
        Wordmark[] names = [new(14), new(13), new(12), new(11)];
        var home = new SoftButton { MinHeight = 28, Padding = new Thickness(4, 0, 4, 0), Content = names[0] }.Does(() => shell.StartDraft()).Tip(Texts.Shell_Home).Named(Texts.Shell_Home, "fd.sidebar.home");
        back = SoftButton.OfIcon(AppIcon.GoBack, keys.WithHint(Texts.Shell_GoBack, "navigation.back"), () => services.Commands.Run("navigation.back"), iconSize: 14).Named(Texts.Shell_GoBack, "fd.nav.back");
        forward = SoftButton.OfIcon(AppIcon.GoForward, keys.WithHint(Texts.Shell_GoForward, "navigation.forward"), () => services.Commands.Run("navigation.forward"), iconSize: 14).Named(Texts.Shell_GoForward, "fd.nav.forward");
        title = Kit.Row(2, [menu, toggle, home, .. services.Registry.Make(Slot.SidebarTitle)]);
        var arrows = Kit.Row(2, back, forward);
        var head = Kit.Line(2, ("*", title), ("Auto", arrows)).With(g => { g.Height = 52; g.Padding = new Thickness(10, 0, 10, 0); });
        // When the room is short the arrows go, and their keys stay; then the name gets smaller.
        void Fit()
        {
            foreach (var n in names) if (n.DesiredSize.Width == 0) n.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
            var others = 38 + title.Children.Where(c => !ReferenceEquals(c, home)).Sum(c => c.DesiredSize.Width + title.Spacing);
            foreach (var (name, shown) in new[] { (0, true), (1, true), (0, false), (1, false), (2, false), (3, false) })
            {
                if (name < 3 && others + names[name].DesiredSize.Width + (shown ? 62 : 0) > head.ActualWidth) continue;
                if (!ReferenceEquals(home.Content, names[name])) home.Content = names[name];
                arrows.Shown(shown);
                return;
            }
        }
        head.SizeChanged += (_, _) => Fit();
        TitleBarControls = [title, arrows];

        // The search, the projects and New chat are of the area Chats.
        var top = Kit.Column(0, [.. services.Registry.Make(Slot.SidebarSearch)]);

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
                new Grid().Fill(services.Registry.Make(Slot.SidebarOverlay)),
            },
        };
        Paint();
        services.Daemon.Changed += Paint;
        Tokens.Changed += Paint;
        shell.GoBackCommand.CanExecuteChanged += (_, _) => Arrows();
        shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.Page)) Arrows(); };
        Arrows();
    }

    public IReadOnlyList<FrameworkElement> TitleBarControls { get; }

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
}

/// <summary>A view with controls in the band the window is dragged by: they must get their clicks.</summary>
public interface ITitleBarContent
{
    IReadOnlyList<FrameworkElement> TitleBarControls { get; }
}
