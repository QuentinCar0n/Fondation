using System.Text.Json;
using System.Text.Json.Nodes;
using Fondation.App.Core;
using Fondation.App.Git;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Surfaces;

/// <summary>The checkout of a project as git sees it.</summary>
public sealed record GitFacts(bool IsRepository, string? Branch, int Dirty, int Ahead);

public sealed record PullRequestFacts(ulong Number, string Title, string HeadRef, string Url, bool IsDraft, string? Review);

public sealed record IssueFacts(ulong Number, string Title, bool Open, string Url);

/// <summary>A scheduled task; <paramref name="Json"/> is the whole, to send it back.</summary>
public sealed record ScheduleFacts(string Id, string ProjectId, string Title, bool Enabled, string? LastThreadId, string Json);

/// <summary>
/// What the panel and its card know of the active project: git, pull requests, issues, automations. An answer that
/// cannot be read keeps what was there. Lives on the UI thread.
/// </summary>
public sealed class ProjectFacts
{
    private readonly AppModel app;
    private readonly RepoModel repo;
    private readonly HashSet<string> listed = [];
    private string? of, statusJson, refsJson;
    private bool schedulesRead;

    /// <param name="repo">The state of the repository, which the area Git reads.</param>
    public ProjectFacts(AppModel app, RepoModel repo)
    {
        (this.app, this.repo) = (app, repo);
        repo.Changed += Take;
        app.Shell.PropertyChanged += (_, e) => { if (e.PropertyName is nameof(ShellViewModel.ActiveProject) or nameof(ShellViewModel.ThreadId)) Follow(); };
        Follow();
        Take();
    }

    public event Action? Changed;

    /// <summary>Null until git answered for this project.</summary>
    public GitFacts? Git { get; private set; }

    /// <summary>The names of the local branches.</summary>
    public IReadOnlyList<string> Branches { get; private set; } = [];
    public bool HasRemote { get; private set; }
    public IReadOnlyList<PullRequestFacts> PullRequests { get; private set; } = [];
    public IReadOnlyList<IssueFacts> Issues { get; private set; } = [];
    public IReadOnlyList<ScheduleFacts> Schedules { get; private set; } = [];

    private string? Project => app.Shell.ActiveProject is { Id: not ProjectInfo.NoProjectId } p ? p.Id : null;

    private void Follow()
    {
        if (Project == of) return;
        of = Project;
        (PullRequests, Issues) = ([], []);
        Changed?.Invoke();
    }

    private void Take()
    {
        if (repo.StatusJson == statusJson && repo.RefsJson == refsJson) return;
        (statusJson, refsJson) = (repo.StatusJson, repo.RefsJson);
        Git = null;
        if (new CoreAnswer(200, statusJson ?? "").Json is { ValueKind: JsonValueKind.Object } s) Git = new GitFacts(Flag(s, "is_repo"), Text(s, "branch"), (int)Number(s, "dirty_files"), (int)Number(s, "ahead"));
        Branches = [.. repo.Refs.Where(r => !r.Remote && r.Name.Length > 0).Select(r => r.Name)];
        HasRemote = repo.Refs.Any(r => r.Remote);
        Changed?.Invoke();
    }

    private async Task<CoreAnswer?> AskAsync(GitAction action)
    {
        if (Project is not { } id || app.Core.Connection != CoreConnection.Online) return null;
        var answer = await app.Core.RunAsync(Rust.GitPlan(id, null, action));
        return Project == id && answer.Ok ? answer : null;
    }

    public Task RefreshGitAsync() => repo.RefreshAsync();

    /// <summary>Pull requests and issues, asked for once for each project; again with <paramref name="again"/>.</summary>
    public async Task ReadListsAsync(bool again = false)
    {
        if (Project is not { } id || (!listed.Add(id) && !again && PullRequests.Count > 0)) return;
        if (await AskAsync(new GitAction.PullRequests()) is { } prs && prs.Json is { ValueKind: JsonValueKind.Array } p)
        {
            PullRequests = [.. p.EnumerateArray().Select(x => new PullRequestFacts((ulong)Number(x, "number"), Text(x, "title") ?? "", Text(x, "head_ref") ?? "", Text(x, "url") ?? "", Flag(x, "is_draft"), Text(x, "review_decision")))];
            Changed?.Invoke();
        }
        if (await AskAsync(new GitAction.Issues()) is { } issues && issues.Json is { ValueKind: JsonValueKind.Array } i)
        {
            Issues = [.. i.EnumerateArray().Select(x => new IssueFacts((ulong)Number(x, "number"), Text(x, "title") ?? "", string.Equals(Text(x, "state"), "open", StringComparison.OrdinalIgnoreCase), Text(x, "url") ?? ""))];
            Changed?.Invoke();
        }
    }

    public async Task ReadSchedulesAsync(bool again = false)
    {
        if (schedulesRead && !again) return;
        var answer = await app.Core.GetAsync("/api/schedules");
        if (answer.Json is not { ValueKind: JsonValueKind.Array } list) return;
        schedulesRead = true;
        Schedules = [.. list.EnumerateArray().Select(x => new ScheduleFacts(Text(x, "id") ?? "", Text(x, "project_id") ?? "", Text(x, "title") ?? "", Flag(x, "enabled"), Text(x, "last_thread_id"), x.GetRawText()))];
        Changed?.Invoke();
    }

    // What a person does with them

    public async Task RunScheduleAsync(ScheduleFacts task)
    {
        var answer = await app.Core.PostAsync($"/api/schedules/{Uri.EscapeDataString(task.Id)}/run");
        if (!answer.Ok) Fail(Rust.ScheduleFailureTitle(ScheduleCall.Run), answer);
        await app.Core.RefreshAsync();
        await ReadSchedulesAsync(true);
    }

    public async Task EnableScheduleAsync(ScheduleFacts task, bool on)
    {
        var body = JsonNode.Parse(task.Json)!.AsObject();
        body["enabled"] = on;
        var answer = await app.Core.RequestAsync("POST", "/api/schedules", body.ToJsonString());
        if (!answer.Ok) Fail(Rust.ScheduleFailureTitle(ScheduleCall.Update), answer);
        await ReadSchedulesAsync(true);
    }

    /// <summary>The commit a merge must find: the head the forge shows when the question is asked.</summary>
    public async Task<string?> HeadOfAsync(ulong number)
    {
        if (Project is not { } id) return null;
        return (await app.Core.GetAsync($"/api/activity/projects/{Uri.EscapeDataString(id)}/prs/{number}")).Json is { ValueKind: JsonValueKind.Object } detail ? Text(detail, "head_oid") : null;
    }

    public async Task MergeAsync(ulong number, string? head)
    {
        if (Project is not { } id) return;
        var answer = await app.Core.RunAsync(Rust.GitPlan(id, null, new GitAction.MergePullRequest(number, "squash", head)));
        if (!answer.Ok) app.Toasts.Show(ToastKind.Error, Texts.Details_MergeFailed, answer.Body.Trim() is { Length: > 0 } ? answer.Failure : "");
        await ReadListsAsync(true);
    }

    /// <summary>Another branch, or a new one with "branch".</summary>
    public async Task<bool> SwitchAsync(string name, bool create = false)
    {
        if (await repo.RunAsync(create ? new GitAction.CreateBranch(name) : new GitAction.Switch(name)) is not { } why) return true;
        app.Toasts.Show(ToastKind.Error, create ? Texts.Branch_CreateFailed : Texts.Branch_SwitchFailed, why);
        return false;
    }

    private void Fail(string title, CoreAnswer answer) => app.Toasts.Show(ToastKind.Error, title, answer.Failure);

    // "Branch changed from": the thread ran on another branch than the one checked out now

    private const string DismissedKey = "branchChangeNoticeDismissed";

    internal BranchChange? BranchChanged
    {
        get
        {
            if (app.Shell.Current?.Full is not { projectId: { } project } t || Git is null) return null;
            var change = Rust.BranchChangeNotice(new(project, t.branch, t.worktreePath, statusJson, Project, refsJson, Project));
            return change is not null && !Rust.BranchNoticeDismissed(app.Prefs.Text(DismissedKey), t.id, change) ? change : null;
        }
    }

    /// <summary>"Restoring...".</summary>
    public bool Restoring { get; private set; }

    internal async Task RestoreAsync(BranchChange change)
    {
        if (Restoring) return;
        Restoring = true;
        Changed?.Invoke();
        await SwitchAsync(change.from);
        Restoring = false;
        Changed?.Invoke();
    }

    internal void DismissBranch(BranchChange change)
    {
        if (app.Shell.ThreadId is { } id) app.Prefs.Set(DismissedKey, Rust.DismissBranchNotice(app.Prefs.Text(DismissedKey), id, change));
        Changed?.Invoke();
    }

    private static string? Text(JsonElement o, string name) => o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
    private static bool Flag(JsonElement o, string name) => o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.True;
    private static double Number(JsonElement o, string name) => o.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number ? v.GetDouble() : 0;
}
