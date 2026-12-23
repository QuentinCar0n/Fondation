using System.Text.Json;
using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Chats;

/// <summary>A question over the window; <paramref name="Destructive"/>: the button that says yes is red.</summary>
public sealed record ChatQuestion(string Title, string Message, string Confirm, bool Destructive = false);

/// <summary>What was just done to some threads, for ten seconds: "Archived 2, Ctrl+Z to undo".</summary>
public sealed record ChatUndo(string Action, int Count, Func<Task> Run)
{
    public string Summary => (Count == 1 ? Texts.Undo_One : Texts.Undo_Several.Replace("{count}", Count.ToString())).Fill(("action", Action));
    public string Noun => Count == 1 ? Texts.Undo_OneThread : Texts.Undo_Threads.Fill(("count", Count));
    public string Spoken => Texts.Undo_Spoken.Fill(("action", Action), ("threads", Noun));
    public string Undone => Action switch
    {
        _ when Action == Texts.Undo_Settled => Texts.Undo_UndidSettle.Fill(("threads", Noun)),
        _ when Action == Texts.Undo_Snoozed => Texts.Undo_UndidSnooze.Fill(("threads", Noun)),
        _ when Action == Texts.Undo_Unpinned => Texts.Undo_UndidUnpin.Fill(("threads", Noun)),
        _ => Texts.Undo_UndidArchive.Fill(("threads", Noun)),
    };
}

/// <summary>Another machine this one is linked to (<c>/api/peers</c>).</summary>
/// <param name="Status"><c>connected</c>, <c>paired</c> or <c>offline</c>.</param>
public sealed record LinkedMachine(string Id, string Name, string Status);

/// <summary>
/// What the user does with the threads of the sidebar, alone or several, and the lists the shell does not carry:
/// settled, archived, bots, messages found. The Mac says nothing when most of these fail; here a toast does.
/// Lives on the UI thread.
/// </summary>
public sealed partial class ChatsViewModel : ObservableObject
{
    public static readonly TimeSpan UndoFor = TimeSpan.FromSeconds(10);
    private readonly AppModel app;
    private readonly TimeProvider time;
    private readonly SynchronizationContext? home = SynchronizationContext.Current;
    private CancellationTokenSource? undoTimer;
    private CancellationTokenSource? searching;
    private HashSet<string> lastIds = [];
    private string? excluded;

    public ChatsViewModel(AppModel app, ProviderBook providers, Action<Action> post, TimeProvider? time = null)
    {
        this.app = app;
        this.time = time ?? TimeProvider.System;
        Providers = providers;
        List = app.Shell.Sidebar;
        List.ProviderLabel = providers.Label;
        List.SettledOpened = open => { if (open) _ = LoadSettledAsync(); };
        List.LoadMoreSettled = () => _ = MoreSettledAsync();
        List.ArchiveSettled = () => _ = ArchiveSettledAsync();
        List.ShowArchived = () => app.OpenSettings("archive");
        List.AddProject = () => app.Shell.Overlays.Show(OverlayIds.AddProject);
        providers.Changed += List.Refresh;
        app.Prefs.Changed += key => { if (SidebarViewModel.Follows(key)) post(List.Refresh); };
        app.Shell.ThreadChanged += (_, id) => { if (id is not null) app.Core.MarkVisited(id); };
        List.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(SidebarViewModel.Search)) _ = SearchAsync(); };
        app.Core.Event += e =>
        {
            if (e is CoreEvent.ConnectionChanged { State: CoreConnection.Online }) post(() => _ = LoadAsync());
            if (e is CoreEvent.ShellChanged) post(() => _ = FollowAsync());
        };
    }

    public SidebarViewModel List { get; }
    public ProviderBook Providers { get; }

    /// <summary>Asks before an action; the view shows the dialog.</summary>
    public Func<ChatQuestion, Task<bool>> Ask { get; set; } = _ => Task.FromResult(true);

    /// <summary>Says a sentence to a screen reader.</summary>
    public Action<string> Announce { get; set; } = _ => { };

    [ObservableProperty] public partial ChatUndo? Undo { get; private set; }

    public IReadOnlyList<LinkedMachine> Machines { get; private set; } = [];

    private static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    // Lists

    public async Task LoadAsync()
    {
        await Task.WhenAll(LoadSettledAsync(), LoadArchivedAsync(), LoadBotsAsync(), LoadMachinesAsync());
        List.Refresh();
    }

    public async Task LoadSettledAsync()
    {
        var answer = await app.Core.GetAsync("/api/shell/archived");
        if (!answer.Ok) return;
        List.Settled = Rust.ThreadList(answer.Body);
        List.Refresh();
    }

    private async Task LoadArchivedAsync()
    {
        var answer = await app.Core.GetAsync("/api/threads/archived");
        if (answer.Json is not { ValueKind: JsonValueKind.Object } o || !o.TryGetProperty("thread_ids", out var ids)) return;
        List.Archived = [.. ids.EnumerateArray().Select(i => i.GetString() ?? "")];
        List.Refresh();
    }

    private async Task LoadBotsAsync()
    {
        if ((await app.Core.GetAsync("/api/bots")).Json is not { } json) return;
        var bots = json.ValueKind == JsonValueKind.Object && json.TryGetProperty("bots", out var inside) ? inside : json;
        if (bots.ValueKind != JsonValueKind.Array) return;
        List.BotHomes = [.. bots.EnumerateArray().Select(b => b.ValueKind == JsonValueKind.Object && b.TryGetProperty("homeThreadId", out var h) ? h.GetString() ?? "" : "").Where(h => h.Length > 0)];
    }

    public async Task LoadMachinesAsync()
    {
        if ((await app.Core.GetAsync("/api/peers")).Json is not { ValueKind: JsonValueKind.Array } json) return;
        string Text(JsonElement e, string name) => e.TryGetProperty(name, out var v) ? v.GetString() ?? "" : "";
        Machines = [.. json.EnumerateArray().Select(p => new LinkedMachine(Text(p, "environment_id"), Text(p, "name"), Text(p, "status")))];
        List.SeveralMachines = Machines.Any(m => m.Status == "connected");
    }

    /// <summary>A thread that left the list was settled, archived or deleted: the lists of the foot are read again.</summary>
    private async Task FollowAsync()
    {
        var ids = (app.Core.Shell?.Threads ?? []).Select(t => t.Id).ToHashSet();
        var gone = lastIds.Any(id => !ids.Contains(id));
        var back = lastIds.Count > 0 && ids.Any(id => !lastIds.Contains(id));
        lastIds = ids;
        if (!gone && !back) return;
        await Task.WhenAll(LoadSettledAsync(), LoadArchivedAsync());
        List.Refresh();
    }

    private async Task MoreSettledAsync()
    {
        if (List.MoreSettled == SettledMore.Loading) return;
        List.MoreSettled = SettledMore.Loading;
        List.Refresh();
        var answer = await app.Core.GetAsync("/api/shell/archived");
        List.MoreSettled = answer.Ok ? SettledMore.Ready : SettledMore.Failed;
        if (answer.Ok)
        {
            List.Settled = Rust.ThreadList(answer.Body);
            List.SettledLimit += SidebarViewModel.SettledPage;
        }
        List.Refresh();
    }

    private async Task SearchAsync()
    {
        searching?.Cancel();
        var mine = searching = new CancellationTokenSource();
        var query = List.Search;
        if (query.Length == 0) return;
        var answer = await app.Core.GetAsync("/api/search?q=" + Uri.EscapeDataString(query), mine.Token);
        if (mine.IsCancellationRequested || !answer.Ok) return;
        List.Hits = Rust.MessageHits(answer.Body);
        List.Refresh();
    }

    // Threads

    private ThreadView? T(string id) => List.Thread(id);

    public bool IsBotHome(string id) => List.BotHomes.Contains(id) || (T(id)?.linkOrigin?.StartsWith("bot", StringComparison.Ordinal) == true && ProjectInfo.IsBotProject(T(id)?.projectId));

    internal static object Update(string id, string? title = null, bool? pinned = null, string? group = null) => new
    {
        type = "update_thread", thread_id = id, title, provider_instance_id = (string?)null, model_id = (string?)null,
        runtime_mode = (string?)null, interaction_mode = (string?)null, pinned, group_name = group,
    };

    /// <summary>One command for each thread; how many were refused.</summary>
    private async Task<int> ForEach(IEnumerable<string> ids, Func<string, object> command)
    {
        var failed = 0;
        foreach (var id in ids) if (!(await app.Core.DispatchAsync(command(id))).Ok) failed++;
        await app.Core.RefreshAsync();
        return failed;
    }

    private async Task<bool> Do(string failure, object command)
    {
        var answer = await app.Core.DispatchAsync(command);
        if (!answer.Ok) app.Toasts.Show(ToastKind.Error, failure, Rust.ActionFailureText((ushort)answer.Status, answer.Body));
        return answer.Ok;
    }

    private void Failed(string title, string? detail = null) => app.Toasts.Show(ToastKind.Error, title, detail ?? Texts.Chats_ErrorOccurred);

    public async Task PinAsync(IReadOnlyList<string> ids, bool pinned)
    {
        if (!pinned && app.Prefs.Bool("pref.confirmUnpin"))
        {
            var title = ids.Count == 1 ? T(ids[0])?.title is { Length: > 0 } t ? $"\"{t}\"" : Texts.Unpin_ThisThread : "";
            if (!await Ask(ids.Count == 1
                ? new(Texts.Unpin_One.Fill(("title", title)), Texts.Unpin_OneDetail, Texts.Unpin_Confirm)
                : new(Texts.Unpin_Several.Fill(("count", ids.Count)), Texts.Unpin_SeveralDetail, Texts.Unpin_Confirm))) return;
        }
        if (await ForEach(ids, id => Update(id, pinned: pinned)) > 0) Failed(pinned ? Texts.Pin_Failed : Texts.Unpin_Failed);
        if (!pinned) Offer(Texts.Undo_Unpinned, ids.Count, async () => { if (await ForEach(ids, id => Update(id, pinned: true)) > 0) Failed(Texts.Pin_Failed); });
    }

    public async Task SettleAsync(IReadOnlyList<string> asked)
    {
        foreach (var bot in asked.Where(IsBotHome))
        {
            var refused = await app.Core.DispatchAsync(new { type = "settle_thread", thread_id = bot, settled = true });
            if (!refused.Ok) Failed(Texts.Settle_Failed, refused.Failure);
        }
        List<string> ids = [.. asked.Where(id => !IsBotHome(id))];
        if (ids.Count == 0) return;
        var threads = ids.Select(T).OfType<ThreadView>().ToList();
        List.Unselect(ids);
        List<string> done = [];
        foreach (var id in ids) if (await Do(Texts.Settle_Failed, new { type = "settle_thread", thread_id = id, settled = true })) done.Add(id);
        await app.Core.RefreshAsync();
        if (done.Count == 0) return;
        CloseOpenThread(uniffi.fondation_client_core.ThreadAction.Settle, done);
        await LoadSettledAsync();
        Offer(Texts.Undo_Settled, done.Count, () => UnsettleAsync(done));
        foreach (var t in threads.Where(t => done.Contains(t.id))) await RunOnSettleAsync(t);
    }

    public async Task UnsettleAsync(IReadOnlyList<string> ids)
    {
        if (await ForEach(ids, id => new { type = "settle_thread", thread_id = id, settled = false }) > 0) Failed(Texts.Unsettle_Failed);
        await LoadSettledAsync();
    }

    /// <summary>The actions of the project with "run on settle", in a terminal of the worktree of the thread.</summary>
    private async Task RunOnSettleAsync(ThreadView t)
    {
        if (t.worktreePath is not { Length: > 0 } path || await app.Core.GetKvAsync("project-actions." + t.projectId) is not { } json) return;
        List<string> commands = [];
        try
        {
            using var actions = JsonDocument.Parse(json);
            foreach (var a in actions.RootElement.EnumerateArray())
            {
                if (a.TryGetProperty("runOnSettle", out var on) && on.ValueKind == JsonValueKind.True && a.TryGetProperty("command", out var c) && c.GetString() is { Length: > 0 } command) commands.Add(command);
            }
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException) { return; }
        if (commands.Count == 0) return;
        var terminal = "settle_" + t.id[..Math.Min(12, t.id.Length)];
        if (!(await app.Core.PostAsync("/api/terminals", new { terminal_id = terminal, cwd = path, cols = 92, rows = 26 })).Ok) return;
        foreach (var c in commands) await app.Core.PostAsync($"/api/terminals/{terminal}/write", new { input = c + "\r" });
    }

    public async Task SnoozeAsync(IReadOnlyList<string> ids, long untilMs)
    {
        List.Unselect(ids);
        var failed = await ForEach(ids, id => new { type = "snooze_thread", thread_id = id, snoozed_until_ms = untilMs });
        if (failed > 0) Failed(Rust.SnoozeFailureTitle((uint)failed, (uint)ids.Count));
        if (failed < ids.Count) Offer(Texts.Undo_Snoozed, ids.Count, () => WakeAsync(ids));
    }

    public async Task WakeAsync(IReadOnlyList<string> ids)
    {
        if (await ForEach(ids, id => new { type = "snooze_thread", thread_id = id, snoozed_until_ms = (long?)null }) > 0) Failed(Texts.Wake_Failed);
    }

    public async Task ArchiveAsync(IReadOnlyList<string> ids)
    {
        List.Unselect(ids);
        var answer = await app.Core.PostAsync("/api/threads/archive", new { thread_ids = ids, archived = true });
        await Archived(Rust.ThreadBulkResult((ushort)answer.Status, answer.Body, [.. ids]), ids.Count);
    }

    /// <summary>Every settled thread of the scope.</summary>
    public async Task ArchiveSettledAsync()
    {
        var project = List.Scope is "all" or "none" ? null : List.Scope;
        var answer = await app.Core.PostAsync("/api/threads/archive-settled", new { thread_ids = Array.Empty<string>(), project_id = project });
        var result = Rust.ThreadBulkResult((ushort)answer.Status, answer.Body, []);
        await Archived(result, result.done.Count + result.failures.Count);
    }

    private async Task Archived(ThreadBulkResult result, int total)
    {
        var failed = result.failures.Count;
        if (failed > 0)
        {
            var title = failed == total ? total == 1 ? Texts.Archive_FailedOne : Texts.Archive_FailedAll
                : (failed == 1 ? Texts.Archive_FailedPartOne : Texts.Archive_FailedPart).Fill(("count", failed));
            Failed(title, result.failures.Values.First());
        }
        await app.Core.RefreshAsync();
        await Task.WhenAll(LoadSettledAsync(), LoadArchivedAsync());
        if (result.done.Count == 0) return;
        CloseOpenThread(uniffi.fondation_client_core.ThreadAction.Archive, result.done);
        var done = result.done;
        Offer(Texts.Undo_Archived, done.Count, async () =>
        {
            await app.Core.PostAsync("/api/threads/archive", new { thread_ids = done, archived = false });
            await app.Core.RefreshAsync();
            await Task.WhenAll(LoadSettledAsync(), LoadArchivedAsync());
        });
    }

    public async Task DeleteAsync(IReadOnlyList<string> asked)
    {
        List<string> ids = [.. asked.Where(id => !IsBotHome(id))];
        if (ids.Count < asked.Count) app.Toasts.Show(ToastKind.Info, Texts.Delete_Bot, Texts.Delete_BotDetail);
        if (ids.Count == 0) return;
        if (app.Prefs.Bool("pref.confirmDelete") && !await Ask(ids.Count == 1
            ? new(Texts.Delete_One.Fill(("title", T(ids[0])?.title ?? "")), Texts.Delete_OneDetail, Texts.Delete_Confirm, true)
            : new(Texts.Delete_Several.Fill(("count", ids.Count)), Texts.Delete_SeveralDetail, Texts.Delete_Confirm, true))) return;
        List.Unselect(ids);
        List<string> done = [];
        foreach (var id in ids) if (await Do(Texts.Delete_Failed, new { type = "delete_thread", thread_id = id })) done.Add(id);
        CloseOpenThread(uniffi.fondation_client_core.ThreadAction.Delete, done);
        await app.Core.RefreshAsync();
        await LoadSettledAsync();
    }

    /// <summary>The thread on screen was put away: a new chat takes its place.</summary>
    private void CloseOpenThread(uniffi.fondation_client_core.ThreadAction action, List<string> done)
    {
        if (Rust.ClosesOpenThread(action, app.Shell.ThreadId, done, done.Count > 0)) app.Shell.StartDraft();
    }

    /// <summary>False: an empty name, the field stays.</summary>
    public async Task<bool> RenameAsync(string id, string title)
    {
        var name = title.Trim();
        if (name.Length == 0) return false;
        List.StartRename(null);
        if (name == T(id)?.title) return true;
        if (await Do(Texts.Rename_Failed, Update(id, title: name))) await app.Core.RefreshAsync();
        return true;
    }

    /// <summary>A short title from the first message, as on the Mac.</summary>
    public async Task RegenerateTitlesAsync(IReadOnlyList<string> ids)
    {
        foreach (var id in ids) List.SetRegenerating(id, true);
        var failed = 0;
        foreach (var id in ids)
        {
            var page = await app.Core.GetAsync("/api/threads/" + id);
            if (page.Ok && Rust.SuggestedThreadTitle(page.Body) is { } title)
            {
                if (title == T(id)?.title) app.Toasts.Show(ToastKind.Info, Texts.Title_Kept, Texts.Title_KeptDetail);
                else if (!(await app.Core.DispatchAsync(Update(id, title: title))).Ok) failed++;
            }
            else failed++;
            List.SetRegenerating(id, false);
        }
        await app.Core.RefreshAsync();
        if (failed > 0) app.Toasts.Show(ToastKind.Error, Texts.Title_Failed.Fill(("failed", failed), ("total", ids.Count)));
    }

    public void MarkUnread(IReadOnlyList<string> ids)
    {
        foreach (var id in ids) app.Core.MarkUnread(id);
        List.Unselect(ids);
        List.Show(app.Core.Shell);
    }

    /// <summary>"": out of its group.</summary>
    public async Task GroupAsync(IReadOnlyList<string> ids, string name)
    {
        List.OpenGroup(name);
        if (await ForEach(ids, id => Update(id, group: name)) > 0) Failed(Texts.Group_Failed);
    }

    public Task CoordinatorAsync(string id, bool on) => Then(Do(Texts.Coordinator_Failed, new { type = "set_thread_mode", thread_id = id, mode = on ? "coordinator" : "normal" }),
        () => app.Toasts.Show(ToastKind.Success, Rust.CoordinatorConfirmation(on)));

    public Task AutoSettleAsync(string id, bool never) => Then(Do(Texts.Settle_AutoFailed, new { type = "set_thread_auto_settle", thread_id = id, disabled = never }), () => { });

    private async Task Then(Task<bool> work, Action done)
    {
        if (!await work) return;
        done();
        await app.Core.RefreshAsync();
    }

    // Order

    /// <summary>
    /// A thread dropped on a section: <c>pinned</c> or <c>active</c> before a row (null: at the end), or
    /// <c>settled</c>.
    /// </summary>
    public async Task DropAsync(string id, string section, string? before = null)
    {
        List.Drag("");
        if (T(id) is not { } t || !List.Sections.visible.Contains(id)) return;
        List<string> Of(List<SidebarEntry> entries) => [.. entries.SelectMany(e => e.threadIds)];
        switch (section)
        {
            case "settled":
                await SettleAsync([id]);
                break;
            case "pinned":
                await Reorder("pinned", Rust.OrderAfterMove(id, before, Of(List.Sections.pinned)));
                if (!t.pinned) await PinAsync([id], true);
                break;
            case "active" when t.pinned:
                await PinAsync([id], false);
                break;
            case "active" when before != id:
                var active = List.Folders ? [.. List.Sections.chats, .. List.Sections.folders.SelectMany(f => f.threadIds)] : Of(List.Sections.active);
                await Reorder("active", Rust.OrderAfterMove(id, before, active));
                break;
        }
    }

    private Task Reorder(string section, List<string> ids) => Then(Do(Texts.Order_Failed, new { type = "reorder_threads", section, thread_ids = ids }), () => { });

    public async Task DropOnGroupAsync(string id, string name)
    {
        List.Drag("");
        if (T(id) is { } t && t.groupName != name) await GroupAsync([id], name);
    }

    // Projects

    public async Task<bool> MoveAsync(string id, ProjectInfo project)
    {
        var answer = await app.Core.PostAsync($"/api/shell/threads/{id}/move", new { project_id = project.Id });
        if (answer.Ok) app.Toasts.Show(ToastKind.Success, Texts.MoveThread_Done.Fill(("project", project.Name)));
        else Failed(Texts.MoveThread_Failed, answer.Failure);
        await app.Core.RefreshAsync();
        return answer.Ok;
    }

    public async Task TurnIntoProjectAsync(string id)
    {
        var answer = await app.Core.PostAsync($"/api/shell/threads/{id}/turn-into-project");
        if (answer.Ok) app.Toasts.Show(ToastKind.Success, Texts.TurnInto_Done);
        else Failed(Texts.TurnInto_Failed, answer.Failure);
        await app.Core.RefreshAsync();
    }

    // Copies

    public void CopyLink(string id)
    {
        if (app.Copy($"[{T(id)?.title}](fondation://thread/{id})", Texts.Copy_ThreadReference)) app.Toasts.Show(ToastKind.Success, Texts.Copy_ThreadReferenceDone);
    }

    public void CopyPath(string id)
    {
        var path = T(id)?.worktreePath is { Length: > 0 } tree ? tree : List.ProjectOf(T(id)?.projectId)?.RootPath ?? "";
        if (path.Length == 0) Failed(Texts.Copy_NoPath, Texts.Copy_NoPathDetail);
        else Copied(path, Texts.Copy_Path);
    }

    public void Copied(string text, string what)
    {
        if (app.Copy(text, what)) app.Toasts.Show(ToastKind.Success, Texts.Copy_Done.Fill(("what", what)));
    }

    public async Task CopyTranscriptAsync(string id)
    {
        var page = await app.Core.GetAsync("/api/threads/" + id);
        if (page.Ok) Copied(Rust.ThreadTranscript(page.Body), Texts.Copy_Thread);
        else Failed(Texts.Copy_FailedWhat.Fill(("what", Texts.Copy_Thread)), page.Failure);
    }

    /// <summary>The last two messages of a thread, for the card under the pointer.</summary>
    public async Task<IReadOnlyList<string>> PreviewAsync(string id)
    {
        var page = await app.Core.GetAsync("/api/threads/" + id);
        return page.Ok ? Rust.ThreadPreviewLines(page.Body) : [];
    }

    // The backup of the conversations

    /// <summary>Null while it is not known: the item then says "Exclude".</summary>
    public bool IsOutOfBackup(string id)
    {
        if (excluded is null)
        {
            excluded = "";
            _ = LoadBackup();
        }
        return excluded.Split('\n').Contains(id);
    }

    private async Task LoadBackup()
    {
        if ((await app.Core.GetAsync("/api/memory")).Json is not { ValueKind: JsonValueKind.Object } json || !json.TryGetProperty("config", out var config)) return;
        foreach (var name in new[] { "excludedThreads", "excluded_threads" })
        {
            if (config.TryGetProperty(name, out var list) && list.ValueKind == JsonValueKind.Array) excluded = string.Join('\n', list.EnumerateArray().Select(i => i.GetString()));
        }
    }

    public async Task SetOutOfBackupAsync(string id, bool on)
    {
        var answer = await app.Core.PostAsync($"/api/memory/threads/{id}/exclude", new { excluded = on });
        if (!answer.Ok) Failed(Texts.Backup_Failed, answer.Failure);
        await LoadBackup();
    }

    // Undo

    public async Task UndoAsync()
    {
        if (Undo is not { } undo) return;
        undoTimer?.Cancel();
        Undo = null;
        await undo.Run();
        Announce(undo.Undone);
    }

    private void Offer(string action, int count, Func<Task> run)
    {
        undoTimer?.Cancel();
        var undo = Undo = new ChatUndo(action, count, run);
        Announce(Texts.Undo_Announce.Fill(("done", undo.Spoken), ("key", app.Keys.Hint("thread.undo") ?? "Ctrl+Z")));
        var timer = undoTimer = new CancellationTokenSource();
        _ = Task.Delay(UndoFor, time, timer.Token).ContinueWith(_ =>
        {
            void Go() { if (Undo == undo) Undo = null; }
            if (home is null) Go(); else home.Post(_ => Go(), null);
        }, CancellationToken.None, TaskContinuationOptions.OnlyOnRanToCompletion, TaskScheduler.Default);
    }
}
