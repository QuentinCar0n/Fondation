using Fondation.App.Navigation;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>The threads of the sidebar, their menus, folders, projects. Parity list: <c>mac/chats.md</c>.</summary>
internal static class ChatsArea
{
    public static void Register(AppRegistry app) => app.Fill(Slot.SidebarList, 100, s => new ThreadList(s));
}
