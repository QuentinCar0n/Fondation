using Fondation.App.Controls;
using Fondation.App.Git;
using Fondation.App.GitViews;
using Fondation.App.Navigation;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Areas;

/// <summary>Changes, pull requests, conflicts. Parity list: <c>mac/git.md</c>.</summary>
internal static class GitArea
{
    public static void Register(AppRegistry app)
    {
        var s = app.Services;
        var git = s.Git = new GitServices(s);
        DiffInk.Follow(s);
        git.Diff.RemovedFromChat += text => s.Composer?.RemoveFromChat(text);

        app.Surface(new("diff", Texts.Panel_Changes, AppIcon.Diff, 'D', x => new DiffPanelView(x, git.Diff)));
        app.Surface(new("pr", Texts.Git_PullRequestSurface, AppIcon.PullRequest, 'P', x => new BranchPullView(x, git.Linked)) { Advanced = true });
        app.Surface(new("linked", Texts.Git_LinkedSurface, AppIcon.Link, 'L', x => new LinkedView(x, git.Linked)) { Advanced = true });
        app.Page(new(PageIds.PullRequests, Texts.Palette_PullRequests, (x, _) => new PullsPageView(x, git)));
        ForgeRoute.Pull = (number, url) =>
        {
            // The page first: it opens the row once the list is there.
            s.Shell.ShowPage(PageIds.PullRequests);
            git.Pulls.Ask(number, url);
        };
        s.Conversation.PullRequestAsked = url => ForgeRoute.Take(s, url);

        void Dialog(string id, Func<object?, Action, Microsoft.UI.Xaml.UIElement> create) =>
            app.Overlay(new(id, OverlayFrame.Dialog, (_, argument) => create(argument, () => s.Shell.Overlays.Close(id))));
        Dialog(GitDialogs.Commit, (a, close) => new CommitDialog(s, new CommitModel(s, git.Repo, (RepoAction)a!), close));
        Dialog(GitDialogs.Publish, (_, close) => new PublishDialog(new PublishModel(git.Repo), close));
        Dialog(GitDialogs.CreatePull, (_, close) => new CreatePullDialog(new CreatePullModel(s, git.Repo), close));
        Dialog(GitDialogs.PickPull, (a, close) => new PickPullDialog(new PickPullModel(s, git.Repo, git.Forge, (RepoAction)a! == RepoAction.CheckoutPr), close));
        Dialog(GitDialogs.Conflicts, (a, close) =>
        {
            var model = new ConflictsModel(s, git.Repo, (string)a!);
            // The banner over the diff and the diff itself follow what the window did.
            model.Resolved += () => _ = git.Diff.LoadAsync();
            return new ConflictsView(s, model, close);
        });

        s.Commands.Handle("pullRequest.copyNumber", () =>
        {
            if (git.Linked.BranchPull is not { } number) return false;
            if (s.Copy($"#{number}", Texts.Git_PrNumber)) s.Toasts.Show(ToastKind.Success, Texts.Copy_Done.Fill(("what", Texts.Git_PrNumber)));
            return true;
        }, () => git.Linked.BranchPull is not null);
    }
}
