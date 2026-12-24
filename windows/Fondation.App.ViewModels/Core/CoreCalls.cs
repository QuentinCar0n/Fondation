using System.Text.Json;
using System.Text.Json.Nodes;

namespace Fondation.App.Core;

/// <summary>Bytes the daemon gave. 0: no answer. <paramref name="ETag"/>: "" when it has none.</summary>
public sealed record BytesAnswer(int Status, byte[]? Data, string ETag);

/// <summary>The answer of a route of the daemon. Status 0: no answer.</summary>
public sealed record CoreAnswer(int Status, string Body)
{
    public static readonly CoreAnswer None = new(0, "");

    public bool Ok => Status is >= 200 and < 300;

    /// <summary>The headers the core lets through, their names in lower case: <c>x-fondation-*</c>, <c>etag</c>...</summary>
    public IReadOnlyDictionary<string, string> Headers { get; init; } = new Dictionary<string, string>();

    /// <summary>The JSON of a good answer, or null.</summary>
    public JsonElement? Json
    {
        get
        {
            if (!Ok) return null;
            try { return JsonDocument.Parse(Body).RootElement.Clone(); }
            catch (JsonException) { return null; }
        }
    }

    /// <summary>What to tell the user: the daemon's own words, or that it did not answer.</summary>
    public string Failure => Status == 0 ? Texts.Move_NoAnswer : Rust.DispatchFailureText((ushort)Status, Body) ?? Texts.Move_NoAnswer;
}

/// <summary>The routes that several areas call.</summary>
public static class CoreCalls
{
    public static Task<CoreAnswer> GetAsync(this ICoreClient core, string path, CancellationToken stop = default) =>
        core.RequestAsync("GET", path, null, stop);

    public static Task<CoreAnswer> PostAsync(this ICoreClient core, string path, object? body = null, CancellationToken stop = default) =>
        core.RequestAsync("POST", path, JsonSerializer.Serialize(body ?? new { }), stop);

    /// <summary>A command of the orchestrator: <c>new { type = "settle_thread", thread_id, settled = true }</c>.</summary>
    public static Task<CoreAnswer> DispatchAsync(this ICoreClient core, object command) =>
        core.PostAsync("/api/dispatch", new { idempotency_key = "k_" + Guid.NewGuid(), command });

    /// <summary>The same for a command the core wrote.</summary>
    public static Task<CoreAnswer> DispatchJsonAsync(this ICoreClient core, string command) =>
        core.RequestAsync("POST", "/api/dispatch", $"{{\"idempotency_key\":\"k_{Guid.NewGuid()}\",\"command\":{command}}}");

    /// <summary>A value of the daemon's store as JSON text, or null.</summary>
    public static async Task<string?> GetKvAsync(this ICoreClient core, string key)
    {
        var answer = await core.GetAsync(KvPath(key)).ConfigureAwait(true);
        return answer.Ok && answer.Body.Length > 0 && answer.Body != "null" ? answer.Body : null;
    }

    public static async Task<int> PutKvAsync(this ICoreClient core, string key, string json) =>
        (await core.RequestAsync("PUT", KvPath(key), json).ConfigureAwait(true)).Status;

    /// <summary>One field of the settings of the daemon; the others keep their value.</summary>
    public static Task<CoreAnswer> PutSettingAsync(this ICoreClient core, string field, JsonNode? value) =>
        core.RequestAsync("PUT", "/api/settings", new JsonObject { [field] = value }.ToJsonString());

    /// <summary>A call the core prepared: its route, its body, the time it may take.</summary>
    internal static async Task<CoreAnswer> RunAsync(this ICoreClient core, uniffi.fondation_client_core.CallPlan plan)
    {
        using var stop = new CancellationTokenSource(TimeSpan.FromMilliseconds(plan.timeoutMs));
        var query = plan.query.Count == 0 ? "" : "?" + string.Join('&', plan.query.Select(q => $"{q.name}={Uri.EscapeDataString(q.value)}"));
        return await core.RequestAsync(plan.method.ToString().ToUpperInvariant(), plan.path + query, plan.body, TimeSpan.FromMilliseconds(plan.timeoutMs), stop.Token).ConfigureAwait(true);
    }

    private static string KvPath(string key) => "/api/kv/" + Uri.EscapeDataString(key);
}
