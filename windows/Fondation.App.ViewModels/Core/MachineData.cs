using System.Text.Json.Nodes;
using uniffi.fondation_client_core;

namespace Fondation.App.Core;

/// <summary>The answer of a read of the machine's store: a value, none, or no answer.</summary>
public sealed record StoreRead(bool Answered, string? Json);

/// <summary>
/// What the machine keeps for all its devices, with a copy on this one: the values of <c>/api/kv</c> and the
/// fields of <c>/api/settings</c>. A change shows at once, is tried again, and waits on the disk when the
/// machine does not answer. Never throws.
/// </summary>
public interface IMachineData
{
    /// <summary>The last value seen, a change that waits included. JSON text.</summary>
    string? Cached(string key);
    Task<StoreRead> ReadAsync(string key);
    /// <summary>False: the change waits, and goes before the next read.</summary>
    Task<bool> WriteAsync(string key, string json);
    Task<bool> RemoveAsync(string key);

    /// <summary>The settings to show, or null before the machine answered once.</summary>
    JsonObject? Settings { get; }
    Task<bool> LoadSettingsAsync();
    Task<bool> SetSettingAsync(string field, JsonNode? value);
}

/// <summary>On the rules of the core (MacSettingsSync.swift).</summary>
internal sealed class CoreMachineData(FondationClient client, DeviceState state, string machine) : IMachineData, IDisposable
{
    private readonly MachineValues values = new(client, state, machine);
    private readonly MachineSettings settings = new(client, state, machine);

    public string? Cached(string key) => Try(() => values.Cached(key), null);

    public async Task<StoreRead> ReadAsync(string key) => await TryAsync(() => values.Read(key), new MachineValue.Failed()).ConfigureAwait(true) switch
    {
        MachineValue.Value v => new(true, v.json),
        MachineValue.Absent => new(true, null),
        _ => new(false, null),
    };

    public Task<bool> WriteAsync(string key, string json) => TryAsync(() => values.Write(key, json), false);

    public Task<bool> RemoveAsync(string key) => TryAsync(() => values.Remove(key), false);

    public JsonObject? Settings => Try(settings.Current, null) is { } text ? JsonNode.Parse(text) as JsonObject : null;

    public Task<bool> LoadSettingsAsync() => TryAsync(settings.Load, false);

    public Task<bool> SetSettingAsync(string field, JsonNode? value) => TryAsync(() => settings.Set(field, value?.ToJsonString() ?? "null"), false);

    public void Dispose()
    {
        values.Dispose();
        settings.Dispose();
    }

    private static T Try<T>(Func<T> read, T otherwise)
    {
        try { return read(); }
        catch (Exception e) when (e is ObjectDisposedException or StateException) { return otherwise; }
    }

    private static async Task<T> TryAsync<T>(Func<Task<T>> run, T otherwise)
    {
        try { return await run().ConfigureAwait(true); }
        catch (Exception e) when (e is ObjectDisposedException or StateException) { return otherwise; }
    }
}

/// <summary>The same with nothing kept on the device: one try for each call.</summary>
internal sealed class PlainMachineData(ICoreClient core) : IMachineData
{
    private static readonly System.Runtime.CompilerServices.ConditionalWeakTable<ICoreClient, PlainMachineData> All = [];
    private readonly Dictionary<string, string?> seen = [];

    /// <summary>One for each client: it remembers what it saw.</summary>
    public static PlainMachineData Of(ICoreClient core) => All.GetValue(core, c => new PlainMachineData(c));

    public string? Cached(string key) => seen.GetValueOrDefault(key);

    public async Task<StoreRead> ReadAsync(string key)
    {
        var answer = await core.GetAsync("/api/kv/" + Uri.EscapeDataString(key)).ConfigureAwait(true);
        if (answer.Status != 404 && !answer.Ok) return new(false, null);
        return new(true, seen[key] = answer.Ok && answer.Body.Length > 0 ? answer.Body : null);
    }

    public async Task<bool> WriteAsync(string key, string json)
    {
        seen[key] = json;
        return await core.PutKvAsync(key, json).ConfigureAwait(true) is >= 200 and < 300;
    }

    public async Task<bool> RemoveAsync(string key)
    {
        seen[key] = null;
        return (await core.RequestAsync("DELETE", "/api/kv/" + Uri.EscapeDataString(key)).ConfigureAwait(true)).Ok;
    }

    public JsonObject? Settings { get; private set; }

    public async Task<bool> LoadSettingsAsync() => Take(await core.GetAsync("/api/settings").ConfigureAwait(true));

    public async Task<bool> SetSettingAsync(string field, JsonNode? value)
    {
        var before = Settings;
        Settings = before?.DeepClone() as JsonObject ?? [];
        Settings[field] = value?.DeepClone();
        var answer = await core.PutSettingAsync(field, value?.DeepClone()).ConfigureAwait(true);
        if (Take(answer)) return true;
        if (answer.Status != 0) Settings = before;
        return answer.Ok;
    }

    private bool Take(CoreAnswer answer)
    {
        if (!answer.Ok) return false;
        try { if (JsonNode.Parse(answer.Body) is not JsonObject read) return false; else Settings = read; }
        catch (System.Text.Json.JsonException) { return false; }
        return true;
    }
}
