using Fondation.App.Commands;
using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Surfaces;

namespace Fondation.App.Areas;

/// <summary>The files, the terminal, the side chat, the details card. Parity list: <c>mac/panel.md</c>.</summary>
internal static class PanelArea
{
    public static void Register(AppRegistry app)
    {
        var services = app.Services;
        var facts = services.Project = new ProjectFacts(services, services.Git!.Repo);
        services.Offer = new SurfaceOffer(services, facts);
        var terminals = services.Terminals = new TerminalsModel(services);
        services.Conversation.Terminal = command => _ = terminals.RunAsync(command);
        services.Commands.HandleAll(SurfaceCommands.Prefix, letter =>
        {
            if (services.Offered().FirstOrDefault(s => s.Id != "terminal" && string.Equals(s.Letter.ToString(), letter, StringComparison.OrdinalIgnoreCase)) is not { } s) return false;
            services.Shell.Panel = services.Shell.Panel.OpenTab(s.Id);
            return true;
        });
        var side = new SideChatModel(services);
        FilesModel? files = null;
        app.Surface(new("files", "Files", AppIcon.Files, 'F', s => new FilesSurface(s, files ??= new FilesModel(s))));
        var details = new DetailsModel(services, facts, services.Composer) { Ports = Platform.OpenPorts.Read };
        app.Fill(Slot.ThreadActions, 60, s => new DetailsButton(s, details));
        app.Fill(Slot.DetailsGit, 0, s => new GitViews.RepoControlView(s, s.Git!.Repo));
        app.Fill(Slot.Window, 5, s => new DetailsHost(s, details));
        services.Commands.Handle("threadPanel.toggle", details.Toggle);
        services.Commands.Handle("composer.host", details.Reveal);
        services.Commands.Handle("editor.openFavorite", () => _ = details.OpenEditorAsync(), () => details.Remote is null && services.Shell.ActiveProject is not null);
        app.Surface(new("terminal", "Terminal", AppIcon.Terminal, 'T', s => new TerminalSurface(s, terminals)) { TabTitle = _ => "Terminal 1" });
        app.Surface(new("sidechat", "Side chat", AppIcon.SideChat, 'S', s => new SideChatSurface(s, side))
        {
            Advanced = true, TabMenu = _ => [(Texts.Panel_OpenInMain, side.HasThread ? side.OpenInMain : null)],
        });
    }
}
