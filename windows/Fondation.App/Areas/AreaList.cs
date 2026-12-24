using Fondation.App.Navigation;

namespace Fondation.App.Areas;

/// <summary>
/// The areas of the parity lists, each one in its own file. Those that are not built yet have an empty
/// class: an agent fills the one of its area and never this list.
/// </summary>
internal static class AreaList
{
    private static readonly Action<AppRegistry>[] All =
    [
        ShellArea.Register, DesignArea.Register, ConnectArea.Register, ChatsArea.Register, MarkdownArea.Register, ComposerArea.Register, ThreadArea.Register,
        ApprovalsArea.Register, NotificationsArea.Register, GitArea.Register, PanelArea.Register, SettingsGeneralArea.Register, BrowserArea.Register,
        IssuesArea.Register, AutomationsArea.Register, SettingsSystemArea.Register, ProvidersArea.Register, ExtensionsArea.Register, UsageArea.Register,
        OnboardingArea.Register, BotsArea.Register, BotsSettingsArea.Register, VoiceArea.Register, HealthArea.Register, RemoteDesktopArea.Register,
    ];

    public static void Register(AppRegistry app)
    {
        foreach (var register in All) register(app);
    }
}
