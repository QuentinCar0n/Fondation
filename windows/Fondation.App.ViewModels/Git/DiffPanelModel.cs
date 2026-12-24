using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Git;

/// <summary>
/// The surface Changes: the diff of the open thread by scope and base, which files are open or viewed, the
/// comments on lines. What shows is the core's rule (<c>logic/diff</c>). Lives on the UI thread.
/// </summary>
internal sealed class DiffPanelModel
{
    private const string HideTestsKey = "pref.diff.hideTestFiles", TreeKey = "pref.diff.showFileTree";
    private readonly AppModel app;
    private readonly HashSet<string> expanded = [], collapsedDirs = [], viewed = [];
    private readonly List<DiffLineComment> comments = [];
    private List<DiffFileSummary> files = [];
    private string? baseLabel;
    private bool loading, failed, visible;
    private int round;
    private string? thread;

    /// <summary>What the files on screen are the changes of.</summary>
    private (string Scope, string Base, bool Spaces)? loaded;

    public DiffPanelModel(AppModel app, RepoModel repo)
    {
        (this.app, Repo) = (app, repo);
        var prefs = Rust.DiffPrefs(app.Prefs.State);
        (IgnoreWhitespace, Split, Wrap) = (prefs.hidesWhitespace, prefs.split, prefs.wrapsLines);
        app.Shell.ThreadChanged += (_, _) => { if (visible) _ = LoadAsync(); };
        repo.TurnEnded += run => { if (visible) _ = LoadAsync(); };
        repo.Changed += () => Changed?.Invoke();
        app.Conversation.DiffAsked += Open;
    }

    public RepoModel Repo { get; }
    public event Action? Changed;

    /// <summary>The file to bring on screen, open.</summary>
    public event Action<string>? FileAsked;

    public DiffDocument? Document { get; private set; }

    /// <summary>changes, uncommitted, turn, commits.</summary>
    public string Scope { get; private set; } = "changes";
    public string Base { get; private set; } = "auto";
    public bool IgnoreWhitespace { get; private set; }
    public bool Split { get; set { field = value; Changed?.Invoke(); } }
    public bool Wrap { get; set { field = value; Changed?.Invoke(); } }
    public bool HideTests { get => app.Prefs.Bool(HideTestsKey); set { app.Prefs.Set(HideTestsKey, value); Changed?.Invoke(); } }
    public bool ShowTree { get => app.Prefs.Bool(TreeKey); set { app.Prefs.Set(TreeKey, value); Changed?.Invoke(); } }
    public string? ThreadId => app.Shell.ThreadId;

    public DiffPanel Panel => Rust.DiffPanel(files, new DiffPanelState(Scope, Base, baseLabel, HideTests, [.. expanded], [.. collapsedDirs], [.. viewed], loading, failed, HasCheckpoint));

    /// <summary>The thread on screen has a finished turn.</summary>
    private bool? HasCheckpoint => ThreadId is { } id && app.Core.Timeline(id) is { Count: > 0 } items ? items.Any(i => i.Type == "checkpoint") : null;

    public void Appear()
    {
        visible = true;
        if (app.Conversation.DiffFile is { } asked && !expanded.Contains(asked)) expanded.Add(asked);
        _ = LoadAsync();
    }

    public void Disappear() => visible = false;

    public Task ScopeAsync(string scope) { Scope = scope; return LoadAsync(); }
    public Task CompareAsync(string with) { Base = with; return LoadAsync(); }
    public Task WhitespaceAsync(bool ignore) { IgnoreWhitespace = ignore; return LoadAsync(); }

    public async Task LoadAsync()
    {
        var mine = ++round;
        if (thread != ThreadId)
        {
            thread = ThreadId;
            (files, Document, baseLabel, loaded) = ([], null, null, null);
            expanded.Clear();
            collapsedDirs.Clear();
            viewed.Clear();
            comments.Clear();
        }
        if (thread is not { } id) { (loading, failed) = (false, false); Changed?.Invoke(); return; }
        (loading, failed) = (true, false);
        Changed?.Invoke();
        _ = LoadConflictsAsync(id);
        var query = string.Join('&', Rust.DiffQuery(Scope, Base, IgnoreWhitespace, null).Select(q => $"{q.name}={Uri.EscapeDataString(q.value)}"));
        var answer = await app.Core.GetAsync($"/api/threads/{id}/diff?{query}");
        var seen = await app.Core.GetAsync($"/api/threads/{id}/viewed");
        if (mine != round) return;
        loading = false;
        failed = !answer.Ok;
        // The changes of another scope would pass for those of this one.
        if (failed && loaded != (Scope, Base, IgnoreWhitespace)) (files, Document) = ([], null);
        if (answer.Ok)
        {
            try
            {
                var next = await Task.Run(() => DiffDocument.Parse(answer.Body));
                if (mine != round) return;
                Document = next;
                files = next.Files();
                loaded = (Scope, Base, IgnoreWhitespace);
                baseLabel = answer.Headers.GetValueOrDefault("x-fondation-diff-base");
                var open = Rust.DiffExpandedAfterLoad([.. expanded], [.. files.Select(f => f.path)], Rust.DiffPrefs(app.Prefs.State).filesExpanded);
                expanded.UnionWith(open);
            }
            catch (LogicException) { failed = true; }
        }
        if (seen.Json is { ValueKind: JsonValueKind.Array } list)
        {
            viewed.Clear();
            viewed.UnionWith(list.EnumerateArray().Select(p => p.GetString() ?? ""));
        }
        Changed?.Invoke();
        if (app.Conversation.DiffFile is { } file && files.Exists(f => f.path == file)) FileAsked?.Invoke(file);
    }

    // Files

    public void Open(string path)
    {
        expanded.Add(path);
        Changed?.Invoke();
        FileAsked?.Invoke(path);
    }

    public void Toggle(string path)
    {
        if (!expanded.Remove(path)) expanded.Add(path);
        Changed?.Invoke();
    }

    public void ExpandAll(bool on)
    {
        expanded.Clear();
        if (on) expanded.UnionWith(files.Select(f => f.path));
        Changed?.Invoke();
    }

    public void ToggleDir(string dir)
    {
        if (!collapsedDirs.Remove(dir)) collapsedDirs.Add(dir);
        Changed?.Invoke();
    }

    public void ToggleDirs()
    {
        var panel = Panel;
        collapsedDirs.Clear();
        if (panel.anyDirOpen) collapsedDirs.UnionWith(panel.dirs);
        Changed?.Invoke();
    }

    public async Task MarkViewedAsync(string path)
    {
        if (ThreadId is not { } id) return;
        var on = !viewed.Remove(path);
        if (on) viewed.Add(path);
        Changed?.Invoke();
        var answer = await app.Core.PostAsync($"/api/threads/{id}/viewed", new { file_path = path, viewed = on });
        if (answer.Ok) return;
        // Put back: the daemon keeps the record.
        if (on) viewed.Remove(path); else viewed.Add(path);
        app.Toasts.Show(ToastKind.Error, Texts.Diff_ViewedFailed, Rust.ActionFailureText((ushort)answer.Status, answer.Body).OnPc());
        Changed?.Invoke();
    }

    public async Task MarkAllAsync(bool on)
    {
        foreach (var path in Rust.DiffFilesToMark([.. files.Select(f => f.path)], [.. viewed], on)) await MarkViewedAsync(path);
    }

    /// <summary>The path on this PC, or null without a folder.</summary>
    public string? AbsolutePath(string path) => Repo.Root is { Length: > 0 } root ? Path.Combine(root, path.Replace('/', Path.DirectorySeparatorChar)) : null;

    public void Copy(string text) => app.Copy(text, "");

    // Comments

    public IReadOnlyList<DiffLineComment> CommentsOn(string key) => [.. comments.Where(c => c.key == key)];

    /// <summary>The line a comment is being written on, by its key.</summary>
    public string? Writing { get; private set; }

    public void Write(string? key)
    {
        Writing = key;
        Changed?.Invoke();
    }

    public void Comment(string path, DiffCell line, string text)
    {
        if (Rust.DiffLineComment(path, line, text) is not { } comment) return;
        comments.Add(comment);
        app.Conversation.Composer?.Append(comment.block);
        Write(null);
    }

    public void Delete(DiffLineComment comment)
    {
        comments.Remove(comment);
        RemovedFromChat?.Invoke(comment.block);
        Changed?.Invoke();
    }

    /// <summary>A comment was deleted: its text leaves the composer.</summary>
    public event Action<string>? RemovedFromChat;

    /// <summary>The field under a file: its text goes to the thread at once, as on the Mac.</summary>
    public async Task CommentFileAsync(string path, string text)
    {
        if (ThreadId is { } id && Rust.DiffFileComment(path, text) is { } message) await app.Conversation.SendAsync(id, message);
    }

    // Conflicts

    public ConflictState? Conflicts { get; private set; }

    public async Task LoadConflictsAsync(string id)
    {
        var answer = await app.Core.RunAsync(Rust.ConflictPlan(id, new ConflictCall.State()));
        ConflictState? next = null;
        try { if (answer.Status == 200) next = Rust.ConflictState(answer.Body); }
        catch (LogicException) { }
        if (id != ThreadId) return;
        Conflicts = next?.operation is null ? null : next;
        Changed?.Invoke();
    }
}

/// <summary>The window that resolves the conflicts of a merge or a rebase, file by file.</summary>
internal sealed class ConflictsModel(AppModel app, RepoModel repo, string thread)
{
    private readonly Dictionary<uint, ConflictChoice> choices = [];
    private readonly Dictionary<uint, string> custom = [];

    public ConflictState? State { get; private set; }
    public ConflictFileDetail? File { get; private set; }
    public string? Selected { get; private set; }
    public string Error { get; private set; } = "";
    public bool Busy { get; private set; }

    /// <summary>Null, or the text of the file being written by hand.</summary>
    public string? Manual { get; set; }
    public bool ShowBase { get; private set; }

    public event Action? Changed;

    /// <summary>The operation is over.</summary>
    public event Action? Finished;

    /// <summary>The files on disk changed: the diff is to read again.</summary>
    public event Action? Resolved;

    public bool AllChosen => File is { } f && Rust.ConflictAllChosen(f.conflictCount, new(choices));
    public ConflictChoice? ChoiceOf(uint index) => choices.TryGetValue(index, out var c) ? c : null;
    public string CustomOf(uint index) => custom.GetValueOrDefault(index) ?? "";

    public void Choose(uint index, ConflictChoice choice)
    {
        choices[index] = choice;
        if (choice != ConflictChoice.Custom) custom.Remove(index);
        Changed?.Invoke();
    }

    /// <summary>"Edit" of a block: starts from ours.</summary>
    public void Edit(uint index, string ours)
    {
        custom.TryAdd(index, ours);
        choices[index] = ConflictChoice.Custom;
        Changed?.Invoke();
    }

    /// <summary>The text of a block as it is typed: nothing to draw again.</summary>
    public void Write(uint index, string text) => custom[index] = text;

    public void ChooseAll(ConflictChoice choice)
    {
        custom.Clear();
        for (uint i = 0; i < (File?.conflictCount ?? 0); i++) choices[i] = choice;
        Changed?.Invoke();
    }

    public void ToggleBase() { ShowBase = !ShowBase; Changed?.Invoke(); }

    public void StartManual(bool on)
    {
        Manual = on ? File?.working ?? "" : null;
        Changed?.Invoke();
    }

    public async Task LoadAsync(bool keepSelection = true)
    {
        var answer = await app.Core.RunAsync(Rust.ConflictPlan(thread, new ConflictCall.State()));
        try { State = answer.Status == 200 ? Rust.ConflictState(answer.Body) : null; }
        catch (LogicException) { State = null; }
        Changed?.Invoke();
        if (State is { operation: not null } s && Rust.ConflictFileToOpen(s.files, Selected, keepSelection, false) is { } path) await OpenAsync(path);
    }

    public async Task OpenAsync(string path)
    {
        (Selected, File, Error, Manual) = (path, null, "", null);
        choices.Clear();
        custom.Clear();
        Changed?.Invoke();
        var call = new ConflictCall.File(path);
        var answer = await app.Core.RunAsync(Rust.ConflictPlan(thread, call));
        if (Selected != path) return;
        try
        {
            if (answer.Ok) File = await Task.Run(() => Rust.ConflictFile(answer.Body));
            else Error = Rust.ConflictFailure(call, answer.Body) ?? "";
        }
        catch (LogicException e) { Error = e.Message; }
        Changed?.Invoke();
    }

    public Task TakeSideAsync(ConflictChoice side) => ResolveAsync(new ConflictResolution.Side(side));
    public Task ApplyAsync() => ResolveAsync(new ConflictResolution.Blocks(File?.conflictCount ?? 0, new(choices), new(custom)));
    public Task SaveManualAsync() => ResolveAsync(new ConflictResolution.Content(Manual ?? ""));
    public Task MarkAsync() => ResolveAsync(new ConflictResolution.MarkOnly());

    private async Task ResolveAsync(ConflictResolution how)
    {
        if (Busy || Selected is not { } path) return;
        Busy = true;
        Error = "";
        Changed?.Invoke();
        var call = new ConflictCall.Resolve(path, how);
        var answer = await app.Core.RunAsync(Rust.ConflictPlan(thread, call));
        Busy = false;
        if (!answer.Ok)
        {
            Error = Rust.ConflictFailure(call, answer.Body) ?? "";
            Changed?.Invoke();
            return;
        }
        Resolved?.Invoke();
        await LoadAsync(false);
    }

    public Task ContinueAsync() => ActAsync(new ConflictCall.Continue());
    public Task AbortAsync() => ActAsync(new ConflictCall.Abort());

    private async Task ActAsync(ConflictCall call)
    {
        if (Busy) return;
        Busy = true;
        Error = "";
        Changed?.Invoke();
        var answer = await app.Core.RunAsync(Rust.ConflictPlan(thread, call));
        Busy = false;
        if (!answer.Ok)
        {
            Error = Rust.ConflictFailure(call, answer.Body) ?? "";
            Changed?.Invoke();
            return;
        }
        Resolved?.Invoke();
        _ = repo.RefreshAsync();
        ConflictActionResult? result = null;
        try { result = Rust.ConflictActionResult(answer.Body); }
        catch (LogicException e) { Error = e.Message; }
        if (result?.done == true) { Finished?.Invoke(); return; }
        Selected = null;
        File = null;
        await LoadAsync();
        if (result is { message.Length: > 0 } && Error.Length == 0) { Error = result.message; Changed?.Invoke(); }
    }
}
