using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>The goal of a thread, as its daemon says it.</summary>
public sealed record ThreadGoal(string Title, string Objective, bool CanResume, bool CanClear);

/// <summary>Whether a fork can go back to its source, and with which run.</summary>
public sealed record MergeBack(bool Available, string? Target, string? Title, string RunId);

/// <summary>The folder a thread works in.</summary>
public sealed record ThreadFolder(string Path, bool Exists, bool ChangesProject);

/// <summary>One folder of the machine, for "Change project folder".</summary>
public sealed record FolderListing(string Path, string? Parent, bool Exists, IReadOnlyList<(string Name, string Path)> Entries);

/// <summary>
/// What stands around a conversation and is asked of the daemon apart from it: the goal, the merge back of a
/// fork, the folder that is missing, the machine the thread came from, the setup of its worktree
/// (ThreadGoalMergeWorkspace.swift, TimelineThreadHeader.swift). Lives on the UI thread.
/// </summary>
public sealed class ThreadHeadModel
{
    private static readonly TimeSpan GoalPace = TimeSpan.FromSeconds(4);
    private readonly AppModel app;
    private string? thread, seen;
    private string? place;
    private bool goalBusy, polling;

    internal ThreadHeadModel(AppModel app)
    {
        this.app = app;
        app.Facts.Changed += Look;
        app.Shell.ThreadChanged += (_, _) => Look();
    }

    public event Action? Changed;

    public ThreadGoal? Goal { get; private set; }
    public MergeBack? Merge { get; private set; }
    public bool Merging { get; private set; }
    public ThreadFolder? Folder { get; private set; }
    public bool CheckingFolder { get; private set; }

    /// <summary>The label of the machine the thread was moved from ("" when it has none) and the last item that came with it.</summary>
    public (string From, ulong After)? Arrival { get; private set; }

    internal WorktreeSetup? Setup { get; private set; }

    /// <summary>The parent of a fork or a sub-agent, by its title.</summary>
    public string? ParentTitle => app.Facts.Thread(app.Facts.Thread(thread)?.parentThreadId)?.title ?? Merge?.Title;

    private void Look()
    {
        var id = app.Shell.ThreadId;
        var f = app.Facts.Thread(id);
        if (id != thread)
        {
            (thread, seen, place) = (id, null, null);
            (Goal, Merge, Folder, Arrival, Setup) = (null, null, null, null, null);
            Changed?.Invoke();
            if (id is not null) _ = ArrivalAsync(id);
        }
        if (id is null || f is null || app.Core.Connection != CoreConnection.Online) return;
        var working = ThreadStatuses.IsWorking(f.status);
        var now = $"{working} {f.lastSeq}";
        if (now != seen)
        {
            seen = now;
            if (f.linkOrigin == "fork") _ = MergeInfoAsync(id);
            if (f.worktreePath is not null || working) _ = SetupAsync(id);
        }
        var where = $"{f.projectId} {f.worktreePath}";
        if (where != place)
        {
            place = where;
            _ = CheckFolderAsync();
        }
        if (!polling) _ = GoalsAsync();
    }

    /// <summary>The goal, now and every 4 seconds while a thread is open.</summary>
    private async Task GoalsAsync()
    {
        polling = true;
        try
        {
            while (thread is { } id && app.Core.Connection == CoreConnection.Online)
            {
                var answer = await app.Core.GetAsync($"/api/threads/{id}/goal");
                if (id == thread && !goalBusy && answer.Json is { } json) TakeGoal(json);
                if (ThreadPageViewModel.Inline) return;
                await Task.Delay(GoalPace);
            }
        }
        finally { polling = false; }
    }

    private void TakeGoal(JsonElement json)
    {
        var goal = json.TryGetProperty("goal", out var g) && g.ValueKind == JsonValueKind.Object && Text(json, "title") is { } title
            ? new ThreadGoal(Text(json, "usage") is { } usage ? $"{title} · {usage}" : title, Text(g, "objective") ?? "", Flag(json, "can_resume"), Flag(json, "can_clear"))
            : null;
        if (goal == Goal) return;
        Goal = goal;
        Changed?.Invoke();
    }

    public async Task GoalAsync(bool resume)
    {
        if (goalBusy || thread is not { } id) return;
        goalBusy = true;
        var answer = await app.Core.PostAsync($"/api/threads/{id}/goal", new { command = resume ? "resume" : "clear" });
        goalBusy = false;
        if (answer.Json is { } json)
        {
            if (id == thread) TakeGoal(json);
            await app.Core.RefreshAsync();
        }
        else app.Toasts.Show(ToastKind.Error, resume ? Texts.Goal_ResumeFailed : Texts.Goal_ClearFailed, answer.Failure);
    }

    private async Task MergeInfoAsync(string id)
    {
        if ((await app.Core.GetAsync($"/api/threads/{id}/merge-back")).Json is not { } json || id != thread) return;
        Merge = new MergeBack(Flag(json, "available"), Text(json, "target_thread_id"), Text(json, "target_title"), Text(json, "run_id") ?? "");
        Changed?.Invoke();
    }

    public async Task MergeAsync()
    {
        if (Merging || thread is not { } id || Merge is not { Available: true, Target: { } target } info) return;
        Merging = true;
        Changed?.Invoke();
        var answer = await app.Core.PostAsync($"/api/threads/{id}/merge-back", new { run_id = info.RunId });
        Merging = false;
        Changed?.Invoke();
        if (!answer.Ok)
        {
            app.Toasts.Show(ToastKind.Error, Texts.Merge_Failed, answer.Failure);
            return;
        }
        await app.Core.RefreshAsync();
        await MergeInfoAsync(id);
        app.Shell.Open(target);
    }

    public async Task CheckFolderAsync()
    {
        if (CheckingFolder || thread is not { } id) return;
        CheckingFolder = true;
        Changed?.Invoke();
        var answer = (await app.Core.GetAsync($"/api/threads/{id}/workspace")).Json;
        CheckingFolder = false;
        if (id == thread && answer is { } json && Text(json, "path") is { } path) Folder = new ThreadFolder(path, Flag(json, "exists"), Flag(json, "change_project"));
        Changed?.Invoke();
    }

    public async Task<FolderListing?> BrowseAsync(string path)
    {
        if ((await app.Core.GetAsync("/api/sources/browse?path=" + Uri.EscapeDataString(path))).Json is not { } json) return null;
        var entries = json.TryGetProperty("entries", out var list) && list.ValueKind == JsonValueKind.Array
            ? list.EnumerateArray().Select(e => (Text(e, "name") ?? "", Text(e, "path") ?? "")).ToList()
            : [];
        return new FolderListing(Text(json, "path") ?? path, Text(json, "parent"), !json.TryGetProperty("exists", out var there) || there.GetBoolean(), entries);
    }

    /// <summary>"" when the thread has its new folder, else what went wrong.</summary>
    public async Task<string> UseFolderAsync(string path)
    {
        if (thread is not { } id) return "";
        var answer = await app.Core.PostAsync($"/api/threads/{id}/workspace-folder", new { mode = Folder?.ChangesProject == true ? "project-directory" : "directory", path = path.Trim() });
        if (!answer.Ok) return answer.Failure is { Length: > 0 } why ? why : Texts.Folder_Failed;
        await app.Core.RefreshAsync();
        await CheckFolderAsync();
        return "";
    }

    public async Task WithoutProjectAsync()
    {
        if (thread is not { } id) return;
        var made = await app.Core.PostAsync("/api/shell/no-project");
        var moved = made.Ok ? await app.Core.PostAsync($"/api/shell/threads/{id}/move", new { project_id = ProjectInfo.NoProjectId }) : made;
        if (!moved.Ok) app.Toasts.Show(ToastKind.Error, Texts.Folder_Failed, moved.Failure);
        await app.Core.RefreshAsync();
        await CheckFolderAsync();
    }

    private async Task ArrivalAsync(string id)
    {
        if ((await app.Core.GetAsync($"/api/threads/{id}/handoff")).Json is not { } json || id != thread) return;
        if (!json.TryGetProperty("arrival", out var a) || a.ValueKind != JsonValueKind.Object || !a.TryGetProperty("after_ordinal", out var after) || !after.TryGetUInt64(out var ordinal)) return;
        Arrival = (Text(a, "from_label") ?? "", ordinal);
        Changed?.Invoke();
    }

    private async Task SetupAsync(string id)
    {
        var answer = await app.Core.GetAsync($"/api/threads/{id}/worktree-setup");
        if (id != thread) return;
        app.Shell.Thread.SetWorktreeSetup(answer.Ok && answer.Body is { Length: > 4 } body ? body : null);
        var setup = app.Shell.Thread.Model.WorktreeSetup(null);
        if (Equals(setup, Setup)) return;
        Setup = setup;
        Changed?.Invoke();
    }

    /// <summary>"Work locally": the thread leaves its worktree.</summary>
    public async Task WorkLocallyAsync()
    {
        if (thread is not { } id) return;
        var answer = await app.Core.PostAsync($"/api/threads/{id}/work-locally");
        if (!answer.Ok) app.Toasts.Show(ToastKind.Error, Texts.Thread_PinFailed, answer.Failure);
        await SetupAsync(id);
    }

    private static string? Text(JsonElement of, string field) =>
        of.TryGetProperty(field, out var v) && v.ValueKind == JsonValueKind.String && v.GetString() is { Length: > 0 } s ? s : null;

    private static bool Flag(JsonElement of, string field) => of.TryGetProperty(field, out var v) && v.ValueKind == JsonValueKind.True;
}
