using Fondation.App.Navigation;
using Fondation.App.SettingsPages;

namespace Fondation.App.Areas;

/// <summary>The daemon of this PC, the account, pairing. Parity list: <c>mac/connect.md</c>.</summary>
internal static class ConnectArea
{
    public static void Register(AppRegistry app) => app.SettingsPage("maintenance", s => new DaemonPieces(s));
}
