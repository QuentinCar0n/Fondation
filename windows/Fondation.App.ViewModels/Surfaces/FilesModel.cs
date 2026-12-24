using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Surfaces;

/// <summary>A file found by its name.</summary>
public sealed record FileHit(string Path)
{
    public string Name => Path[(Path.LastIndexOf('/') + 1)..];
    public string Folder => Path.Length > Name.Length ? Path[..^(Name.Length + 1)] : "";
}

/// <summary>A line found in a file.</summary>
public sealed record ContentHit(string Path, int Line, string Text);

/// <summary>The file in the preview. <paramref name="Text"/> is empty for a binary one.</summary>
public sealed record OpenFile(string Path, string Text, bool IsBinary, ulong Size)
{
    /// <summary>Null until they are read, or when they could not be.</summary>
    public byte[]? Bytes { get; init; }
    public bool Loading { get; init; }
}

/// <summary>
/// The files of the active project (FilesExplorerView): the tree, the search, the file that is open. The rules are the
/// core's (<c>logic/files</c>). Lives on the UI thread.
/// </summary>
public sealed class FilesModel
{
    public const string WrapKey = "pref.files.wrap";
    /// <summary>The daemon gives no more than this many lines.</summary>
    public const int MostContents = 40;
    private static readonly TimeSpan BytesLimit = TimeSpan.FromMinutes(2);
    private readonly AppModel app;
    private readonly FilePanelTexts texts = Rust.FilePanelTexts();
    private FileTree tree = new();
    private string? project;
    private int search, reads, toasts;

    public FilesModel(AppModel app)
    {
        this.app = app;
        app.Shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.ActiveProject)) Follow(); };
        app.Core.Event += e => { if (e is CoreEvent.ConnectionChanged { State: CoreConnection.Online }) app.Post(() => { if (project is not null && Tree.loading) _ = LoadAsync(""); }); };
        app.FileAsked += (id, path, line) => { Follow(); if (id == project) _ = OpenAsync(path, line); };
        Follow();
        if (app.FileToShow is { } wanted && wanted.ProjectId == project) _ = OpenAsync(wanted.Path, wanted.Line);
    }

    /// <summary>The tree, the results, the message at the bottom.</summary>
    public event Action? Changed;

    /// <summary>The file, how it is shown.</summary>
    public event Action? FileChanged;

    /// <summary>A place in the open file is asked for: its text, or its line from 1. The view that shows the file takes it.</summary>
    public (string Text, int Line)? Place { get; private set; }

    public (string Text, int Line)? TakePlace()
    {
        var place = Place;
        Place = null;
        return place;
    }

    public string? ProjectId => project;
    public string ProjectName => app.Shell.ActiveProject?.Name ?? "workspace";
    public string? Root => app.Shell.ActiveProject?.RootPath;

    internal FileTreeView Tree => tree.View(File?.Path);
    public string Query { get; private set; } = "";
    public bool Searches => Query.Trim().Length > 0;
    public bool Searching { get; private set; }
    public bool Expanding { get; private set; }
    public IReadOnlyList<FileHit> Hits { get; private set; } = [];

    /// <summary>Null until "Search in file contents".</summary>
    public IReadOnlyList<ContentHit>? Contents { get; private set; }

    public OpenFile? File { get; private set; }

    /// <summary>The file asked for, while it does not come.</summary>
    public string? Reading { get; private set; }

    /// <summary>"Could not read file", for a moment.</summary>
    public string? Toast { get; private set; }

    /// <summary>"Checking file access...".</summary>
    public string Checking => texts.checking;

    public bool Editing { get; private set; }

    /// <summary>The drawing, not the source.</summary>
    public bool Rendered { get; private set; } = true;

    /// <summary>The tree stays beside the file.</summary>
    public bool Beside { get; private set; }

    public bool Wrap => app.Prefs.Bool(WrapKey);

    internal FilePreviewState? State => File is not { } f ? null : Rust.FilePreviewState(f.Path, f.IsBinary, f.Size, f.Bytes is not null, Editing, Rendered);

    internal FileRowTexts TextsOf(string path) => Rust.FileRowTexts(path, Root);

    /// <summary>The file on this PC, when the daemon runs here and has it.</summary>
    public string? OnThisPc(string path) =>
        app.Core.BaseUrl is { IsLoopback: true } && Rust.ProjectAbsolutePath(Root, path) is { } full && (System.IO.File.Exists(full) || Directory.Exists(full)) ? full : null;

    private void Follow()
    {
        var now = app.Shell.ActiveProject?.Id;
        if (now == project) return;
        project = now;
        tree = new FileTree();
        (Query, Hits, Contents, File, Reading, Editing) = ("", [], null, null, null, false);
        search++;
        reads++;
        FileChanged?.Invoke();
        Changed?.Invoke();
        if (now is not null) _ = LoadAsync("");
    }

    private Task<CoreAnswer> AskAsync(ProjectFileCall call) => app.Core.RunAsync(Rust.ProjectFilePlan(project!, call));

    // The tree

    private async Task LoadAsync(string path)
    {
        if (project is null) return;
        var of = tree;
        var answer = await AskAsync(new ProjectFileCall.ReadFolder(path));
        if (of != tree) return;
        // Without an answer the root is asked for again when the connection is back.
        if (answer.Status == 0 && path.Length == 0) return;
        tree.Loaded(path, answer.Ok ? answer.Body : "");
        Changed?.Invoke();
    }

    public void Toggle(string folder)
    {
        var load = tree.Toggle(folder);
        Changed?.Invoke();
        if (load) _ = LoadAsync(folder);
    }

    /// <summary>One button: every folder open, or every one closed.</summary>
    public async Task ExpandOrCollapseAsync()
    {
        if (File is not null || Query.Length > 0) return;
        if (Tree.anyOpen) { tree.CollapseAll(); Changed?.Invoke(); return; }
        var of = tree;
        Expanding = true;
        Changed?.Invoke();
        while (of == tree && tree.ExpandAll() is { } next) await LoadAsync(next);
        Expanding = false;
        Changed?.Invoke();
    }

    public async Task RefreshAsync()
    {
        var folders = tree.Refresh();
        Changed?.Invoke();
        foreach (var folder in folders) await LoadAsync(folder);
        if (File is { } f) await ReadAsync(f.Path);
        if (Searches) await SearchAsync(TimeSpan.Zero);
    }

    /// <summary>A folder of the breadcrumbs: the tree, open down to it.</summary>
    public async Task BrowseAsync(string folder)
    {
        Close();
        Query = "";
        Hits = [];
        Contents = null;
        var folders = tree.Browse(folder);
        Changed?.Invoke();
        foreach (var f in folders) await LoadAsync(f);
    }

    // The search

    internal TimeSpan SearchDelay { get; set; } = TimeSpan.FromMilliseconds(180);

    public Task SetQueryAsync(string query)
    {
        if (query == Query) return Task.CompletedTask;
        Query = query;
        Contents = null;
        return SearchAsync(SearchDelay);
    }

    private async Task SearchAsync(TimeSpan wait)
    {
        var mine = ++search;
        if (!Searches || project is null)
        {
            (Hits, Searching) = ([], false);
            Changed?.Invoke();
            return;
        }
        Searching = true;
        Changed?.Invoke();
        if (wait > TimeSpan.Zero) await Task.Delay(wait);
        if (mine != search) return;
        var answer = await AskAsync(new ProjectFileCall.Search(Query));
        if (mine != search) return;
        Searching = false;
        Hits = [.. Items(answer).Select(e => e.TryGetProperty("path", out var p) ? p.GetString() : null).OfType<string>().Select(p => new FileHit(p))];
        Changed?.Invoke();
    }

    public async Task SearchContentsAsync()
    {
        if (project is not { } id || !Searches) return;
        var (query, mine) = (Query, search);
        var answer = await app.Core.GetAsync($"/api/projects/{Uri.EscapeDataString(id)}/search?q={Uri.EscapeDataString(query)}");
        if (query != Query || mine != search) return;
        Contents = [.. Items(answer).Where(e => e.TryGetProperty("path", out _)).Select(e => new ContentHit(e.GetProperty("path").GetString() ?? "",
            e.TryGetProperty("line_number", out var n) && n.TryGetInt32(out var line) ? line : 0, e.TryGetProperty("line_text", out var t) ? t.GetString() ?? "" : ""))];
        Changed?.Invoke();
    }

    private static IEnumerable<JsonElement> Items(CoreAnswer answer) => answer.Json is { ValueKind: JsonValueKind.Array } list ? list.EnumerateArray().Where(e => e.ValueKind == JsonValueKind.Object) : [];

    // The file

    /// <summary>A file that opens starts drawn, without a search nor an edit.</summary>
    public async Task OpenAsync(string path, int line = 0, string find = "")
    {
        if (project is null) return;
        path = path.Replace('\\', '/');
        (Editing, Rendered, Reading) = (false, line == 0 && find.Length == 0, path);
        Changed?.Invoke();
        Place = line > 0 || find.Length > 0 ? (find, line) : null;
        if (!await ReadAsync(path)) Place = null;
    }

    private async Task<bool> ReadAsync(string path)
    {
        var mine = ++reads;
        var answer = await AskAsync(new ProjectFileCall.Read(path));
        if (mine != reads) return false;
        Reading = null;
        if (answer.Json is not { ValueKind: JsonValueKind.Object } json)
        {
            Say(texts.unreadable);
            Changed?.Invoke();
            return false;
        }
        var text = json.TryGetProperty("content", out var c) ? c.GetString() ?? "" : "";
        var binary = json.TryGetProperty("is_binary", out var b) && b.ValueKind == JsonValueKind.True;
        var size = json.TryGetProperty("size_bytes", out var s) && s.TryGetUInt64(out var n) ? n : 0;
        var file = new OpenFile(path, text, binary, size) { Bytes = File?.Path == path ? File.Bytes : null };
        File = file;
        var needs = State!.needsBytes;
        File = file with { Loading = needs };
        FileChanged?.Invoke();
        Changed?.Invoke();
        if (!needs) return true;
        var plan = Rust.ProjectFilePlan(project!, new ProjectFileCall.ReadRaw(path));
        var raw = await app.Core.BytesAsync(plan.path + "?" + string.Join('&', plan.query.Select(q => $"{q.name}={Uri.EscapeDataString(q.value)}")), "", BytesLimit);
        if (mine != reads) return false;
        File = file with { Bytes = raw.Status == 200 ? raw.Data : null, Loading = false };
        FileChanged?.Invoke();
        return true;
    }

    public void Close()
    {
        reads++;
        (File, Reading, Editing) = (null, null, false);
        FileChanged?.Invoke();
        Changed?.Invoke();
    }

    public void ToggleRendered() { Rendered = !Rendered; FileChanged?.Invoke(); }
    public void ToggleBeside() { Beside = !Beside; FileChanged?.Invoke(); Changed?.Invoke(); }
    public void ToggleWrap() { app.Prefs.Set(WrapKey, !Wrap); FileChanged?.Invoke(); }
    public void Edit(bool on) { Editing = on && File is { IsBinary: false }; FileChanged?.Invoke(); }

    /// <summary>
    /// Writes the whole text, reads the file again and leaves the editor, as the Mac does; but a text that could not be
    /// written stays in the editor, and the failure is told.
    /// </summary>
    public async Task SaveAsync(string text)
    {
        if (File is not { IsBinary: false } f) return;
        var answer = await AskAsync(new ProjectFileCall.Save(f.Path, text));
        if (!answer.Ok) { app.Toasts.Show(ToastKind.Error, Texts.Files_SaveFailed, answer.Failure); return; }
        Editing = false;
        await ReadAsync(f.Path);
        Saved?.Invoke();
    }

    /// <summary>A file was written: the changes of the thread are others.</summary>
    public event Action? Saved;

    public void Copy(string text, string failure)
    {
        if (!app.TryCopy(text)) Say(failure);
    }

    public void AddToChat(string path) => app.Conversation.Composer?.Append(TextsOf(path).chatText);

    internal void Say(string text)
    {
        Toast = text;
        Changed?.Invoke();
        _ = LaterAsync(++toasts);
    }

    private async Task LaterAsync(int mine)
    {
        await Task.Delay((int)texts.toastMs);
        if (mine != toasts) return;
        Toast = null;
        Changed?.Invoke();
    }
}
