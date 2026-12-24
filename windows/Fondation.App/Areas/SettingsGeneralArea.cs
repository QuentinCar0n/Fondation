using Fondation.App.Navigation;
using Fondation.App.SettingsPages;

namespace Fondation.App.Areas;

/// <summary>The groups General, Appearance, Chat, Notifications and SnapShots of the settings. Parity list: <c>mac/settings-general.md</c>.</summary>
internal static class SettingsGeneralArea
{
    public static void Register(AppRegistry app)
    {
        app.SettingsPage("general", s => new GeneralPage(s));
        app.SettingsPage("appearance", s => new AppearancePage(s));
        app.SettingsPage("chat", s => new ChatPage(s));
        app.SettingsPage("diffs", s => new DiffsPage(s));
        app.SettingsPage("threads", s => new ThreadsPage(s));
        app.SettingsPage("tools", s => new ServersPage(s));
        app.SettingsPage("customize", s => new CustomizePage(s));
        app.SettingsPage("snap-shot", s => new SnapShotsPage(s));
        Sheets.Register(app);
    }
}
