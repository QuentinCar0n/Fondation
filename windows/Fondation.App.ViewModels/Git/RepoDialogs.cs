using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Git;

/// <summary>"Commit", "Commit &amp; push", "Commit, push &amp; create PR": which files, the message, the branch.</summary>
public sealed partial class CommitModel : ObservableObject
{
    private readonly AppModel app;
    private readonly RepoModel repo;
    private readonly HashSet<string> excluded = [];

    internal CommitModel(AppModel app, RepoModel repo, RepoAction action)
    {
        (this.app, this.repo) = (app, repo);
        var control = repo.Control;
        Branch = control.branch;
        OnDefaultBranch = control.onDefaultBranch;
        Texts = Rust.CommitDialogTexts(action, Branch);
    }

    internal CommitDialogTexts Texts { get; }
    public string Branch { get; }
    public bool OnDefaultBranch { get; }
    public IReadOnlyList<ChangedFile> Files { get; private set; } = [];

    [ObservableProperty] public partial string Message { get; set; } = "";

    /// <summary>Null until "Commit on new branch" was pressed once.</summary>
    [ObservableProperty] public partial string? NewBranch { get; set; }
    [ObservableProperty] public partial bool Busy { get; private set; }
    [ObservableProperty] public partial string Error { get; private set; } = "";

    public IReadOnlyList<string> Included => [.. Files.Select(f => f.Path).Where(p => !excluded.Contains(p))];
    public bool All => excluded.Count == 0;
    public string Count => App.Texts.Commit_Count.Fill(("included", Included.Count), ("total", Files.Count));
    public bool CanCommit => Included.Count > 0 && !Busy;

    /// <summary>A default branch asks before the commit.</summary>
    public bool AsksFirst => OnDefaultBranch && NewBranch is null;

    public bool Includes(string path) => !excluded.Contains(path);

    public void Include(string path, bool on)
    {
        if (on) excluded.Remove(path); else excluded.Add(path);
        OnPropertyChanged(nameof(Included));
    }

    public void IncludeAll(bool on)
    {
        excluded.Clear();
        if (!on) excluded.UnionWith(Files.Select(f => f.Path));
        OnPropertyChanged(nameof(Included));
    }

    public async Task LoadAsync()
    {
        Files = await repo.ChangedFilesAsync();
        OnPropertyChanged(nameof(Files));
    }

    /// <summary>The first press shows the field of the branch; true: commit now.</summary>
    public bool OnNewBranch()
    {
        if (NewBranch is not null) return true;
        NewBranch = Texts.newBranch;
        return false;
    }

    public void TakeFeatureBranch() => NewBranch ??= Texts.newBranch;

    public void OpenInEditor(string path) => app.OpenFile(Path.Combine(repo.Root, path.Replace('/', Path.DirectorySeparatorChar)));

    /// <summary>True: all is done, the dialog closes. Else <see cref="Error"/> says how far it went.</summary>
    public async Task<bool> CommitAsync()
    {
        if (!CanCommit) return false;
        Busy = true;
        Error = "";
        try
        {
            Error = await StepsAsync() ?? "";
            return Error.Length == 0;
        }
        finally { Busy = false; }
    }

    private async Task<string?> StepsAsync()
    {
        var (project, scope) = (repo.Project?.Id ?? "", repo.Scope);
        if (await repo.RunAsync(new GitAction.CommitSelected([.. Included], Message, NewBranch)) is { } why) return why;
        if (!Texts.pushes) return null;
        if (await repo.PushAsync() is { } push) return App.Texts.Commit_NotPushed.Fill(("error", push));
        if (!Texts.createsPullRequest) return null;
        var title = Rust.CommitPullRequestTitle(Message, NewBranch, Branch);
        var answer = await app.Core.RunAsync(Rust.CreatePullRequestPlan(project, scope, title, Message, false, ""));
        switch (Rust.CreatedPullRequest((ushort)answer.Status, answer.Body))
        {
            case CreatedPullRequest.Created { url: { Length: > 0 } url }: app.OpenLink(url); break;
            case CreatedPullRequest.Failed f: return App.Texts.Commit_NoPullRequest.Fill(("error", f.message));
        }
        return null;
    }
}

/// <summary>"Publish repository": where, then which one.</summary>
public sealed partial class PublishModel(RepoModel repo) : ObservableObject
{
    public string Name { get; } = repo.Project?.Name is { Length: > 0 } n ? n : Texts.Git_Repository;

    /// <summary>0: the host; 1: the repository.</summary>
    [ObservableProperty] public partial int Step { get; set; }
    [ObservableProperty] public partial string Provider { get; set; } = "github";
    [ObservableProperty] public partial string Repository { get; set; } = "";
    [ObservableProperty] public partial bool IsPublic { get; set; }
    [ObservableProperty] public partial string Remote { get; set; } = "origin";
    [ObservableProperty] public partial string Protocol { get; set; } = "ssh";
    [ObservableProperty] public partial bool Busy { get; private set; }
    [ObservableProperty] public partial string Error { get; private set; } = "";

    /// <summary>"web-shop is now live on Github", or "".</summary>
    [ObservableProperty] public partial string Done { get; private set; } = "";

    public string Placeholder => (Provider == "github" ? Texts.Publish_NameOrUrl : Texts.Publish_GitUrl).Fill(("name", Name));

    public async Task PublishAsync()
    {
        if (Busy) return;
        Busy = true;
        Error = "";
        var request = Rust.PublishRequest(Repository, Name, Provider, Remote, IsPublic, Protocol);
        var why = await repo.RunAsync(request.action);
        Busy = false;
        if (why is null) Done = request.done; else Error = why;
    }
}

/// <summary>"Create PR" for the branch that is checked out.</summary>
public sealed partial class CreatePullModel : ObservableObject
{
    private readonly AppModel app;
    private readonly RepoModel repo;

    public CreatePullModel(AppModel app, RepoModel repo)
    {
        (this.app, this.repo) = (app, repo);
        Branch = repo.Control.branch;
        Title = Rust.BranchPullRequestTitle(Branch);
    }

    public string Branch { get; }
    [ObservableProperty] public partial string Title { get; set; }
    [ObservableProperty] public partial string Body { get; set; } = "";
    [ObservableProperty] public partial string Base { get; set; } = "";
    [ObservableProperty] public partial bool Draft { get; set; }
    [ObservableProperty] public partial bool Busy { get; private set; }
    [ObservableProperty] public partial string Error { get; private set; } = "";

    public bool CanCreate => !Busy && Title.Trim().Length > 0;

    /// <summary>True: made, and open in the browser.</summary>
    public async Task<bool> CreateAsync()
    {
        if (!CanCreate || repo.Project is not { } p) return false;
        Busy = true;
        Error = "";
        var answer = await app.Core.RunAsync(Rust.CreatePullRequestPlan(p.Id, repo.Scope, Title.Trim(), Body, Draft, Base));
        Busy = false;
        switch (Rust.CreatedPullRequest((ushort)answer.Status, answer.Body))
        {
            case CreatedPullRequest.Failed f: Error = f.message; return false;
            case CreatedPullRequest.Created { url: { Length: > 0 } url }: app.OpenLink(url); break;
        }
        return true;
    }
}

/// <summary>
/// The open pull requests of the project: to link some to the thread, or to check one out by its number, its
/// address or its place in the list.
/// </summary>
internal sealed partial class PickPullModel(AppModel app, RepoModel repo, ForgeModel forge, bool checkout) : ObservableObject
{
    private List<ActivityPullRequest> all = [];

    public bool Checkout { get; } = checkout;
    public string? ThreadId { get; } = app.Shell.ThreadId;
    [ObservableProperty] public partial string Query { get; set; } = "";
    [ObservableProperty] public partial bool Loading { get; private set; } = true;
    [ObservableProperty] public partial bool Resolving { get; private set; }
    [ObservableProperty] public partial string LoadError { get; private set; } = "";
    [ObservableProperty] public partial string Error { get; private set; } = "";

    internal IReadOnlyList<ActivityPullRequest> Matches => [.. all.Where(p => Rust.PullRequestAnswers(Query, p.number, p.title, p.headRef, p.author))];

    public bool IsLinked(ulong number) => forge.LinkedPulls(ThreadId).Contains(number);

    /// <summary>What stands in the place of the list, or "".</summary>
    public string Status =>
        LoadError.Length > 0 ? $"{Texts.PickPull_Unreadable} {LoadError}"
        : Loading ? Texts.PickPull_Loading
        : Matches.Count > 0 ? ""
        : Query.Trim().Length == 0 ? Texts.PickPull_None
        : Texts.PickPull_NoMatch.Fill(("query", Query.Trim()));

    public bool CanCheckOut => !Resolving && (Rust.PullRequestReference(Query) is not null || Matches.Count == 1);

    public async Task LoadAsync()
    {
        if (repo.Project is not { } p) { Loading = false; return; }
        var answer = await forge.ListAsync(ActivityListKind.PullRequests, "open", 100);
        try
        {
            if (!answer.Ok) LoadError = ForgeModel.Failure(answer);
            else
            {
                var list = Rust.ActivityPullRequests(answer.Body);
                if (list.info.errors.Find(e => e.projectId == p.Id) is { } e) LoadError = e.message;
                else all = [.. list.items.Where(i => i.projectId == p.Id)];
            }
        }
        catch (LogicException e) { LoadError = e.Message; }
        Loading = false;
        OnPropertyChanged(nameof(Matches));
    }

    public void ToggleLink(ulong number)
    {
        if (ThreadId is null) { Error = Texts.PickPull_CannotLink; return; }
        forge.LinkPull(ThreadId, number, !IsLinked(number));
        Error = "";
        OnPropertyChanged(nameof(Matches));
    }

    /// <summary>True: it is checked out. It is read first: it must be of this project.</summary>
    public async Task<bool> CheckOutAsync()
    {
        if (Resolving || repo.Project is not { } p) return false;
        if ((Rust.PullRequestReference(Query) ?? (Matches.Count == 1 ? Matches[0].number : null)) is not { } n)
        {
            Error = Texts.PickPull_Enter;
            return false;
        }
        Resolving = true;
        Error = "";
        var read = await forge.DetailAsync(p.Id, n, false);
        var why = read.Ok ? await forge.ActAsync(p.Id, n, new ForgeAction.PrCheckout()) : ForgeModel.Failure(read);
        if (why is null) await repo.RefreshAsync();
        Resolving = false;
        if (why is not null) Error = Texts.PickPull_CheckoutFailed.Fill(("error", why));
        return why is null;
    }
}
