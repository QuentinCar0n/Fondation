using System.Text.Json;
using System.Text.Json.Serialization;
using Fondation.App.Core;
using Fondation.App.Shell;

namespace Fondation.App.Settings;

/// <summary>A command of a project, as the store of the machine keeps it (ProjectAction).</summary>
public sealed record ProjectAction(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("command")] string Command,
    [property: JsonPropertyName("shortcut")] string Shortcut = "",
    [property: JsonPropertyName("runOnSettle"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? RunOnSettle = null,
    [property: JsonPropertyName("previewUrl"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? PreviewUrl = null)
{
    [JsonPropertyName("id")] public string Id { get; init; } = Guid.NewGuid().ToString().ToUpperInvariant();
}

/// <summary>What Settings > Projects does with the project that is picked. Lives on the UI thread.</summary>
public sealed class ProjectSettings(AppModel app, ProjectInfo project)
{
    public ProjectInfo Project => project;
    private string ActionsKey => "project-actions." + project.Id;

    public event Action? ActionsChanged;
    public IReadOnlyList<ProjectAction> Actions { get; private set; } = [];

    /// <summary>The machine refused the last change: this connection may only read.</summary>
    public bool ReadOnly { get; private set; }

    /// <summary>One field of the project; the others are sent as "no change".</summary>
    public Task<bool> ChangeAsync(string field, object value) => DispatchAsync(new Dictionary<string, object?>
    {
        ["type"] = "update_project", ["project_id"] = project.Id, ["name"] = null, ["default_branch"] = null, ["default_provider_instance_id"] = null,
        ["default_runtime_mode"] = null, ["setup_script"] = null, ["auto_pull"] = null, [field] = value,
    }, field == "name" ? Texts.ProjectSet_RenameFailed : Texts.ProjectSet_ChangeFailed);

    public async Task<bool> RenameAsync(string title)
    {
        title = title.Trim();
        if (title == project.Name) return false;
        if (title.Length > 0) return await ChangeAsync("name", title);
        app.Toasts.Show(ToastKind.Warning, Texts.ProjectSet_NameEmpty);
        return false;
    }

    public Task<bool> RemoveAsync() => DispatchAsync(new Dictionary<string, object?> { ["type"] = "delete_project", ["project_id"] = project.Id }, Texts.ProjectSet_RemoveFailed);

    private async Task<bool> DispatchAsync(object command, string failure)
    {
        var answer = await app.Core.DispatchAsync(command);
        if (!answer.Ok)
        {
            app.Toasts.Show(ToastKind.Error, failure, answer.Status switch { 0 => Texts.Save_Unreachable, 403 => Texts.ProjectSet_Refused403, var s => Texts.Save_Refused.Fill(("status", s)) });
        }
        await app.Core.RefreshAsync();
        return answer.Ok;
    }

    // ---- The actions ----

    public async Task LoadActionsAsync()
    {
        Take(app.Data.Cached(ActionsKey));
        if (await app.Data.ReadAsync(ActionsKey) is { Answered: true } read) Take(read.Json);
    }

    public async Task SaveActionsAsync(IReadOnlyList<ProjectAction> next)
    {
        Actions = next;
        ActionsChanged?.Invoke();
        var json = JsonSerializer.Serialize(next);
        if (await app.Data.WriteAsync(ActionsKey, json)) { if (ReadOnly) { ReadOnly = false; ActionsChanged?.Invoke(); } return; }
        // The store does not say why: 403 is told apart from a machine that does not answer.
        ReadOnly = await app.Core.PutKvAsync(ActionsKey, json) == 403;
        ActionsChanged?.Invoke();
    }

    private void Take(string? json)
    {
        try { Actions = json is null ? [] : JsonSerializer.Deserialize<List<ProjectAction>>(json) ?? []; }
        catch (JsonException) { return; }
        ActionsChanged?.Invoke();
    }

    /// <summary>In a terminal of its own, in the folder of the project.</summary>
    public async Task RunAsync(ProjectAction action)
    {
        var terminal = "action_" + Guid.NewGuid().ToString("N")[..8];
        await app.Core.PostAsync("/api/terminals", new { terminal_id = terminal, cwd = project.RootPath, cols = 92, rows = 26 });
        await app.Core.PostAsync($"/api/terminals/{terminal}/write", new { input = action.Command + "\r" });
        if (action.PreviewUrl is { Length: > 0 } url) app.OpenLink(url);
    }

    /// <summary>The actions of <c>fondation.json</c>, else <c>t3.json</c>, that the project does not have yet.</summary>
    public IReadOnlyList<ProjectAction> Importable()
    {
        var have = Actions.Select(a => a.Command).ToHashSet();
        return [.. Declared(project.RootPath).Where(a => !have.Contains(a.Command))];
    }

    internal static IReadOnlyList<ProjectAction> Declared(string root)
    {
        foreach (var name in new[] { "fondation.json", "t3.json" })
        {
            JsonDocument doc;
            try { doc = JsonDocument.Parse(File.ReadAllText(Path.Combine(root, name))); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or ArgumentException) { continue; }
            using (doc)
            {
                if (doc.RootElement.ValueKind == JsonValueKind.Object) return Read(doc.RootElement);
            }
        }
        return [];
    }

    private static List<ProjectAction> Read(JsonElement root)
    {
        var all = new List<ProjectAction>();
        static string Text(JsonElement o, string key) => o.ValueKind == JsonValueKind.Object && o.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()! : "";
        void Add(JsonElement o, string command, string shortcut, bool script)
        {
            if (command.Length == 0) return;
            var name = Text(o, "name") is { Length: > 0 } n ? n : command;
            var settle = script && o.TryGetProperty("runOnSettle", out var s) && s.ValueKind == JsonValueKind.True;
            all.Add(new(name, command, shortcut, settle ? true : null, script && Text(o, "previewUrl") is { Length: > 0 } url ? url : null));
        }
        if (root.TryGetProperty("actions", out var actions) && actions.ValueKind == JsonValueKind.Array)
        {
            foreach (var a in actions.EnumerateArray()) Add(a, Text(a, "command") is { Length: > 0 } c ? c : Text(a, "run"), Text(a, "shortcut"), false);
        }
        if (!root.TryGetProperty("scripts", out var scripts)) return all;
        if (scripts.ValueKind == JsonValueKind.Array) foreach (var a in scripts.EnumerateArray()) Add(a, Text(a, "command"), Text(a, "keybinding"), true);
        if (scripts.ValueKind == JsonValueKind.Object)
        {
            all.AddRange(scripts.EnumerateObject().Where(p => p.Value.ValueKind == JsonValueKind.String && p.Value.GetString()!.Length > 0).OrderBy(p => p.Name, StringComparer.Ordinal).Select(p => new ProjectAction(p.Name, p.Value.GetString()!)));
        }
        return all;
    }

    // ---- Its folders ----

    private string FoldersKey => "pref.project.folders." + project.Id;

    public IReadOnlyList<string> Folders
    {
        get
        {
            try { return JsonSerializer.Deserialize<string[]>(app.Prefs.Text(FoldersKey) is { Length: > 0 } t ? t : "[]") ?? []; }
            catch (JsonException) { return []; }
        }
    }

    /// <summary>False: not a full path, or there already.</summary>
    public bool AddFolder(string path)
    {
        if (FullPath(path) is not { } full || Folders.Append(project.RootPath).Any(f => f.TrimEnd('\\').Equals(full, StringComparison.OrdinalIgnoreCase))) return false;
        return app.Prefs.Set(FoldersKey, JsonSerializer.Serialize(Folders.Append(full)));
    }

    public void RemoveFolder(string path) => app.Prefs.Set(FoldersKey, JsonSerializer.Serialize(Folders.Where(f => f != path)));

    /// <summary><c>C:\x</c>, <c>\\server\share</c> or <c>~\x</c>; null for what depends on the folder of a program.</summary>
    internal static string? FullPath(string path)
    {
        path = path.Trim().Trim('"');
        if (path == "~" || path.StartsWith("~/") || path.StartsWith("~\\")) path = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) + path[1..];
        try
        {
            if (!Path.IsPathFullyQualified(path)) return null;
            var full = Path.GetFullPath(path);
            return full.Length > 3 ? full.TrimEnd('\\') : full;
        }
        catch (Exception e) when (e is ArgumentException or NotSupportedException or PathTooLongException) { return null; }
    }

    /// <summary>The folders that a <c>*.code-workspace</c> file of the project names, that are there and are not in the project yet.</summary>
    public IReadOnlyList<string> Suggested()
    {
        var known = Folders.Append(project.RootPath).Select(f => f.TrimEnd('\\')).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var found = new List<string>();
        try
        {
            foreach (var file in Directory.EnumerateFiles(project.RootPath, "*.code-workspace").Order())
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(file), new() { CommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true });
                if (doc.RootElement.ValueKind != JsonValueKind.Object || !doc.RootElement.TryGetProperty("folders", out var list) || list.ValueKind != JsonValueKind.Array) continue;
                foreach (var f in list.EnumerateArray())
                {
                    if (f.ValueKind != JsonValueKind.Object || !f.TryGetProperty("path", out var p) || p.GetString() is not { Length: > 0 } relative) continue;
                    if (FullPath(Path.Combine(project.RootPath, relative)) is { } full && Directory.Exists(full) && known.Add(full)) found.Add(full);
                }
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException or ArgumentException) { }
        return found;
    }

    /// <summary>The folders in what is typed so far that begin with its last word, without the hidden ones.</summary>
    public static IReadOnlyList<string> Browse(string typed)
    {
        typed = typed.Trim().Replace('/', '\\');
        if (typed is "~" or "") typed = "~\\";
        var cut = typed.LastIndexOf('\\');
        if (cut < 0 || FullPath(typed[..(cut + 1)]) is not { } parent) return [];
        var start = typed[(cut + 1)..];
        try
        {
            return [.. new DirectoryInfo(parent).EnumerateDirectories(start + "*").Where(d => !d.Attributes.HasFlag(FileAttributes.Hidden) && !d.Name.StartsWith('.'))
                .Select(d => d.FullName).Order(StringComparer.CurrentCultureIgnoreCase)];
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException) { return []; }
    }

    private static readonly string[] Pictures = [".png", ".svg", ".ico", ".jpg", ".jpeg", ".webp"], Skipped = ["node_modules", ".git", "target", "build", "dist", ".build", "bin", "obj"];

    /// <summary>The pictures of the project, four folders deep, the shortest paths first. Reads the disk.</summary>
    public static IReadOnlyList<string> Images(string root)
    {
        var found = new List<string>();
        void Look(DirectoryInfo at, int deep)
        {
            try
            {
                foreach (var f in at.EnumerateFiles())
                {
                    if (found.Count >= 400) return;
                    if (Pictures.Contains(f.Extension.ToLowerInvariant()) && !f.Name.StartsWith('.')) found.Add(Path.GetRelativePath(root, f.FullName));
                }
                if (deep == 4) return;
                foreach (var d in at.EnumerateDirectories()) if (!d.Name.StartsWith('.') && !Skipped.Contains(d.Name) && !d.Attributes.HasFlag(FileAttributes.ReparsePoint)) Look(d, deep + 1);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
        if (Directory.Exists(root)) Look(new DirectoryInfo(root), 1);
        return [.. found.OrderBy(f => f.Length).ThenBy(f => f, StringComparer.OrdinalIgnoreCase)];
    }
}
