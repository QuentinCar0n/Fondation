using Fondation.App.Controls;
using Fondation.App.Navigation;

namespace Fondation.App.Areas;

/// <summary>The files, the terminal, the side chat, the details card. Parity list: <c>mac/panel.md</c>.</summary>
internal static class PanelArea
{
    public static void Register(AppRegistry app)
    {
        app.Surface(new("files", "Files", AppIcon.Files, 'F', _ => new Placeholder("Files")) { Built = false });
        app.Surface(new("terminal", "Terminal", AppIcon.Terminal, 'T', _ => new Placeholder("Terminal")) { Built = false });
        app.Surface(new("sidechat", "Side chat", AppIcon.SideChat, 'S', _ => new Placeholder("Side chat")) { Advanced = true, Built = false });
    }
}
