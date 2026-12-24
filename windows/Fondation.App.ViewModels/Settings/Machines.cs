using System.Text.Json;
using System.Text.Json.Serialization;
using Fondation.App.Core;

namespace Fondation.App.Settings;

/// <summary>A machine this one is linked with (<c>/api/peers</c>).</summary>
public sealed record PeerMachine(string Id, string Name, string Endpoint, string Status)
{
    public bool Connected => Status == "connected";
    public bool Paired => Status == "paired";
    public string Route => Rust.EnvironmentRouteLabel(Endpoint);
}

/// <summary>The name, the icon and the pin a machine has on this device only (EnvPrefs).</summary>
public sealed class MachineLook(Prefs prefs, string id)
{
    public string NameKey => "pref.envName." + id;
    public string IconKey => "pref.envIcon." + id;
    public string PinKey => "pref.envPinned." + id;
    public string EnabledKey => $"pref.env.{id}.enabled";

    public string Name(string fallback) => prefs.Text(NameKey) is { Length: > 0 } own ? own : fallback;

    /// <summary>The name it has already gives the own one back.</summary>
    public void Rename(string name, string fallback)
    {
        name = name.Trim();
        if (name.Length == 0 || name == fallback) prefs.Reset(NameKey); else prefs.Set(NameKey, name);
    }

    public string Icon => prefs.Text(IconKey) is { Length: > 0 } icon ? icon : "laptop";
    public bool Pinned => prefs.Bool(PinKey);
    public bool Enabled => prefs.Bool(EnabledKey);
    /// <summary>A setting of any machine changed.</summary>
    public static bool Concerns(string key) => new[] { "pref.envName.", "pref.envIcon.", "pref.envPinned.", "pref.env." }.Any(p => key.StartsWith(p, StringComparison.Ordinal));
}

/// <summary>The linked machines, and how to add one. Lives on the UI thread.</summary>
public sealed class LinkedMachines(AppModel app)
{
    public event Action? Changed;
    public IReadOnlyList<PeerMachine> List { get; private set; } = [];

    /// <summary>What the machine gives of its pairing: the link, the code. Null before it answered.</summary>
    public JsonElement? Pairing { get; private set; }

    /// <summary>The addresses it can be reached at, Tailscale included.</summary>
    public IReadOnlyList<string> Routes { get; private set; } = [];
    public bool Loaded { get; private set; }

    public async Task LoadAsync()
    {
        var peers = await app.Core.GetAsync("/api/peers");
        if (peers.Json is { ValueKind: JsonValueKind.Array } list) List = [.. list.EnumerateArray().Select(p => new PeerMachine(Text(p, "environment_id"), Text(p, "name"), Text(p, "endpoint"), Text(p, "status")))];
        if ((await app.Core.GetAsync("/api/pair")).Json is { ValueKind: JsonValueKind.Object } pair) Pairing = pair;
        if ((await app.Core.GetAsync("/api/shell")).Json is { ValueKind: JsonValueKind.Object } shell && shell.TryGetProperty("environment", out var here) && here.ValueKind == JsonValueKind.Object)
        {
            var found = here.TryGetProperty("routes", out var all) && all.ValueKind == JsonValueKind.Array ? all.EnumerateArray().Where(r => r.ValueKind == JsonValueKind.String).Select(r => r.GetString()!).Where(r => r.StartsWith("http", StringComparison.Ordinal)) : [];
            if (Text(here, "tailscale_ip") is { Length: > 0 } ip) found = found.Append($"http://{ip}:{app.Core.BaseUrl?.Port ?? 7433}");
            Routes = [.. found.Distinct()];
        }
        Loaded = true;
        Changed?.Invoke();
    }

    private static string Text(JsonElement o, string key) => o.ValueKind == JsonValueKind.Object && o.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()! : "";

    public async Task RemoveAsync(params string[] ids)
    {
        foreach (var id in ids) await app.Core.RequestAsync("DELETE", "/api/peers/" + Uri.EscapeDataString(id));
        await LoadAsync();
    }

    /// <summary>The link behind an address and a code read on the other machine; null when it does not give one.</summary>
    public static async Task<string?> RedeemAsync(string host, string code)
    {
        var address = host.StartsWith("http://", StringComparison.OrdinalIgnoreCase) || host.StartsWith("https://", StringComparison.OrdinalIgnoreCase) ? host : "http://" + host;
        if (!Uri.TryCreate(address.TrimEnd('/') + "/api/pair/redeem?code=" + Uri.EscapeDataString(code), UriKind.Absolute, out var url)) return null;
        try
        {
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
            using var answer = await http.GetAsync(url);
            if ((int)answer.StatusCode != 200) return null;
            using var doc = JsonDocument.Parse(await answer.Content.ReadAsStringAsync());
            return Text(doc.RootElement, "uri") is { Length: > 0 } uri ? uri : null;
        }
        catch (Exception e) when (e is HttpRequestException or TaskCanceledException or JsonException) { return null; }
    }

    /// <summary>How long to wait between two questions, and in all, while the other machine is asked to approve.</summary>
    public TimeSpan Pause { get; init; } = TimeSpan.FromSeconds(3);
    public TimeSpan Limit { get; init; } = TimeSpan.FromMinutes(5);

    /// <summary>Links the machine of a pairing link. Null: done; else what to tell.</summary>
    public async Task<string?> AddAsync(string link, CancellationToken stop = default)
    {
        if (!Uri.TryCreate(link.Trim(), UriKind.Absolute, out var uri) || uri.Scheme != "fondation") return Texts.Env_AddEmpty;
        var query = uri.Query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries).Select(p => p.Split('=', 2)).Where(p => p.Length == 2)
            .GroupBy(p => p[0]).ToDictionary(g => g.Key, g => Uri.UnescapeDataString(g.First()[1].Replace('+', ' ')));
        if (!query.TryGetValue("env", out var id) || !query.TryGetValue("endpoint", out var endpoint) || id.Length == 0 || endpoint.Length == 0) return Texts.Env_AddFailed;
        var body = new Dictionary<string, object>
        {
            ["environment_id"] = id, ["name"] = query.GetValueOrDefault("name") is { Length: > 0 } name ? name : Uri.TryCreate(endpoint, UriKind.Absolute, out var at) && at.Host.Length > 0 ? at.Host : id,
            ["endpoint"] = endpoint, ["host_pubkey_b64"] = query.GetValueOrDefault("pk", ""), ["status"] = "paired", ["linked_at_ms"] = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
        };
        if (uri.Fragment.TrimStart('#') is { Length: > 0 } secret) body["pairing_secret"] = Uri.UnescapeDataString(secret);
        var end = DateTime.UtcNow + Limit;
        while (true)
        {
            var answer = await app.Core.PostAsync("/api/peers", body, stop);
            var o = answer.Json ?? default;
            // The other machine asks its user first.
            if (answer.Status == 202 && Text(o, "request_id") is { Length: > 0 } request && DateTime.UtcNow < end && !stop.IsCancellationRequested)
            {
                body["request_id"] = request;
                try { await Task.Delay(Pause, stop); }
                catch (OperationCanceledException) { return Texts.Env_AddLate; }
                continue;
            }
            await LoadAsync();
            if (answer.Status == 202) return Texts.Env_AddLate;
            if (!answer.Ok) return Texts.Env_AddRefused;
            return Text(o, "credential") == "refused" ? Text(o, "detail") is { Length: > 0 } detail ? detail : Texts.Env_AddRefused : null;
        }
    }

    /// <summary>The names of <c>~/.ssh/config</c>, without those that stand for several hosts.</summary>
    public static IReadOnlyList<string> SshHosts(string home)
    {
        try
        {
            return [.. File.ReadLines(Path.Combine(home, ".ssh", "config")).Select(l => l.Trim()).Where(l => l.StartsWith("host ", StringComparison.OrdinalIgnoreCase))
                .SelectMany(l => l[5..].Split([' ', '\t'], StringSplitOptions.RemoveEmptyEntries)).Where(h => !h.Contains('*') && !h.Contains('?') && !h.StartsWith('!')).Distinct()];
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return []; }
    }
}

/// <summary>Weights and rights of the machines, kept on this device as JSON maps by machine (SettingsPagesSystem.swift).</summary>
public static class MachineRules
{
    public const string Balance = "pref.env.loadBalancing", Weights = "pref.env.loadWeights", Routing = "pref.env.prRouting";

    /// <summary>100 Prefer, 50 Normal, 25 Less often, 0 Manual only: an old weight goes to the nearest.</summary>
    public static int Weight(Prefs prefs, string id) => Map<int>(prefs, Weights).TryGetValue(id, out var w) ? w switch { 50 => 50, <= 0 => 0, < 50 => 25, _ => 100 } : 50;

    public static void SetWeight(Prefs prefs, string id, int weight) => Put(prefs, Weights, id, weight, 50);

    /// <summary><c>off</c>, <c>read</c> or <c>read-write</c>.</summary>
    public static string Right(Prefs prefs, string id) => Map<string>(prefs, Routing).GetValueOrDefault(id) is "read" or "read-write" ? Map<string>(prefs, Routing)[id] : "off";

    public static void SetRight(Prefs prefs, string id, string right) => Put(prefs, Routing, id, right, "off");

    private static Dictionary<string, T> Map<T>(Prefs prefs, string key)
    {
        try { return JsonSerializer.Deserialize<Dictionary<string, T>>(prefs.Text(key) is { Length: > 0 } t ? t : "{}") ?? []; }
        catch (JsonException) { return []; }
    }

    private static void Put<T>(Prefs prefs, string key, string id, T value, T usual)
    {
        var map = Map<T>(prefs, key);
        if (Equals(value, usual)) map.Remove(id); else map[id] = value;
        prefs.Set(key, JsonSerializer.Serialize(map));
    }
}

/// <summary>What another program needs to use this machine: the block of its MCP settings.</summary>
public static class McpSnippet
{
    private static readonly JsonSerializerOptions Pretty = new() { WriteIndented = true, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull };

    public static string Of(string url) => JsonSerializer.Serialize(new { mcpServers = new { fondation = new { type = "http", url } } }, Pretty).Replace("\r\n", "\n");
}
