using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Git;

/// <summary>
/// The pull requests and issues of the open thread, for the two surfaces of the panel: the linked list, and the
/// pull request of the branch. Which show is the core's rule (<c>pull_request_panel</c>). Lives on the UI thread.
/// </summary>
internal sealed class LinkedModel
{
    private const string Dismissed = "fondation.dismissedPRs.", Watched = "fondation.watchedPRs.", ByHand = "fondation.linkedPRs.";
    private readonly AppModel app;
    private readonly RepoModel repo;
    private string pullsJson = "[]", issuesJson = "[]";
    private readonly Dictionary<ulong, string> details = [];
    private int round, views;
    private (string? Project, string? Thread) shown;
    private CancellationTokenSource? watching;

    public LinkedModel(AppModel app, RepoModel repo, ForgeModel forge)
    {
        (this.app, this.repo, Forge) = (app, repo, forge);
        repo.Changed += Follow;
        forge.LinksChanged += () => { if (views > 0) _ = LoadAsync(); };
        repo.TurnEnded += run => _ = OpenPanelsAsync(run);
    }

    public ForgeModel Forge { get; }
    public event Action? Changed;

    public PullRequestPanel Panel { get; private set; } = Rust.PullRequestPanel(new PullRequestPanelInput("[]", "[]", [], [], [], [], null));
    public bool Loading { get; private set; }

    /// <summary>The pull request of the branch, for the surface that shows one.</summary>
    public PullRequestPage? Current { get; private set; }

    public bool HasProject => repo.Project is not null;

    /// <summary>The id the links are kept under: the thread, else the project.</summary>
    private string Key => app.Shell.ThreadId ?? repo.Project?.Id ?? "none";
    private string ProjectId => repo.Project?.Id ?? "";

    private Dictionary<string, string> WatchedNow
    {
        get
        {
            try { return JsonSerializer.Deserialize<Dictionary<string, string>>(app.Prefs.Text(Watched + ProjectId) is { Length: > 0 } json ? json : "{}") ?? []; }
            catch (JsonException) { return []; }
        }
    }

    public void Appear()
    {
        views++;
        _ = LoadAsync();
    }

    public void Disappear()
    {
        if (--views > 0) return;
        watching?.Cancel();
        watching = null;
    }

    private void Follow()
    {
        if (shown != (repo.Project?.Id, app.Shell.ThreadId)) _ = LoadAsync();
        else if (views > 0) Draw();
    }

    public async Task LoadAsync()
    {
        var mine = ++round;
        var now = (repo.Project?.Id, app.Shell.ThreadId);
        if (now != shown)
        {
            shown = now;
            (pullsJson, issuesJson, Current) = ("[]", "[]", null);
            details.Clear();
            Draw();
        }
        if (repo.Project is not { } p || app.Core.Connection != CoreConnection.Online) return;
        // Nobody looks: only the list, for the number of the branch and the panel that opens by itself.
        Loading = views > 0;
        var pulls = await app.Core.RunAsync(Rust.GitPlan(p.Id, repo.Scope, new GitAction.PullRequests()));
        if (mine != round) return;
        if (pulls.Ok) pullsJson = pulls.Body;
        if (views == 0) { Draw(); return; }
        var issues = await app.Core.RunAsync(Rust.GitPlan(p.Id, null, new GitAction.Issues()));
        if (mine != round) return;
        if (issues.Ok) issuesJson = issues.Body;
        foreach (var n in Forge.LinkedPulls(Key))
        {
            var one = await ReadAsync(p.Id, n);
            if (mine != round) return;
            if (one is not null) details[n] = one;
        }
        Draw();
        if (Panel.current is { } number)
        {
            var one = await ReadAsync(p.Id, number);
            if (mine != round) return;
            try { Current = one is null ? null : Rust.PullRequestPage(one, WatchedNow, p.Name); }
            catch (LogicException) { Current = null; }
        }
        else Current = null;
        Loading = false;
        Draw();
        Watch();
    }

    private async Task<string?> ReadAsync(string project, ulong number) =>
        await Forge.ReadAsync($"/api/projects/{project}/prs/{number}") is { Ok: true } answer ? answer.Body : null;

    private void Draw()
    {
        var branch = app.Shell.Current?.Full.branch is { Length: > 0 } b ? b : repo.Branch;
        var linked = Forge.LinkedPulls(Key);
        Panel = Rust.PullRequestPanel(new PullRequestPanelInput(pullsJson, issuesJson, [.. details.Where(d => linked.Contains(d.Key)).Select(d => d.Value)],
            [.. Forge.Numbers(Dismissed, Key)], WatchedNow, [.. Forge.LinkedIssues(app.Shell.ThreadId)], branch));
        Changed?.Invoke();
    }

    /// <summary>While one is watched, the lists are read again every minute.</summary>
    private void Watch()
    {
        watching?.Cancel();
        watching = null;
        if (Panel.refreshAfterMs is { } wait && views > 0) _ = Again(TimeSpan.FromMilliseconds(wait), (watching = new()).Token);
        async Task Again(TimeSpan after, CancellationToken stop)
        {
            try { await Task.Delay(after, stop); }
            catch (OperationCanceledException) { return; }
            await LoadAsync();
        }
    }

    /// <summary>The number the command "Copy pull request number" takes: the one of the branch, else the first linked.</summary>
    public ulong? BranchPull
    {
        get
        {
            var branch = app.Shell.Current?.Full.branch is { Length: > 0 } b ? b : repo.Branch;
            return Panel.pullRequests.Find(p => p.headRef == branch)?.number ?? (Forge.LinkedPulls(app.Shell.ThreadId) is { Count: > 0 } linked ? linked[0] : null);
        }
    }

    // What the menus do

    public void Dismiss(ulong number) { Forge.Link(Dismissed, Key, number, true); }

    public void Restore()
    {
        app.Prefs.Set(Dismissed + Key, "[]");
        Draw();
    }

    public void Unlink(ulong number)
    {
        details.Remove(number);
        Forge.Link(ByHand, Key, number, false);
    }

    public void UnlinkIssue(ulong number)
    {
        if (app.Shell.ThreadId is { } id) Forge.LinkIssue(id, number, false);
    }

    /// <summary>Starts (true) or stops watching; null: it was opened, what changed is seen.</summary>
    public void Watch(ulong number, bool? on)
    {
        if (Json(number) is not { } json) return;
        try { app.Prefs.Set(Watched + ProjectId, JsonSerializer.Serialize(Rust.WatchPullRequest(WatchedNow, json, on))); }
        catch (LogicException) { return; }
        Draw();
        Watch();
    }

    private string? Json(ulong number)
    {
        if (details.TryGetValue(number, out var kept)) return kept;
        using var list = JsonDocument.Parse(pullsJson);
        return list.RootElement.ValueKind != JsonValueKind.Array ? null
            : list.RootElement.EnumerateArray().FirstOrDefault(p => p.GetProperty("number").GetUInt64() == number) is { ValueKind: JsonValueKind.Object } found ? found.GetRawText() : null;
    }

    /// <summary>"" when it is linked now, else what the dialog says and stays open for.</summary>
    public async Task<string> LinkAsync(string text)
    {
        switch (Rust.ParsePullRequestLink(text))
        {
            case PullRequestLink.Invalid i: return i.message;
            case PullRequestLink.Number { number: var n } when repo.Project is { } p:
                if (await ReadAsync(p.Id, n) is not { } json) return Rust.PullRequestNotFound(n);
                details[n] = json;
                Forge.Link(ByHand, Key, n, true);
                return "";
            default: return Texts.Git_ActionFailedText;
        }
    }

    /// <summary>"Squash and merge" of the surface: null when it is merged, else why not.</summary>
    public async Task<string?> MergeAsync()
    {
        if (Current is not { } c || repo.Project is not { } p) return null;
        var action = new GitAction.MergePullRequest(c.summary.number, "squash", c.headSha);
        var answer = await app.Core.RunAsync(Rust.GitPlan(p.Id, null, action));
        var why = Rust.GitActionFailure(action, (ushort)answer.Status, answer.Body);
        if (why is null) await LoadAsync();
        return why;
    }

    public async Task<string?> ApproveAsync(string text)
    {
        if (Current is not { } c || repo.Project is not { } p) return null;
        var answer = await app.Core.PostAsync($"/api/projects/{p.Id}/prs/{c.summary.number}/review", new { @event = "approve", body = text.Trim() });
        if (answer.Ok) await LoadAsync();
        return answer.Ok ? null : ForgeModel.Failure(answer);
    }

    /// <summary>
    /// A finished turn opens the panel of the pull request of its branch, or the changes when it edited enough
    /// ("Open pull requests and changes panels proactively").
    /// </summary>
    private async Task OpenPanelsAsync(string run)
    {
        if (!app.Prefs.Bool("pref.pr.openPanelsProactively") || app.Shell.ThreadId is not { } id) return;
        var page = await app.Core.GetAsync($"/api/threads/{id}");
        if (id != app.Shell.ThreadId || page.Json is not { } json || !json.TryGetProperty("items", out var items)) return;
        var branch = app.Shell.Current?.Full.branch;
        var has = !string.IsNullOrEmpty(branch) && Panel.pullRequests.Exists(p => p.headRef == branch);
        if (Rust.ProactivePanel(has, Rust.RunChanges(items.GetRawText(), run)) is { } panel)
        {
            app.Shell.Panel = app.Shell.Panel.OpenTab(panel == ProactivePanel.PullRequest && Rust.IsAdvancedMode(app.Prefs.State) ? "pr" : "diff");
        }
    }
}
