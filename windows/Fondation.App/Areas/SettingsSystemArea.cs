using Fondation.App.Navigation;
using Fondation.App.SettingsPages;

namespace Fondation.App.Areas;

/// <summary>Source control, worktrees, environments, projects, diagnostics, archive. Parity list: <c>mac/settings-system.md</c>.</summary>
internal static class SettingsSystemArea
{
    public static void Register(AppRegistry app)
    {
        app.SettingsPage("about", s => new AboutPage(s));
        app.SettingsPage("projects", s => new ProjectsPage(s));
        app.SettingsPage("source-control", s => new SourceControlPage(s));
        app.SettingsPage("connections", s => new EnvironmentsPage(s));
        app.SettingsPage("access", s => new SharingPage(s));
        app.SettingsPage("worktrees", s => new WorktreesPage(s));
        app.SettingsPage("archived", s => new ArchivePage(s));
        app.SettingsPage("secrets", s => new SecretsPage(s));
        app.SettingsPage("labs", s => new LabsPage(s));
    }
}
