using Fondation.App.Controls;
using Fondation.App.Navigation;

namespace Fondation.App.Areas;

/// <summary>The header of a thread, the rows of its timeline, find, minimap, sub-agents. Parity list: <c>mac/thread.md</c>.</summary>
internal static class ThreadArea
{
    public static void Register(AppRegistry app)
    {
        app.Surface(new("agents", "Subagents", AppIcon.Subagents, 'G', _ => new Placeholder("Subagents")) { Advanced = true, Built = false });
    }
}
