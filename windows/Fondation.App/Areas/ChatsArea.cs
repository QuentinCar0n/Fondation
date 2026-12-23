using Fondation.App.Chats;
using Fondation.App.ChatViews;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Navigation;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>The threads of the sidebar, their menus, folders, projects. Parity list: <c>mac/chats.md</c>.</summary>
internal static class ChatsArea
{
    public static void Register(AppRegistry app)
    {
        var s = app.Services;
        var post = s.Post;
        var chats = new ChatsViewModel(s, s.Providers, post);
        var menus = new ChatMenus(s, chats);
        var health = new SidebarHealth(s, s.Providers);
        // The files wait for the composer of the thread that opens.
        var context = new ListContext(s, chats, menus, new HoverCard(chats)) { FilesDropped = (id, files) => s.ThreadFiles?.Invoke(id, files) };
        chats.Announce = words => s.Reader.Say(words);
        chats.Ask = async q => s.MainRoot() is { } root && await Dialogs.AskAsync(root, q.Title, q.Message, q.Confirm, q.Destructive);
        s.Chats = context;
        var icons = ProjectIcons.Shared = new ProjectIcons(s);

        app.Fill(Slot.SidebarSearch, 0, _ => new SearchRow(context));
        app.Fill(Slot.SidebarList, 100, _ => new ThreadList(context));
        app.Fill(Slot.SidebarNotice, 0, _ => new HealthLine(context, health));
        app.Fill(Slot.SidebarFooter, 10, _ => new ActivityButton(s));
        app.Fill(Slot.SidebarFooter, 50, _ => new UndoPill(context));
        app.Fill(Slot.ThreadOverlay, 100, _ => new ThreadUnavailable(s));
        app.Fill(Slot.AccountBar, -10, _ => new HealthDot(context, health));
        app.Fill(Slot.SidebarOverlay, 0, _ => new FolderDrop(context));

        void Dialog(string id, Func<object?, Action, Microsoft.UI.Xaml.UIElement> create, OverlayFrame frame = OverlayFrame.Palette) =>
            app.Overlay(new(id, frame, (_, argument) => create(argument, () => s.Shell.Overlays.Close(id))));
        Dialog(ChatDialogs.Group, (a, close) => new GroupDialog(context, (GroupRequest)a!, close));
        Dialog(ChatDialogs.Snooze, (a, close) => new SnoozeDialog(context, (IReadOnlyList<string>)a!, close));
        Dialog(ChatDialogs.Move, (a, close) => new MoveDialog(context, (string)a!, close));
        Dialog(ChatDialogs.Continue, (_, close) => new ContinueDialog(context, close));
        Dialog(ChatDialogs.RowLayout, (_, close) => new RowLayoutSheet(context, close), OverlayFrame.Dialog);
        Dialog(ChatDialogs.ProjectIcon, (a, close) => new ProjectIconSheet((ProjectIconRequest)a!, icons, close), OverlayFrame.Dialog);
        Dialog(UpdateDialog.Id, (_, close) => new UpdateDialog(context, health, close), OverlayFrame.Dialog);
        app.Overlay(new(OverlayIds.AddProject, OverlayFrame.Palette, (_, request) => new AddProjectView(s, request as AddProjectRequest)));

#if DEBUG
        // Until the settings have the rows that open them: Ctrl+Shift+F11 and Ctrl+Shift+F9.
        s.Commands.Handle("debug.rowLayout", () => s.Shell.Overlays.Show(ChatDialogs.RowLayout));
        s.Commands.Handle("debug.projectIcon", () => { if (s.Shell.ActiveProject is { } p) s.Shell.Overlays.Show(ChatDialogs.ProjectIcon, new ProjectIconRequest(p.Id, p.Name)); });
#endif

        // The commands of a thread, for the rows that are chosen or the thread on screen; with the questions and the undo.
        void On(string command, Func<IReadOnlyList<string>, Task> run, Func<IReadOnlyList<string>, bool>? may = null) => s.Commands.Handle(command, () =>
        {
            IReadOnlyList<string> ids = chats.List.Selection.Count > 0 ? [.. chats.List.Selection] : s.Shell.ThreadId is { } t ? [t] : [];
            if (ids.Count == 0 || may?.Invoke(ids) == false) return false;
            _ = run(ids);
            return true;
        }, () => s.Shell.HasThread || chats.List.Selection.Count > 0);
        On("thread.pin", ids => chats.PinAsync(ids, !ids.Any(id => chats.List.Thread(id)?.pinned == true)));
        On("thread.settle", ids => ids.All(id => chats.List.Thread(id)?.settledAtMs is not null) ? chats.UnsettleAsync(ids) : chats.SettleAsync(ids), ids => !ids.All(chats.IsBotHome));
        On("thread.archive", chats.ArchiveAsync, ids => !ids.Any(id => chats.IsBotHome(id) || s.Threads.IsSideChat(id)));
        On("thread.regenerateTitle", chats.RegenerateTitlesAsync);
        On("rename", ids => { chats.List.StartRename(ids[0]); return Task.CompletedTask; });
        s.Commands.Handle("thread.undo", () => { if (chats.Undo is null) return false; _ = chats.UndoAsync(); return true; }, () => chats.Undo is not null);
    }
}
