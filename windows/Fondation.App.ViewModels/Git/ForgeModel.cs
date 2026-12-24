using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Git;

/// <summary>What was said after an action: green, or red.</summary>
public sealed record ForgeBanner(string Text, bool IsError);

/// <summary>A question before a write on the host; the answer of the field goes to <see cref="Run"/>.</summary>
/// <param name="Placeholder">Not empty: the question has a field.</param>
public sealed record ForgeAsk(string Title, string Message, string Confirm, Func<string, Task> Run, bool Destructive = false, string Placeholder = "");

/// <summary>
/// The pull requests and the issues of the host, through the daemon: lists kept on this PC, details read ahead,
/// actions, links to threads. Lives on the UI thread.
/// </summary>
public sealed class ForgeModel(AppModel app)
{
    /// <summary>A detail read under the pointer is used once, and not after this.</summary>
    private static readonly TimeSpan Fresh = TimeSpan.FromSeconds(45);

    /// <summary>A list of last week is not drawn.</summary>
    private static readonly TimeSpan ListAge = TimeSpan.FromDays(7);

    private const string PullLinks = "fondation.linkedPRs.", IssueLinks = "fondation.linkedIssues.";
    private readonly Dictionary<string, (DateTime At, Task<CoreAnswer> Answer)> ahead = [];
    private readonly Dictionary<string, (string Json, int Limit)> session = [];

    /// <summary>The links of a thread changed.</summary>
    public event Action? LinksChanged;

    /// <summary>Where the lists are kept.</summary>
    public string CacheFolder { get; init; } = Path.Combine(Settings.AppPaths.Root, "activity-lists");

    /// <summary>What the host said, else its status.</summary>
    public static string Failure(CoreAnswer answer) =>
        answer.Status == 0 ? Texts.Move_NoAnswer : answer.Body.Trim() is { Length: > 0 } text ? text : $"HTTP {answer.Status}";

    // Lists

    internal async Task<CoreAnswer> ListAsync(ActivityListKind kind, string state, int limit)
    {
        var answer = await app.Core.RunAsync(Rust.ActivityListPlan(kind, state, (uint)limit));
        if (answer.Ok)
        {
            Remember(kind, state, limit, answer.Body);
            if (Rust.KeepsActivityList(answer.Body)) Save(CacheFile(kind, state, limit), answer.Body);
        }
        return answer;
    }

    /// <summary>The longest list scrolled in this session, when it is longer than the first page.</summary>
    internal (string Json, int Limit)? Recall(ActivityListKind kind, string state, int beyond) =>
        session.TryGetValue(Key(kind, state), out var kept) && kept.Limit > beyond ? kept : null;

    /// <summary>The last list read, from the disk: the first drawing does not wait for the network.</summary>
    internal async Task<(string Json, DateTime SavedAt)?> CachedAsync(ActivityListKind kind, string state, int limit)
    {
        var file = CacheFile(kind, state, limit);
        return await Task.Run<(string, DateTime)?>(() =>
        {
            try
            {
                var at = File.GetLastWriteTimeUtc(file);
                return File.Exists(file) && DateTime.UtcNow - at < ListAge ? (File.ReadAllText(file), at) : null;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
        });
    }

    private void Remember(ActivityListKind kind, string state, int limit, string json)
    {
        var key = Key(kind, state);
        if (!session.TryGetValue(key, out var kept) || limit >= kept.Limit) session[key] = (json, limit);
    }

    private string Key(ActivityListKind kind, string state) => $"{app.Core.BaseUrl}|{kind}|{state}";

    private string CacheFile(ActivityListKind kind, string state, int limit) =>
        Path.Combine(CacheFolder, string.Concat($"{app.Core.BaseUrl}_{kind}_{state}_{limit}".Select(c => char.IsAsciiLetterOrDigit(c) ? c : '_')) + ".json");

    private void Save(string file, string json) => _ = Task.Run(() =>
    {
        try
        {
            Directory.CreateDirectory(CacheFolder);
            File.WriteAllText(file, json);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { app.Log($"list not kept: {e.GetType().Name}"); }
    });

    // Details

    /// <summary>Reads a detail while the pointer rests on its row.</summary>
    public void Prefetch(string project, ulong number, bool issue)
    {
        var path = DetailPath(project, number, issue);
        if (ahead.TryGetValue(path, out var kept) && DateTime.UtcNow - kept.At < Fresh) return;
        ahead[path] = (DateTime.UtcNow, ReadAsync(path));
    }

    /// <summary>The detail read ahead when there is one, else a new read.</summary>
    public async Task<CoreAnswer> DetailAsync(string project, ulong number, bool issue)
    {
        var path = DetailPath(project, number, issue);
        if (ahead.Remove(path, out var kept) && DateTime.UtcNow - kept.At < Fresh && await kept.Answer is { Ok: true } answer) return answer;
        return await ReadAsync(path);
    }

    private static string DetailPath(string project, ulong number, bool issue) => $"/api/activity/projects/{project}/{(issue ? "issues" : "prs")}/{number}";

    /// <summary>The host may take its time: 90 seconds.</summary>
    public async Task<CoreAnswer> ReadAsync(string path)
    {
        return await app.Core.RequestAsync("GET", path, null, TimeSpan.FromSeconds(90));
    }

    /// <summary>A write on the host, once the user said yes. Null when it worked.</summary>
    internal async Task<string?> ActAsync(string project, ulong number, ForgeAction action)
    {
        ahead.Clear();
        var answer = await app.Core.RunAsync(Rust.ForgeActionPlan(project, number, action, true, false));
        return answer.Ok ? null : Failure(answer);
    }

    internal async Task<string?> CallAsync(CallPlan plan, string fallback)
    {
        var answer = await app.Core.RunAsync(plan);
        return answer.Ok ? null : answer.Body.Trim() is { Length: > 0 } text ? text : fallback;
    }

    // Links between a thread and a pull request or an issue: on this PC only

    public IReadOnlyList<ulong> LinkedPulls(string? thread) => Numbers(PullLinks, thread);
    public IReadOnlyList<ulong> LinkedIssues(string? thread) => Numbers(IssueLinks, thread);
    public void LinkPull(string thread, ulong number, bool on) => Link(PullLinks, thread, number, on);
    public void LinkIssue(string thread, ulong number, bool on) => Link(IssueLinks, thread, number, on);

    public IReadOnlyList<ulong> Numbers(string prefix, string? id)
    {
        if (id is null) return [];
        try { return JsonSerializer.Deserialize<ulong[]>(app.Prefs.Text(prefix + id) is { Length: > 0 } json ? json : "[]") ?? []; }
        catch (JsonException) { return []; }
    }

    public void Link(string prefix, string id, ulong number, bool on)
    {
        var next = Numbers(prefix, id).Where(n => n != number);
        app.Prefs.Set(prefix + id, JsonSerializer.Serialize(on ? next.Append(number) : next));
        LinksChanged?.Invoke();
    }

    /// <summary>The live threads of a project, to link one.</summary>
    internal IReadOnlyList<ThreadView> ThreadsOf(string project) => [.. app.Facts.Threads.Where(t => t.projectId == project && t.archivedAtMs is null && !t.isSideChat)];

    // Threads that start from a page

    /// <summary>Makes a thread of the project and sends it a first message. Null when it worked.</summary>
    public async Task<string?> StartThreadAsync(string project, string title, string message, string? worktreeFrom = null)
    {
        var made = await app.Core.CreateThreadAsync(new NewThread(project, title, null, null, null, null, worktreeFrom is not null, worktreeFrom, false, null, null, null));
        if (made is null) return Texts.Move_NoAnswer;
        if (made.failure is { } why) return why;
        await app.Core.RefreshAsync();
        if (message.Length > 0)
        {
            var answer = await app.Core.DispatchAsync(ThreadActions.Turn(made.threadId, message));
            if (!answer.Ok) return Rust.ActionFailureText((ushort)answer.Status, answer.Body).OnPc();
        }
        LastThread = made.threadId;
        return null;
    }

    /// <summary>The thread <see cref="StartThreadAsync"/> made last.</summary>
    public string? LastThread { get; private set; }

    /// <summary>A new chat of the project with this text in its field; nothing is sent.</summary>
    public void Draft(string project, string text)
    {
        app.Shell.StartDraft(project);
        AddToChat(text);
    }

    /// <summary>Adds a quote to the message being written.</summary>
    public void AddToChat(string text) => app.Conversation.Composer?.Append(text);

    /// <summary>The merge method of the pages: the setting, or the one picked last.</summary>
    public string MergeMethod
    {
        get => Rust.MergeMethod(app.Prefs.Text("pref.sc.mergeMethod"), app.Prefs.Text("activity.pr.mergeMethod"));
        set => app.Prefs.Set("activity.pr.mergeMethod", value);
    }

    /// <summary>The settings of the review guides, for the daemon that writes them.</summary>
    public Task PushGuideSettingsAsync()
    {
        string? Model(string on, string key) => app.Prefs.Bool(on) && app.Prefs.Text(key) is { Length: > 0 } model ? model : null;
        return app.Core.RunAsync(Rust.ReviewGuideSettingsPlan(new ReviewGuideSettings(GuidesOn, Model("pref.sc.reviewModelOn", "pref.sc.reviewModel"),
            Model("pref.sc.writerModelOn", "pref.sc.writerModel"), app.Prefs.Text("pref.sc.reviewInstructions"))));
    }

    public bool GuidesOn => app.Prefs.Bool("pref.sc.reviewGuides");
}
