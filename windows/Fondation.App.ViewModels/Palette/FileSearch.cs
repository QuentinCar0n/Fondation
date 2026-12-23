using System.Collections.ObjectModel;
using System.Text.Json;
using CommunityToolkit.Mvvm.ComponentModel;
using Fondation.App.Core;

namespace Fondation.App.Palette;

/// <summary>A file, or a line of a file. <see cref="IsHeader"/>: the path above its lines.</summary>
public sealed partial class FileLine(string path, int line = 0, string text = "", bool isHeader = false) : ObservableObject
{
    public string Path { get; } = path;
    public int Line { get; } = line;
    public string Text { get; } = text;
    public bool IsHeader { get; } = isHeader;
    [ObservableProperty] public partial bool Highlighted { get; set; }

    public string Name => Path[(Path.LastIndexOfAny(['/', '\\']) + 1)..];
    public string Folder => Path.Length > Name.Length ? Path[..^(Name.Length + 1)] : "";
    public string Label => Line > 0 ? Texts.Files_Open.Fill(("path", $"{Path}:{Line}")) : Texts.Files_Open.Fill(("path", Path));
}

/// <summary>What the file picker and the search in files share: a list, a highlighted row, a note.</summary>
public abstract partial class FileSearch(ICoreClient core, string? projectId, Action<string, int> open, Action close) : ObservableObject
{
    private int round;

    protected ICoreClient Core => core;
    protected string? ProjectId => projectId;

    [ObservableProperty] public partial string Query { get; set; } = "";

    /// <summary>Said in place of the list.</summary>
    [ObservableProperty] public partial string Message { get; protected set; } = "";
    [ObservableProperty] public partial bool IsError { get; protected set; }

    /// <summary>Said above the list, or at the end of the footer.</summary>
    [ObservableProperty] public partial string Note { get; protected set; } = "";

    public ObservableCollection<FileLine> Lines { get; } = [];
    public FileLine? Current => Lines.FirstOrDefault(l => l.Highlighted);
    public event Action<FileLine>? Moved;

    public void Move(int by)
    {
        var rows = Lines.Where(l => !l.IsHeader).ToList();
        if (rows.Count == 0) return;
        var at = Current is { } c ? rows.IndexOf(c) : -1;
        Highlight(rows[(at + by + rows.Count) % rows.Count]);
        Moved?.Invoke(Current!);
    }

    public void Highlight(FileLine line)
    {
        if (line.IsHeader) return;
        foreach (var l in Lines) l.Highlighted = ReferenceEquals(l, line);
        OnPropertyChanged(nameof(Current));
    }

    public void Open(FileLine? line = null)
    {
        if ((line ?? Current) is not { IsHeader: false } l) return;
        close();
        open(l.Path, l.Line);
    }

    /// <summary>Call after each change of what is asked.</summary>
    public async Task RefreshAsync(TimeSpan wait)
    {
        var mine = ++round;
        if (wait > TimeSpan.Zero) await Task.Delay(wait);
        if (mine != round) return;
        var (lines, message, note, error) = await AskAsync();
        if (mine != round) return;
        Lines.Clear();
        foreach (var l in lines) Lines.Add(l);
        if (Lines.FirstOrDefault(l => !l.IsHeader) is { } first) Highlight(first);
        (Message, Note, IsError) = (message, note, error);
    }

    protected abstract Task<(IReadOnlyList<FileLine> Lines, string Message, string Note, bool Error)> AskAsync();

    protected static string Encode(string text) => Uri.EscapeDataString(text);
}

/// <summary>Go to file (FilePickerView): the first files of the project, then what the daemon finds.</summary>
public sealed class FilePickerViewModel(ICoreClient core, string? projectId, Action<string, int> open, Action close) : FileSearch(core, projectId, open, close)
{
    protected override async Task<(IReadOnlyList<FileLine>, string, string, bool)> AskAsync()
    {
        if (ProjectId is null) return ([], Texts.Files_NoProject, "", false);
        var query = Query.Trim();
        var answer = await Core.GetAsync(query.Length == 0
            ? $"/api/projects/{Encode(ProjectId)}/files/first?limit=100"
            : $"/api/projects/{Encode(ProjectId)}/files/search?q={Encode(query)}&limit=60");
        if (answer.Json is not { } json) return ([], answer.Failure, "", true);
        var files = Paths(json);
        var more = json.ValueKind == JsonValueKind.Object && json.TryGetProperty("total", out var t) && t.TryGetInt32(out var total) && total > files.Count;
        return ([.. files.Select(p => new FileLine(p))],
            files.Count > 0 ? "" : query.Length == 0 ? Texts.Files_TypeToSearch : Texts.Files_None,
            more && query.Length == 0 ? Texts.Files_First.Fill(("count", files.Count)) : "", false);
    }

    /// <summary>Both routes give paths: a bare list, or <c>files</c> of texts or objects.</summary>
    private static List<string> Paths(JsonElement json)
    {
        var list = json.ValueKind == JsonValueKind.Array ? json : json.TryGetProperty("files", out var f) ? f : default;
        if (list.ValueKind != JsonValueKind.Array) return [];
        return [.. list.EnumerateArray().Select(e => e.ValueKind == JsonValueKind.String ? e.GetString()
            : e.TryGetProperty("path", out var p) ? p.GetString() : null).OfType<string>()];
    }
}

/// <summary>Search in the files of the project (ProjectSearchView).</summary>
public sealed partial class ContentSearchViewModel(ICoreClient core, string? projectId, Action<string, int> open, Action close)
    : FileSearch(core, projectId, open, close)
{
    public const int Most = 200;

    [ObservableProperty] public partial bool MatchCase { get; set; }
    [ObservableProperty] public partial bool WholeWord { get; set; }
    [ObservableProperty] public partial bool Regex { get; set; }

    protected override async Task<(IReadOnlyList<FileLine>, string, string, bool)> AskAsync()
    {
        if (ProjectId is null) return ([], Texts.Contents_NoProject, "", false);
        if (Query.Trim().Length == 0) return ([], Texts.Contents_Type, "", false);
        static int Bit(bool on) => on ? 1 : 0;
        var answer = await Core.GetAsync($"/api/shell/projects/{Encode(ProjectId)}/content-search?q={Encode(Query)}"
            + $"&case={Bit(MatchCase)}&word={Bit(WholeWord)}&regex={Bit(Regex)}&limit={Most}");
        if (answer.Status == 400) return ([], answer.Body.Trim() is { Length: > 0 } why ? why : Texts.Contents_Invalid, "", true);
        if (answer.Json is not { } json) return ([], answer.Failure, "", true);
        var list = json.ValueKind == JsonValueKind.Array ? json : json.TryGetProperty("matches", out var m) ? m : default;
        if (list.ValueKind != JsonValueKind.Array || list.GetArrayLength() == 0) return ([], Texts.Palette_NoResults, "", false);
        var lines = new List<FileLine>();
        var files = list.EnumerateArray().Select(e => (Path: e.GetProperty("path").GetString()!, Line: e.GetProperty("line_number").GetInt32(),
            Text: e.TryGetProperty("line_text", out var x) ? x.GetString() ?? "" : "")).GroupBy(e => e.Path).OrderBy(g => g.Key, StringComparer.Ordinal).ToList();
        foreach (var f in files)
        {
            lines.Add(new FileLine(f.Key, isHeader: true));
            lines.AddRange(f.Select(l => new FileLine(l.Path, l.Line, l.Text)));
        }
        var found = list.GetArrayLength();
        var count = (found >= Most ? Texts.Contents_CountMore : Texts.Contents_Count).Fill(("n", found), ("files", files.Count));
        return (lines, "", count, false);
    }
}
