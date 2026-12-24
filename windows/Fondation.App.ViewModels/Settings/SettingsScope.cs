using System.Text.Json;
using Fondation.App.Core;

namespace Fondation.App.Settings;

/// <summary>The project the pages of the settings speak of, one for the whole sheet: "" is all of them.</summary>
public sealed class SettingsScope
{
    /// <summary>"" for all projects, "none" for the threads without one, else the id of a project.</summary>
    public string Project { get; private set; } = "";
    public bool IsAll => Project.Length == 0;
    public event Action? Changed;

    public void Set(string project)
    {
        if (Project == project) return;
        Project = project;
        Changed?.Invoke();
    }

    /// <summary>The key of a setting in the store of the machine, for a project or for all.</summary>
    public static string Key(string name, string project) => project.Length == 0 ? $"settings.{name}" : $"settings.project.{project}.{name}";
}

/// <summary>
/// A setting the machine keeps for all projects, which a project may replace (AutoSettleSettings,
/// MacWorktreePrefs, RestartResumeSetting). Lives on the UI thread.
/// </summary>
/// <param name="fallback">JSON shown when neither has one.</param>
public sealed class ScopedValue(AppModel app, string name, string fallback, bool machineOnly = false)
{
    private readonly string usual = fallback;
    private int round;

    public string Name => name;

    /// <summary>What holds here, as JSON.</summary>
    public string Json { get; private set; } = fallback;

    /// <summary>A value is kept at this scope, not taken from the one above.</summary>
    public bool IsSet { get; private set; }
    public event Action? Changed;

    public bool On => Json == "true";
    public string Text => Read(Json, "");

    private string Project => machineOnly || app.Scope.Project == "none" ? "" : app.Scope.Project;

    /// <summary>The copy at once, then the machine. What cannot be read keeps what is shown.</summary>
    public async Task LoadAsync()
    {
        var mine = ++round;
        var project = Project;
        Take(app.Data.Cached(SettingsScope.Key(name, "")), project.Length == 0 ? null : app.Data.Cached(SettingsScope.Key(name, project)), project);
        var all = await app.Data.ReadAsync(SettingsScope.Key(name, ""));
        var own = project.Length == 0 ? new StoreRead(true, null) : await app.Data.ReadAsync(SettingsScope.Key(name, project));
        if (mine == round && all.Answered && own.Answered) Take(all.Json, own.Json, project);
    }

    public async Task SetAsync(string json)
    {
        round++;
        var changed = Json != json || !IsSet;
        (Json, IsSet) = (json, true);
        if (Project.Length > 0) app.Overrides.Note(name, Project, true);
        if (changed) Changed?.Invoke();
        await app.Data.WriteAsync(SettingsScope.Key(name, Project), json);
    }

    public Task SetAsync(bool on) => SetAsync(on ? "true" : "false");

    public Task SetTextAsync(string text) => SetAsync(JsonSerializer.Serialize(text));

    /// <summary>Back to what the scope above says.</summary>
    public async Task ResetAsync()
    {
        round++;
        await app.Data.RemoveAsync(SettingsScope.Key(name, Project));
        if (Project.Length > 0) app.Overrides.Note(name, Project, false);
        await LoadAsync();
    }

    private void Take(string? all, string? own, string project)
    {
        var next = own ?? all ?? usual;
        var set = project.Length == 0 ? all is not null : own is not null;
        if (next == Json && set == IsSet) return;
        (Json, IsSet) = (next, set);
        Changed?.Invoke();
    }

    public static string Read(string? json, string otherwise)
    {
        try { return json is null ? otherwise : JsonSerializer.Deserialize<JsonElement>(json) is { ValueKind: JsonValueKind.String } s ? s.GetString()! : otherwise; }
        catch (JsonException) { return otherwise; }
    }
}

/// <summary>Which projects have a value of their own for a setting (ProjectOverrideIndex). Lives on the UI thread.</summary>
public sealed class ProjectOverrides(AppModel app)
{
    private readonly Dictionary<string, HashSet<string>> found = [];

    public event Action? Changed;

    /// <summary>Ids of the projects, in the order of the sidebar.</summary>
    public IReadOnlyList<ProjectInfo> Of(string name) =>
        found.TryGetValue(name, out var ids) ? [.. Projects.Where(p => ids.Contains(p.Id))] : [];

    /// <summary>A write counts at once.</summary>
    public void Note(string name, string project, bool on)
    {
        var ids = Ids(name);
        if (on ? ids.Add(project) : ids.Remove(project)) Changed?.Invoke();
    }

    /// <summary>A read that fails keeps what was known.</summary>
    public async Task LoadAsync(string name)
    {
        var ids = Ids(name);
        var before = ids.ToHashSet();
        foreach (var p in Projects) if (app.Data.Cached(SettingsScope.Key(name, p.Id)) is not null) ids.Add(p.Id);
        if (!before.SetEquals(ids)) Changed?.Invoke();
        before = ids.ToHashSet();
        var reads = await Task.WhenAll(Projects.Select(async p => (p.Id, Read: await app.Data.ReadAsync(SettingsScope.Key(name, p.Id)))));
        foreach (var (id, read) in reads.Where(r => r.Read.Answered)) if (read.Json is null) ids.Remove(id); else ids.Add(id);
        if (!before.SetEquals(ids)) Changed?.Invoke();
    }

    public async Task ResetAsync(string name)
    {
        foreach (var p in Of(name))
        {
            await app.Data.RemoveAsync(SettingsScope.Key(name, p.Id));
            Note(name, p.Id, false);
        }
    }

    private IEnumerable<ProjectInfo> Projects => (app.Core.Shell?.Projects ?? []).Where(p => p.Id != ProjectInfo.NoProjectId && !ProjectInfo.IsBotProject(p.Id));

    private HashSet<string> Ids(string name) => found.TryGetValue(name, out var ids) ? ids : found[name] = [];
}
