using Fondation.App.Core;
using Fondation.App.Git;
using uniffi.fondation_client_core;

namespace Fondation.App.Issues;

/// <summary>The page of an issue: what it shows and every write, with its question (IssueDetailPage). Lives on the UI thread.</summary>
internal sealed class IssuePage(AppModel app, ForgeModel forge, ActivityIssue row)
{
    private List<ForgeComment> older = [];
    private ulong? olderLeft;
    private IReadOnlyList<ForgeLabel>? labels;
    private IReadOnlyList<string>? people;

    public ForgeModel Forge { get; } = forge;
    public ActivityIssue Row { get; } = row;
    public ulong Number => Row.number;
    public string Project => Row.projectId;
    public ForgeIssue? Detail { get; private set; }
    public IReadOnlyList<ActivityPullRequest> Pulls { get; private set; } = [];
    public string Error { get; private set; } = "";
    public bool Loading { get; private set; }
    public bool LoadingOlder { get; private set; }
    public bool Busy { get; private set; }
    public ForgeBanner? Banner { get; private set; }

    public event Action? Changed;
    public event Action<ForgeAsk>? Asked;
    public event Action? Written;

    public string Title => Detail?.title ?? Row.title;
    public string Url => Detail?.url ?? Row.url;
    public string Author => Detail?.author ?? Row.author;
    public bool IsOpen => Detail?.isOpen ?? Row.state.Equals("OPEN", StringComparison.OrdinalIgnoreCase);
    public long? OpenedMs => Rust.ForgeDateMs(Detail?.createdAt ?? Row.updatedAt);

    /// <summary>False: the host said no. Unknown rights: let the person try.</summary>
    public bool CanTriage => Detail?.viewerCanTriage != false;

    // The composer

    public string Text { get; set; } = "";
    public string Comment => Text.Trim();
    public bool Closes { get; set { field = value; Tell(); } }
    public bool HasAudiences => Detail?.commentAudiences?.Contains("internal") == true;
    public bool Internal { get; set { field = value; Tell(); } }
    public bool CanComment => !Busy && Comment.Length > 0;

    public void Tell() => Changed?.Invoke();

    public void Say(ForgeBanner? banner)
    {
        Banner = banner;
        Tell();
    }

    public async Task LoadAsync()
    {
        if (Loading) return;
        Loading = true;
        (older, olderLeft) = ([], null);
        Tell();
        var answer = await Forge.DetailAsync(Project, Number, true);
        if (answer.Ok)
        {
            try
            {
                Detail = Rust.ForgeIssue(answer.Body);
                Error = "";
            }
            catch (LogicException e) { Error = e.Message; }
        }
        else Error = ForgeModel.Failure(answer);
        Loading = false;
        Tell();
        if (Error.Length > 0) return;
        var pulls = await Forge.ListAsync(ActivityListKind.PullRequests, "all", 50);
        try { if (pulls.Ok) Pulls = Rust.PullsOfIssue(pulls.Body, Project, Number); }
        catch (LogicException) { }
        Tell();
    }

    /// <summary>The older ones that were read, then those of the detail.</summary>
    public IReadOnlyList<ForgeComment> Comments => [.. older, .. Detail?.comments ?? []];

    /// <summary>"3 comments": those of the first page.</summary>
    public string Count => (Detail?.comments.Count ?? 0) is var n && n == 1 ? Texts.Issue_OneComment : Texts.Issue_Comments.Fill(("count", n));

    public bool HasOlder => (olderLeft ?? Detail?.olderComments ?? 0) > 0;

    public async Task LoadOlderAsync()
    {
        if (LoadingOlder) return;
        LoadingOlder = true;
        Tell();
        var answer = await app.Core.RunAsync(Rust.IssuePlan(Project, Number, new IssueCall.OlderComments((uint)Comments.Count)));
        LoadingOlder = false;
        try
        {
            if (!answer.Ok) Say(new(ForgeModel.Failure(answer), true));
            else
            {
                var page = Rust.IssueCommentsPage(answer.Body);
                older = [.. page.comments, .. older];
                olderLeft = page.older;
            }
        }
        catch (LogicException e) { Say(new(e.Message, true)); }
        Tell();
    }

    // Writes

    private async Task<bool> RunAsync(ForgeAction action, string done, Action? then = null)
    {
        if (Busy) return false;
        Busy = true;
        Tell();
        var why = await Forge.ActAsync(Project, Number, action);
        Busy = false;
        Written?.Invoke();
        if (why is not null)
        {
            Say(new(why, true));
            return false;
        }
        then?.Invoke();
        if (done.Length > 0) Say(new(done, false));
        await LoadAsync();
        return true;
    }

    private (string, object) N => ("number", Number);

    public async Task<bool> SaveTitleAsync(string title)
    {
        title = title.Trim();
        if (title.Length == 0) return false;
        return title == Title || await RunAsync(new ForgeAction.IssueEditTitle(title), Texts.Pull_TitleDone);
    }

    public Task<bool> SaveBodyAsync(string body) => RunAsync(new ForgeAction.IssueEditBody(body), Texts.Pull_BodyDone);

    /// <param name="planned">Completed, or not planned.</param>
    public void AskClose(bool planned)
    {
        var reason = planned ? "completed" : "not planned";
        Asked?.Invoke(new(Texts.Issue_CloseTitle.Fill(N, ("reason", reason)), Texts.Issue_CloseText, Texts.Issue_CloseButton,
            _ => RunAsync(new ForgeAction.IssueClose(reason), Texts.Pull_Closed.Fill(N)), true));
    }

    public void AskReopen() => Asked?.Invoke(new(Texts.Pull_ReopenTitle.Fill(N), Texts.Issue_ReopenText, Texts.Pull_Reopen,
        _ => RunAsync(new ForgeAction.IssueReopen(), Texts.Pull_Reopened.Fill(N))));

    public async Task SubmitAsync()
    {
        if (!CanComment) return;
        var body = Comment;
        var kept = HasAudiences && Internal;
        if (!(Closes && IsOpen))
        {
            await RunAsync(new ForgeAction.IssueComment(body, kept), Texts.Pull_CommentPosted, () => Text = "");
            return;
        }
        // The audience goes with the comment here too; the Mac forgets it on this path.
        Asked?.Invoke(new(Texts.Issue_CommentCloseTitle.Fill(N), Texts.Issue_CommentCloseText, Texts.Issue_CommentClose, async _ =>
        {
            if (!await RunAsync(new ForgeAction.IssueComment(body, kept), "", () => { Text = ""; Closes = false; })) return;
            await RunAsync(new ForgeAction.IssueClose("completed"), Texts.Issue_CommentedClosed.Fill(N));
        }));
    }

    public string LabelsError { get; private set; } = "";

    /// <summary>Those of the repository, and those of the issue that are not in the list. Read once.</summary>
    public async Task<IReadOnlyList<ForgeLabel>> LabelsAsync()
    {
        if (labels is null)
        {
            var answer = await app.Core.RunAsync(Rust.ForgeLabelsPlan(Project));
            LabelsError = answer.Ok ? "" : ForgeModel.Failure(answer);
            if (answer.Json is { } json) labels = ForgeReads.Labels(json);
        }
        var known = labels ?? [];
        return [.. known, .. (Detail?.labels ?? []).Where(l => known.All(k => k.name != l.name))];
    }

    public async Task ChangeLabelsAsync(IReadOnlyCollection<string> next)
    {
        var change = Rust.ForgeChange([.. Detail?.labels.Select(l => l.name) ?? []], [.. next]);
        if (change.add.Count + change.remove.Count > 0) await RunAsync(new ForgeAction.IssueEditLabels(change.add, change.remove), Texts.Pull_LabelsDone);
    }

    public async Task<IReadOnlyList<string>> PeopleAsync() => people ??= await ForgeReads.PeopleAsync(Forge, Project);

    /// <summary>Who can be chosen: the page's people, and those of the repository.</summary>
    public IReadOnlyList<string> Candidates(IReadOnlyList<string> assignable) =>
        Rust.ReviewCandidates([.. Detail?.assignees ?? [], Author, .. Comments.Select(c => c.author)], [.. assignable], "");

    public async Task ChangeAssigneesAsync(IReadOnlyCollection<string> next)
    {
        var change = Rust.ForgeChange([.. Detail?.assignees ?? []], [.. next]);
        if (change.add.Count + change.remove.Count > 0) await RunAsync(new ForgeAction.IssueEditAssignees(change.add, change.remove), Texts.Issue_AssigneesDone);
    }

    // Threads

    public IReadOnlyList<ThreadView> Threads => Forge.ThreadsOf(Project);
    public IReadOnlyList<ThreadView> Linked => [.. Threads.Where(t => IsLinked(t.id))];
    public bool IsLinked(string thread) => Forge.LinkedIssues(thread).Contains(Number);

    /// <summary>The open thread, when it is of this project and not linked yet.</summary>
    public string? OpenThread => app.Shell.ThreadId is { } id && Threads.Any(t => t.id == id) && !IsLinked(id) ? id : null;

    public void Link(string thread, bool on)
    {
        Forge.LinkIssue(thread, Number, on);
        Tell();
    }

    public Task StartThreadAsync() => IssueList.StartThreadAsync(app, Forge, Project, Number, Title, Url);
    public void CopyLink() => app.Copy(Url, "");
    public void Open() => app.OpenLink(Url);
    public void OpenLink(string url) => app.OpenLink(url);
}
