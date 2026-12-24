using System.Text.Json.Nodes;
using Fondation.App.Core;

namespace Fondation.App.Settings;

/// <summary>
/// The settings the daemon keeps for all its devices (<c>/api/settings</c>): the last ones known are kept
/// here, so that the window opens in the right mode before the daemon answers. Lives on the UI thread.
/// </summary>
public sealed class DaemonSettings
{
    private readonly ICoreClient core;
    private readonly SettingsStore store;
    private readonly Prefs prefs;
    private JsonObject fields;

    public DaemonSettings(ICoreClient core, SettingsStore store, Prefs prefs)
    {
        this.core = core;
        this.prefs = prefs;
        this.store = store;
        fields = Parse(store.Current.DaemonSettings) ?? [];
    }

    public event Action? Changed;

    /// <summary><c>light</c>, <c>dark</c> or <c>system</c>.</summary>
    public string Theme => Text("theme", "system");
    public bool TranslucentSidebar => Bool("translucent_sidebar", true);
    public bool KeepAwakeWhileWorking => Bool("keep_awake_while_working", true);

    public string Text(string field, string otherwise) => fields[field] is JsonValue v && v.TryGetValue(out string? s) ? s : otherwise;

    public int Number(string field, int otherwise) => fields[field] is JsonValue v && v.TryGetValue(out int n) ? n : otherwise;

    public bool Bool(string field, bool otherwise) => fields[field] is JsonValue v && v.TryGetValue(out bool b) ? b : otherwise;

    public async Task LoadAsync()
    {
        var data = core.Data(prefs.State);
        if (await data.LoadSettingsAsync() && data.Settings is { } read) Take(read);
    }

    /// <summary>Shows at once and is sent up to three times; then it waits on this device for the next load.</summary>
    public async Task<bool> SetAsync(string field, JsonNode? value)
    {
        var before = fields;
        var next = (JsonObject)fields.DeepClone();
        next[field] = value?.DeepClone();
        Take(next);
        var data = core.Data(prefs.State);
        var ok = await data.SetSettingAsync(field, value?.DeepClone());
        // Two changes in a row: the answer to the first one does not undo the second.
        if (ok && data.Settings is { } saved) Take(saved);
        else if (!ok && data.Settings is { } kept && fields[field]?.ToJsonString() == value?.ToJsonString()) Take(kept);
        else if (!ok && core.Connection == CoreConnection.Online && data.Settings is null) Take(before);
        return ok;
    }

    private void Take(JsonObject next)
    {
        if (JsonNode.DeepEquals(fields, next)) return;
        fields = next;
        store.Update(s => s with { DaemonSettings = next.ToJsonString() });
        Changed?.Invoke();
    }

    private static JsonObject? Parse(string? json)
    {
        try { return json is null ? null : JsonNode.Parse(json) as JsonObject; }
        catch (System.Text.Json.JsonException) { return null; }
    }
}
