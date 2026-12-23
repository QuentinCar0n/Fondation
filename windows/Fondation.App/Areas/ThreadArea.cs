using Fondation.App.Controls;
using Fondation.App.Conversation;
using Fondation.App.Navigation;
using Fondation.App.Platform;
using Microsoft.UI.Dispatching;

namespace Fondation.App.Areas;

/// <summary>The header of a thread, the rows of its timeline, find, minimap, sub-agents. Parity list: <c>mac/thread.md</c>.</summary>
internal static class ThreadArea
{
    public static void Register(AppRegistry app)
    {
        var s = app.Services;
        s.Conversation.Reader ??= new WindowsReader(s.Prefs, DispatcherQueue.GetForCurrentThread(), s.Log);
        Rows.Register(app);
        app.Fill(Slot.ThreadTitle, 0, x => new ThreadTitle(x));
        app.Surface(new("agents", Texts.Agents_Title, AppIcon.Subagents, 'G', x => new AgentsPanel(x)) { Advanced = true });
    }
}
