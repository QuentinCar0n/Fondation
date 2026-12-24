using Fondation.App.Navigation;
using Fondation.App.SettingsPages;

namespace Fondation.App.Areas;

/// <summary>Source control, worktrees, environments, projects, diagnostics, archive. Parity list: <c>mac/settings-system.md</c>.</summary>
internal static class SettingsSystemArea
{
    public static void Register(AppRegistry app)
    {
        app.SettingsPage("about", s => new AboutPage(s));
        app.SettingsPage("labs", s => new LabsPage(s));
    }
}
