using Fondation.App.Navigation;
using Fondation.App.SettingsPages;

namespace Fondation.App.Areas;

/// <summary>Source control, worktrees, environments, projects, diagnostics, archive. Parity list: <c>mac/settings-system.md</c>.</summary>
internal static class SettingsSystemArea
{
    public static void Register(AppRegistry app)
    {
        app.SettingsPage("about", s => new AboutPage(s));
        // The switch of the agents and the Macs over SSH: the machine is told at each connection and at each change.
        var devices = new Settings.DeviceSync(app.Services);
        app.Services.Core.Event += e => { if (e is Core.CoreEvent.ConnectionChanged { State: Core.CoreConnection.Online }) app.Services.Post(() => _ = devices.LoadAsync()); };
        app.Services.Prefs.Changed += key => app.Services.Post(() =>
        {
            if (key == Settings.DeviceSync.AccessPref) _ = devices.PushAccessAsync();
            if (key == Settings.DeviceSync.SourcesPref || key.StartsWith(Settings.DeviceSync.IdentityPref, StringComparison.Ordinal)) _ = devices.PushSourcesAsync();
        });
        app.SettingsPage("projects", s => new ProjectsPage(s));
        app.SettingsPage("source-control", s => new SourceControlPage(s));
        app.SettingsPage("connections", s => new EnvironmentsPage(s));
        app.SettingsPage("access", s => new SharingPage(s));
        app.SettingsPage("worktrees", s => new WorktreesPage(s));
        app.SettingsPage("archived", s => new ArchivePage(s));
        app.SettingsPage("secrets", s => new SecretsPage(s));
        app.SettingsPage("maintenance", s => new MaintenancePage(s));
        app.SettingsPage("devices", s => new DevicesParts(s));
        app.SettingsPage("labs", s => new LabsPage(s));
    }
}
