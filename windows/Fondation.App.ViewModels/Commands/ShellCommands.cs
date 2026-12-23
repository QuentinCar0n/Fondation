using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;

namespace Fondation.App.Commands;

/// <summary>
/// What the window itself does for a command (shellCommand and handleCommand of FondationMacApp.swift). A
/// command of an area is handled in the area; one that nobody handles yet does nothing, and its menu item
/// is disabled.
/// </summary>
internal static class ShellCommands
{
    public static void Register(AppModel app)
    {
        var c = app.Commands;
        var shell = app.Shell;
        var over = shell.Overlays;

        // Variables of the when clauses. The focus ones come from the window and the areas.
        c.Flag("rightPanelOpen", () => shell.Panel.Open);
        c.Flag("usagePageOpen", () => over.IsOpen(OverlayIds.Usage));
        c.Flag("draftThreadRoute", () => !shell.HasThread);
        c.Flag("threadOpen", () => shell.HasThread);
        c.Flag("turnRunning", () => shell.IsWorking);
        c.Flag("terminalOpen", () => shell.Panel.Shown == "terminal");
        c.Flag("previewOpen", () => shell.Panel.Shown == "browser");
        c.Flag("diffOpen", () => shell.Panel.Shown == "diff");

        // Palette and dialogs
        void OnlyOne(string id)
        {
            var open = over.IsOpen(id);
            foreach (var other in new[] { OverlayIds.Palette, OverlayIds.FilePicker, OverlayIds.ProjectSearch }) over.Close(other);
            if (!open) over.Show(id);
        }
        c.Handle("commandPalette.toggle", () => OnlyOne(OverlayIds.Palette));
        c.Handle("palette", () => over.Show(OverlayIds.Palette));
        c.Handle("theme.select", () => over.Show(OverlayIds.Palette, "theme"));
        c.Handle("filePicker.toggle", () => OnlyOne(OverlayIds.FilePicker));
        c.Handle("projectSearch.toggle", () => OnlyOne(OverlayIds.ProjectSearch));
        c.Handle("settings", () => app.OpenSettings(""));
        c.HandleAll(AppMenus.SettingsPrefix, slug => { app.OpenSettings(slug); return true; });
        c.Handle("themeEditor.toggle", () => app.OpenSettings("appearance"));
        foreach (var (id, slug) in new[]
        {
            ("providerSettings", "providers"), ("sharingSettings", "access"), ("devicesSettings", "devices"), ("scheduledSettings", "scheduled-tasks"),
            ("keybindingsSettings", "keybindings"), ("remoteDesktopSetup", "jumpspace"),
        }) c.Handle(id, () => app.OpenSettings(slug));

        // Pages
        foreach (var page in new[] { PageIds.PullRequests, PageIds.Issues, PageIds.Workflows, PageIds.Health }) c.Handle(page, () => shell.ShowPage(page));
        c.Handle("usage.open", () => over.Toggle(OverlayIds.Usage));
        c.Handle("usage", () => over.Show(OverlayIds.Usage));
        c.Handle("navigation.back", shell.Back, () => shell.Page is not null || shell.GoBackCommand.CanExecute(null) || over.IsOpen(OverlayIds.Usage));
        c.Handle("back", shell.Back);
        c.Handle("navigation.forward", () => shell.GoForwardCommand.Execute(null), () => shell.GoForwardCommand.CanExecute(null));
        c.Handle("forward", () => shell.GoForwardCommand.Execute(null), () => shell.GoForwardCommand.CanExecute(null));

        // Chats
        c.Handle("chat.new", () => shell.StartDraft(shell.ActiveProject?.Id));
        c.Handle("newThread", () => shell.StartDraft());
        c.Handle("chat.newWithoutProject", () => _ = NewWithoutProject(app));
        c.HandleAll(AppMenus.DraftPrefix, id => { shell.StartDraft(id); return true; });
        c.Handle("thread.next", () => shell.Step(1), () => shell.NavigationOrder.Count > 0);
        c.Handle("thread.previous", () => shell.Step(-1), () => shell.NavigationOrder.Count > 0);
        c.HandleAll("thread.jump.", n => int.TryParse(n, out var number) && shell.Jump(number));

        void OnThread(string id, Func<string, bool> run) => c.Handle(id, () => shell.ThreadId is { } t && run(t), () => shell.HasThread);
        OnThread("thread.pin", t => { _ = app.Threads.TogglePinAsync(t); return true; });
        OnThread("thread.settle", t =>
        {
            if (app.Threads.IsBotHome(t)) return false;
            _ = app.Threads.SettleAsync(t);
            return true;
        });
        OnThread("thread.archive", t =>
        {
            if (app.Threads.IsSideChat(t) || app.Threads.IsBotHome(t)) return false;
            _ = app.Threads.ArchiveAsync(t);
            return true;
        });
        OnThread("thread.regenerateTitle", t => { _ = app.Threads.RegenerateTitleAsync(t); return true; });
        OnThread("thread.copyReference", t =>
        {
            if (app.Copy($"[{shell.Title}](fondation://thread/{t})", Texts.Copy_ThreadReference)) app.Toasts.Show(ToastKind.Success, Texts.Copy_ThreadReferenceDone);
            return true;
        });
        c.Handle("thread.stop", () =>
        {
            if (shell.ThreadId is not { } t) return false;
            app.Banners.StopAsked(t);
            _ = app.Threads.StopAsync(t);
            return true;
        }, () => shell.IsWorking);

        // Columns
        c.Handle("sidebar.toggle", () => shell.SidebarVisible = !shell.SidebarVisible);
        c.Handle("rightPanel.toggle", () => shell.Panel = shell.Panel.Show(!shell.Panel.Open));
        c.Handle("rightPanel.toggleMaximized", () => shell.Panel = shell.Panel.Show(true) with { Maximized = !shell.Panel.Maximized });
        c.Handle("rightPanel.close", () =>
        {
            if (shell.Panel.CloseCurrent() is not { } next) return false;
            shell.Panel = next;
            return true;
        }, () => shell.Panel.Open);
        c.Handle("rightPanel.new", () => shell.Panel = shell.Panel.OpenBlank(), () => shell.Panel.Open);
        c.Handle("view.reopenClosed", () => shell.Panel = shell.Panel.Reopen(), () => shell.Panel.Closed.Count > 0);
        c.Handle("terminal.toggle", () => shell.Panel = shell.Panel.Toggle("terminal"));
        c.Handle("terminal.open", () => shell.Panel = shell.Panel.OpenTab("terminal"));
        c.Handle("diff.toggle", () => shell.Panel = shell.Panel.Toggle("diff"));
        c.Handle("preview.toggle", () => shell.Panel = shell.Panel.Toggle("browser"));

        // The rest
        c.Handle("appearance.cycle", () =>
        {
            var at = AppModel.Appearances.ToList().FindIndex(a => a.Id == app.Daemon.Theme);
            var next = AppModel.Appearances[((at < 0 ? 2 : at) + 1) % 3];
            _ = app.Daemon.SetAsync("theme", next.Id);
            app.Toasts.Show(ToastKind.Info, Texts.Appearance_Now.Fill(("mode", next.Title)));
        });
        c.Handle("workspace.focusNext", () => app.MoveFocus(true));
        c.Handle("workspace.focusPrevious", () => app.MoveFocus(false));
        c.Handle("quit", app.Quit.Request);
    }

    private static async Task NewWithoutProject(AppModel app)
    {
        var answer = await app.Core.PostAsync("/api/shell/no-project");
        if (!answer.Ok)
        {
            app.Toasts.Show(ToastKind.Error, Texts.Project_AddFailed, answer.Failure);
            return;
        }
        app.Shell.StartDraft(ProjectInfo.NoProjectId);
    }
}
