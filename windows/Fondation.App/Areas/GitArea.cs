using Fondation.App.Controls;
using Fondation.App.Navigation;
using Fondation.App.Shell;

namespace Fondation.App.Areas;

/// <summary>Changes, pull requests, conflicts. Parity list: <c>mac/git.md</c>.</summary>
internal static class GitArea
{
    public static void Register(AppRegistry app)
    {
        app.Surface(new("diff", Texts.Panel_Changes, AppIcon.Diff, 'D', _ => new Placeholder(Texts.Panel_Changes)) { Built = false });
        app.Surface(new("pr", "Pull request", AppIcon.PullRequest, 'P', _ => new Placeholder("Pull request")) { Advanced = true, Built = false });
        app.Surface(new("linked", "Linked items", AppIcon.Link, 'L', _ => new Placeholder("Linked items")) { Advanced = true, Built = false });
        app.Page(new(PageIds.PullRequests, Texts.Palette_PullRequests, (_, _) => new Placeholder(Texts.Palette_PullRequests)));
    }
}
