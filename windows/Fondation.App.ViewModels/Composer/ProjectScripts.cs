using System.Text.Json;
using System.Text.Json.Serialization;
using Fondation.App.Core;
using Fondation.App.Settings;
using Fondation.App.Shell;

namespace Fondation.App.Composer;

/// <summary>A command of a project that a person keeps on this device: a button, a key, or the start of a worktree.</summary>
public sealed record ProjectScript(string Id, string Name, string Command)
{
    /// <summary>As the key map writes it: <c>ctrl+shift+u</c>.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? Keybinding { get; init; }
    [JsonPropertyName("previewURL"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? PreviewUrl { get; init; }
    public bool RunOnWorktreeCreate { get; init; }

    public static string NewId() => Guid.NewGuid().ToString("D").ToUpperInvariant();
}

/// <summary>
/// The actions of the projects, one list for each (ProjectScriptStore of ComposerControls.swift), and the approval of
/// those that run when a worktree is made (WorktreeLayoutApproval.swift).
/// </summary>
public sealed class ProjectScripts(ICoreClient core, Prefs prefs, MachineFacts facts)
{
    private static readonly JsonSerializerOptions Wire = new(JsonSerializerDefaults.Web);

    public event Action? Changed;

    /// <summary>
    /// Asks a person whether these commands may run for a project; it is shown by the area Composer. Without it nothing
    /// is approved.
    /// </summary>
    public Func<string, IReadOnlyList<string>, Task<bool>> Ask { get; set; } = (_, _) => Task.FromResult(false);

    private static string Key(string project) => "fondation.projectScripts." + project;
    private static string ApprovedKey(string project) => "fondation.worktreeCommandsApproved." + project;

    public IReadOnlyList<ProjectScript> Of(string project)
    {
        try { return JsonSerializer.Deserialize<List<ProjectScript>>(prefs.Text(Key(project)) is { Length: > 0 } json ? json : "[]", Wire) ?? []; }
        catch (JsonException) { return []; }
    }

    /// <summary>In the place of the one with its id, else at the end.</summary>
    public void Put(string project, ProjectScript script)
    {
        var all = Of(project).ToList();
        var at = all.FindIndex(s => s.Id == script.Id);
        if (at < 0) all.Add(script); else all[at] = script;
        Save(project, all);
    }

    public void Remove(string project, string id) => Save(project, [.. Of(project).Where(s => s.Id != id)]);

    public void Move(string project, string id, int to)
    {
        var all = Of(project).ToList();
        if (all.Find(s => s.Id == id) is not { } script) return;
        all.Remove(script);
        all.Insert(Math.Clamp(to, 0, all.Count), script);
        Save(project, all);
    }

    private void Save(string project, List<ProjectScript> all)
    {
        prefs.Set(Key(project), JsonSerializer.Serialize(all, Wire));
        Changed?.Invoke();
    }

    /// <summary>In the terminal of the project: its folder, then the command.</summary>
    public Task RunAsync(ProjectInfo project, ProjectScript script) => RunAsync("term_" + project.Id, project.RootPath, [script]);

    private async Task RunAsync(string terminal, string folder, IReadOnlyList<ProjectScript> scripts)
    {
        await core.PostAsync("/api/terminals", new { terminal_id = terminal, cwd = folder, cols = 92, rows = 26 });
        foreach (var s in scripts) await core.PostAsync($"/api/terminals/{Uri.EscapeDataString(terminal)}/write", new { input = s.Command + "\r" });
    }

    /// <summary>The commands of a new worktree. A new wording is asked again.</summary>
    public IReadOnlyList<ProjectScript> ForWorktrees(string project) => [.. Of(project).Where(s => s.RunOnWorktreeCreate)];

    /// <summary>True: approved now or before, or there is nothing to approve.</summary>
    public async Task<bool> MayRunAsync(ProjectInfo project, IReadOnlyList<ProjectScript> scripts)
    {
        if (scripts.Count == 0) return true;
        var words = string.Join('\n', scripts.Select(s => s.Command));
        if (prefs.Text(ApprovedKey(project.Id)) == words) return true;
        if (!await Ask(project.Name, [.. scripts.Select(s => s.Command)])) return false;
        prefs.Set(ApprovedKey(project.Id), words);
        return true;
    }

    /// <summary>As soon as the daemon has made the folder of the thread, 20 seconds at most.</summary>
    public async Task RunWhenReadyAsync(string thread, IReadOnlyList<ProjectScript> scripts)
    {
        for (var i = 0; scripts.Count > 0 && i < 80; i++)
        {
            if (facts.Thread(thread)?.worktreePath is { Length: > 0 } folder)
            {
                await RunAsync("term_wt_" + thread, folder, scripts);
                return;
            }
            await Task.Delay(250);
        }
    }
}
