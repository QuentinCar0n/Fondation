using Fondation.App.Navigation;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>The page of a bot, its days, the bots in the sidebar and the tray. Parity list: <c>mac/bots.md</c>.</summary>
internal static class BotsArea
{
    public static void Register(AppRegistry app)
    {
        app.Page(new(PageIds.Bot, "Bot", (_, _) => new Placeholder("Bots")));
    }
}
