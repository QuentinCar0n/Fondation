using System.Text.Json;
using Fondation.App.Core;
using uniffi.fondation_client_core;

namespace Fondation.App.Git;

/// <summary>Small answers of the host.</summary>
internal static class ForgeReads
{
    public static IReadOnlyList<ForgeLabel> Labels(JsonElement json) => json.ValueKind != JsonValueKind.Array ? [] :
        [.. json.EnumerateArray().Select(l => new ForgeLabel(l.GetProperty("name").GetString() ?? "", l.TryGetProperty("color", out var c) ? c.GetString() ?? "" : ""))];

    /// <summary>The logins the host offers for an issue or a review.</summary>
    public static async Task<IReadOnlyList<string>> PeopleAsync(ForgeModel forge, string project)
    {
        var answer = await forge.ReadAsync($"/api/activity/projects/{project}/assignees");
        return answer.Json is { ValueKind: JsonValueKind.Array } json ? [.. json.EnumerateArray().Select(p => p.GetProperty("login").GetString() ?? "")] : [];
    }
}

/// <summary>The tab Code: the files page by page, for the whole pull request or one of its commits, and its options.</summary>
internal sealed class PullCode(AppModel app, PullPage page)
{
    private const string Keys = "activity.pr.code.", ViewedKey = "activity.pr.viewed";

    /// <summary>The list shows a hundred files, then a hundred more.</summary>
    private const int FilesStep = 100;

    private readonly HashSet<string> collapsed = [];
    private PullDiff? diff;
    private int round;

    public bool Loaded => diff is not null;
    public bool Loading { get; private set; }
    public bool LoadingMore { get; private set; }

    /// <summary>Why the diff did not come.</summary>
    public string Error { get; private set; } = "";
    public string MoreError { get; private set; } = "";
    public PullDiff? Diff => diff;

    /// <summary>The commit whose changes show; null: all of them.</summary>
    public DeskTimelineRow? Commit { get; private set; }

    /// <summary>The file to bring on screen.</summary>
    public string? Selected { get; private set; }
    public event Action<string>? FileAsked;

    public int ShownFiles { get; private set; } = FilesStep;

    public bool Split { get => app.Prefs.Text(Keys + "layout") == "split"; set => Set("layout", value ? "split" : "stacked"); }
    public bool Wrap { get => app.Prefs.Bool(Keys + "wrap"); set => Set("wrap", value); }
    public bool HideWhitespace { get => app.Prefs.Bool(Keys + "hideWhitespace"); set => Set("hideWhitespace", value); }
    public bool HideTests { get => app.Prefs.Bool(Keys + "hideTests"); set => Set("hideTests", value); }
    public bool FileTree { get => app.Prefs.Bool(Keys + "fileTree"); set => Set("fileTree", value); }

    private void Set(string name, bool value) { app.Prefs.Set(Keys + name, value); page.Tell(); }
    private void Set(string name, string value) { app.Prefs.Set(Keys + name, value); page.Tell(); }

    public IReadOnlyList<DeskTimelineRow> Commits => page.Detail is { } d ? [.. Rust.DeskTimeline(d.pull.timeline, null, false).Where(e => e.look == DeskTimelineLook.Commit && e.sha is not null)] : [];

    public string ScopeTitle => Commit is { } c ? FirstLine(c.text) : Texts.Code_AllCommits;

    public static string FirstLine(string text) => text.Split('\n')[0];

    public void Choose(DeskTimelineRow? commit)
    {
        if (Commit?.sha == commit?.sha) return;
        Commit = commit;
        diff = null;
        _ = LoadAsync(true);
    }

    /// <summary>"View commit" of the timeline.</summary>
    public void ShowCommit(DeskTimelineRow commit)
    {
        Commit = commit;
        diff = null;
        page.Show("code");
    }

    /// <summary>Opens the tab on this file.</summary>
    public void ShowFile(string path)
    {
        Selected = path;
        collapsed.Remove(path);
        page.Show("code");
        FileAsked?.Invoke(path);
    }

    /// <summary>The first page, or the commit. Not again when it is there, unless <paramref name="again"/>.</summary>
    public async Task LoadAsync(bool again)
    {
        if (!again && (Loading || Loaded)) return;
        var (mine, sha) = (++round, Commit?.sha);
        Loading = true;
        page.Tell();
        var plan = sha is null ? Rust.PullDiffPagePlan(page.Project, page.Number, null) : Rust.CommitDiffPlan(page.Project, sha);
        var answer = await app.Core.RunAsync(plan);
        // A quick change of the commit: only the last answer counts.
        if (mine != round) return;
        Loading = false;
        if (!answer.Ok) Error = ForgeModel.Failure(answer);
        else
        {
            var next = new PullDiff();
            try
            {
                await Task.Run(() => next.Add(answer.Body, true));
                if (mine != round) return;
                (diff, Error, MoreError) = (next, "", "");
            }
            catch (LogicException e) { Error = e.Message; }
        }
        page.Tell();
    }

    public bool HasMorePages => Commit is null && diff?.NextPage() is not null;

    public async Task MoreAsync()
    {
        if (LoadingMore || diff is not { } d || d.NextPage() is not { } next) return;
        LoadingMore = true;
        page.Tell();
        var answer = await app.Core.RunAsync(Rust.PullDiffPagePlan(page.Project, page.Number, next));
        LoadingMore = false;
        if (!answer.Ok) MoreError = ForgeModel.Failure(answer);
        else
        {
            try
            {
                await Task.Run(() => d.Add(answer.Body, false));
                MoreError = "";
            }
            catch (LogicException e) { MoreError = e.Message; }
        }
        page.Tell();
    }

    public void ShowMoreFiles()
    {
        ShownFiles += FilesStep;
        page.Tell();
    }

    // Files

    /// <summary>The files of the pull request as the host counts them, or those of the commit.</summary>
    public IReadOnlyList<ForgeFileStat> AllFiles => Commit is null && page.Detail is { pull.files: { Count: > 0 } files }
        ? files : [.. diff?.Files().Select(f => new ForgeFileStat(f.path, f.added, f.removed)) ?? []];

    public IReadOnlyList<ForgeFileStat> Files => HideTests ? [.. AllFiles.Where(f => !Rust.PullIsTestFile(f.path))] : AllFiles;

    public int HiddenTests => AllFiles.Count - Files.Count;

    /// <summary>The files of the diff that show.</summary>
    public IReadOnlyList<PullDiffFile> Shown => diff is null ? [] : HideTests ? [.. diff.Files().Where(f => !Rust.PullIsTestFile(f.path))] : diff.Files();

    public bool Withheld => Commit is null && page.Detail is { } d && Rust.WithheldFiles([.. Shown], d.pull.files);

    public bool IsCollapsed(string path) => collapsed.Contains(path);

    public void Collapse(string path, bool on)
    {
        if (on) collapsed.Add(path); else collapsed.Remove(path);
    }

    public void CollapseAll(bool on)
    {
        collapsed.Clear();
        if (on) collapsed.UnionWith(diff?.Files().Select(f => f.path) ?? []);
        page.Tell();
    }

    // Viewed

    private string PullKey => $"{page.Project}#{page.Number}";

    public IReadOnlyDictionary<string, ViewedFile> Viewed(IReadOnlyList<ForgeFileStat> files) =>
        Rust.ViewedFiles(app.Prefs.Text(ViewedKey), PullKey, [.. files]).DistinctBy(f => f.path).ToDictionary(f => f.path);

    public int ViewedCount => Viewed(AllFiles).Values.Count(f => f.viewed && !f.changed);

    public void Tick(ForgeFileStat file, bool on)
    {
        app.Prefs.Set(ViewedKey, Rust.TickViewedFile(app.Prefs.Text(ViewedKey), PullKey, file, on));
        page.Tell();
    }

    public IReadOnlyList<PlacedThread> Placed => diff?.PlaceThreads([.. page.Threads]) ?? [];

    /// <summary>"Add to agent" on a line or a block.</summary>
    public void Quote(string place, string code)
    {
        page.Forge.AddToChat(Rust.QuotePullCode(page.Number, place, code));
        page.Say(new(Texts.Pull_AddedToChat, false));
    }
}

/// <summary>The tour of a pull request, written by an agent: read, asked for, followed while it is written.</summary>
internal sealed class PullGuide(AppModel app, ForgeModel forge, string project, ulong number)
{
    private readonly ReviewGuideSession session = new(project, number);
    private readonly HashSet<int> seen = [];
    private CancellationTokenSource? polling;

    public ReviewGuideState State { get; private set; } = new ReviewGuideSession(project, number).State();

    /// <summary>The stop on screen, from 0.</summary>
    public int Stop { get; private set; }

    public event Action? Changed;

    public IReadOnlyList<ReviewGuideStop> Stops => State.guide?.stops ?? [];

    /// <summary>Why the last guide was not written, or "".</summary>
    public string Failure => State.running ? "" : State.startError ?? State.failure ?? "";

    /// <summary>The stop on screen counts as read.</summary>
    public bool IsSeen(int stop) => stop == Stop || seen.Contains(stop);
    public int SeenCount => Enumerable.Range(0, Stops.Count).Count(IsSeen);

    public void Go(int stop)
    {
        if (Stops.Count == 0) return;
        seen.Add(Stop);
        Stop = Math.Clamp(stop, 0, Stops.Count - 1);
        seen.Add(Stop);
        Changed?.Invoke();
    }

    public async Task OpenAsync()
    {
        await forge.PushGuideSettingsAsync();
        await ReadAsync();
    }

    public void Close()
    {
        polling?.Cancel();
        polling = null;
    }

    public async Task ReadAsync()
    {
        var answer = await app.Core.RunAsync(session.ReadPlan());
        session.Loaded((ushort)answer.Status, answer.Status == 0 ? ForgeModel.Failure(answer) : answer.Body);
        Take();
    }

    public async Task WriteAsync()
    {
        if (session.Start() is not { } plan) return;
        Take();
        var answer = await app.Core.RunAsync(plan);
        session.Started((ushort)answer.Status, answer.Body);
        Take();
    }

    private void Take()
    {
        State = session.State();
        Stop = Math.Clamp(Stop, 0, Math.Max(0, Stops.Count - 1));
        Changed?.Invoke();
        polling?.Cancel();
        polling = null;
        if (State.refreshAfterMs is { } wait) _ = PollAsync(TimeSpan.FromMilliseconds(wait), (polling = new()).Token);
    }

    private async Task PollAsync(TimeSpan wait, CancellationToken stop)
    {
        try { await Task.Delay(wait, stop); }
        catch (OperationCanceledException) { return; }
        await ReadAsync();
    }
}
