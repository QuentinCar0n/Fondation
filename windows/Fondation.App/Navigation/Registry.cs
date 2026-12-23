using Fondation.App.Controls;
using Fondation.App.Pages;
using Fondation.App.SettingsPages;
using Fondation.App.Shell;
using Microsoft.UI.Xaml;

namespace Fondation.App.Navigation;

/// <summary>
/// The pages of the content area. To add one: a value in <see cref="MainPage"/>, its view in Pages/,
/// a line here, and what opens it calls <c>Shell.Go(new Place(MainPage.X))</c>.
/// </summary>
public static class MainPages
{
    public static UIElement Create(MainPage page, AppServices services) => page switch
    {
        MainPage.Thread => new ThreadPage(services),
        _ => new NewChatPage(services),
    };
}

/// <summary>A page of the settings window, or a surface of the right panel.</summary>
public sealed record PageInfo(string Id, string Title, AppIcon Icon, Func<AppServices, UIElement> Create);

/// <summary>The pages of the settings window, in the order of its list. To add one: its view, a line here.</summary>
public static class SettingsPageList
{
    public static readonly IReadOnlyList<PageInfo> All =
    [
        new("general", "General", AppIcon.SettingsGeneral, s => new GeneralPage(s)),
        new("appearance", "Appearance", AppIcon.SettingsAppearance, s => new AppearancePage(s)),
        new("about", "About", AppIcon.SettingsAbout, s => new AboutPage(s)),
    ];
}

/// <summary>
/// The surfaces the right panel can open as tabs (RightSurface on the Mac: Changes, Terminal,
/// Browser...). To add one: its view, a line here.
/// </summary>
public static class PanelSurfaces
{
    public static readonly IReadOnlyList<PageInfo> All =
    [
        new("details", "Details", AppIcon.SurfaceDetails, s => new DetailsSurface(s)),
    ];
}
