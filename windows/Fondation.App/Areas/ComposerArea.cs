using Fondation.App.Commands;
using Fondation.App.Composer;
using Fondation.App.Core;
using Fondation.App.Navigation;
using Fondation.App.Settings;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>The message field, the model picker, the modes, the queue, the page of a new chat. Parity list: <c>mac/composer.md</c>.</summary>
internal static class ComposerArea
{
    public static void Register(AppRegistry app)
    {
        var s = app.Services;
        var composer = new ComposerViewModel(s, s.Providers, s.Post, Path.Combine(AppPaths.Root, "pasted"));
        s.Composer = composer;
        s.Conversation.Composer = composer;
        s.ThreadFiles = (id, files) =>
        {
            s.Shell.Open(id);
            _ = composer.DropAsync([.. files.Select(f => f.Path)], null);
        };
        app.Fill(Slot.Composer, 0, _ => new ComposerView(s, composer));
        app.Fill(Slot.NewChat, 0, _ => new HomePage(s, composer));

        var c = s.Commands;
        bool Draft() => !s.Shell.HasThread;
        c.Handle("composer.stash", composer.Stash);
        c.Handle("composer.mode", composer.TogglePlan);
        c.Handle("composer.workspace", composer.ToggleWorktree, Draft);
        c.Handle("composer.previousWorktree", composer.SayPrevious, Draft);
        c.Handle("composer.increaseEffort", () => composer.StepEffort(1));
        c.Handle("composer.decreaseEffort", () => composer.StepEffort(-1));
        c.Handle("thread.editQueuedMessage", composer.EditLastQueued);
        c.Handle("thread.steerQueuedMessage", composer.SendFirstQueued);
        // One machine: the cycle comes back to it.
        c.Handle("composer.cycleHost", () => s.Toasts.Show(ToastKind.Info, Texts.Composer_Host.Fill(("name", s.Facts.Machine?.Name is { Length: > 0 } name ? name : Texts.Chats_ThisMachine))));
        c.HandleAll(AppMenus.PermissionPrefix, mode => { composer.SetMode(mode); return true; });
        c.Handle("chat.newLocal", () => { composer.SetWorktree(false); s.Shell.StartDraft(s.Shell.ActiveProject?.Id); });
        c.Handle("draft.discard", composer.DiscardDraft);
        c.Handle("triage", composer.StartTriage);

        var scripts = composer.Scripts;
        app.Overlay(new(ComposerDialogs.Action, OverlayFrame.Dialog, (_, a) => new ScriptDialog(s, scripts, (ScriptRequest)a!, () => s.Shell.Overlays.Close(ComposerDialogs.Action))));
        app.Overlay(new(ComposerDialogs.Approval, OverlayFrame.Dialog, (_, a) => new CommandApproval((ApprovalRequest)a!, () => s.Shell.Overlays.Close(ComposerDialogs.Approval))));
        scripts.Ask = (project, commands) =>
        {
            var request = new ApprovalRequest(project, commands, new TaskCompletionSource<bool>());
            s.Shell.Overlays.Show(ComposerDialogs.Approval, request);
            return request.Answer.Task;
        };
        c.Handle("script.add", () => { if (s.Shell.ActiveProject is { Id: not ProjectInfo.NoProjectId } p) s.Shell.Overlays.Show(ComposerDialogs.Action, new ScriptRequest(p.Id)); });
        // An action by its key: in the terminal of the project, which the panel shows.
        c.HandleAll("script.", rest =>
        {
            if (!rest.EndsWith(".run", StringComparison.Ordinal) || s.Shell.ActiveProject is not { } p || scripts.Of(p.Id).FirstOrDefault(x => x.Id == rest[..^4]) is not { } script) return false;
            s.Shell.Panel = s.Shell.Panel.OpenTab("terminal");
            _ = scripts.RunAsync(p, script);
            return true;
        });
    }
}
