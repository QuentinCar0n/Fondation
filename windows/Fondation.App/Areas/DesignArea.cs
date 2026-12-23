using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.SettingsPages;

namespace Fondation.App.Areas;

/// <summary>
/// The themes, the accents and the shared controls. Parity list: <c>mac/design.md</c>. In a debug build,
/// Ctrl+Shift+F12 opens the gallery of every control.
/// </summary>
internal static class DesignArea
{
    public static void Register(AppRegistry app)
    {
        // The agent of settings-general owns this page; these are its pieces of the design list.
        app.SettingsPage("appearance", s => new AppearancePieces(s));
#if DEBUG
        app.Page(new("gallery", "Gallery", (s, _) => new Pages.GalleryPage(s)));
        app.Services.Commands.Handle("debug.gallery", () => app.Services.Shell.ShowPage("gallery"));
#endif
    }
}
