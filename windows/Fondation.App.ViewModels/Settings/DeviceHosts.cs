using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using Fondation.App.Core;
using Fondation.App.Platform;
using Fondation.App.Shell;

namespace Fondation.App.Settings;

/// <summary>A place the machine takes simulators or Expo sessions from, as its store keeps it (DeviceHostW4).</summary>
public sealed record DeviceHostEntry(
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("label")] string Label = "",
    [property: JsonPropertyName("origin")] string Origin = "",
    [property: JsonPropertyName("agentToken")] string AgentToken = "",
    [property: JsonPropertyName("maxLeases")] int MaxLeases = 2,
    [property: JsonPropertyName("maxLeaseMinutes")] int MaxLeaseMinutes = 60,
    [property: JsonPropertyName("expoToken")] string ExpoToken = "",
    [property: JsonPropertyName("appId"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? AppId = null,
    [property: JsonPropertyName("maxConcurrentSessions")] int MaxConcurrentSessions = 2,
    [property: JsonPropertyName("maxSessionMinutes")] int MaxSessionMinutes = 60,
    [property: JsonPropertyName("idleMinutes")] int IdleMinutes = 10,
    [property: JsonPropertyName("enabled")] bool Enabled = true)
{
    [JsonPropertyName("id")] public string Id { get; init; } = Guid.NewGuid().ToString().ToUpperInvariant();

    [JsonIgnore] public bool IsExpo => Kind == "expo";
    [JsonIgnore] public string Title => Label.Length > 0 ? Label : IsExpo ? "Expo" : Origin;

    [JsonIgnore] public string Summary => IsExpo
        ? Texts.DevHost_ExpoSummary.Fill(("sessions", MaxConcurrentSessions == 1 ? Texts.DevHost_Session : Texts.DevHost_Sessions.Fill(("n", MaxConcurrentSessions))), ("m", MaxSessionMinutes), ("k", IdleMinutes))
        : MaxLeases == 1 ? Texts.DevHost_SimlockOne.Fill(("m", MaxLeaseMinutes)) : Texts.DevHost_SimlockMany.Fill(("n", MaxLeases), ("m", MaxLeaseMinutes));

    /// <summary>What keeps it from being saved, or null.</summary>
    public string? Problem()
    {
        static bool In(int n, int least, int most) => n >= least && n <= most;
        if (IsExpo) return In(MaxConcurrentSessions, 1, 20) && In(MaxSessionMinutes, 5, 115) && In(IdleMinutes, 1, 60) ? null : Texts.DevHost_LimitsNeeded;
        if (Label.Trim().Length == 0) return Texts.DevHost_LabelNeeded;
        if (!Uri.TryCreate(Origin.Trim(), UriKind.Absolute, out var u) || u.Scheme is not ("http" or "https") || u.Host.Length == 0 || u.PathAndQuery != "/" || u.Fragment.Length > 0) return Texts.DevHost_OriginNeeded;
        return In(MaxLeases, 1, 20) && In(MaxLeaseMinutes, 5, 480) ? null : Texts.DevHost_LimitsNeeded;
    }
}

/// <summary>
/// The device hosts of the machine. They hold tokens: they are read from the machine each time and never kept in
/// the copy on this device. Lives on the UI thread.
/// </summary>
public sealed class DeviceHostList(AppModel app)
{
    private const string Key = "deviceHosts";

    public event Action? Changed;
    public IReadOnlyList<DeviceHostEntry> List { get; private set; } = [];

    public async Task LoadAsync()
    {
        try { List = await app.Core.GetKvAsync(Key) is { } json ? JsonSerializer.Deserialize<List<DeviceHostEntry>>(json) ?? [] : []; }
        catch (JsonException) { return; }
        Changed?.Invoke();
    }

    /// <summary>In the place of the one with its id, else at the end.</summary>
    public Task PutAsync(DeviceHostEntry host) => SaveAsync(List.Any(h => h.Id == host.Id) ? [.. List.Select(h => h.Id == host.Id ? host : h)] : [.. List, host]);

    public Task RemoveAsync(string id) => SaveAsync([.. List.Where(h => h.Id != id)]);

    private async Task SaveAsync(IReadOnlyList<DeviceHostEntry> next)
    {
        var before = List;
        List = next;
        Changed?.Invoke();
        var status = await app.Core.PutKvAsync(Key, JsonSerializer.Serialize(next));
        if (status is >= 200 and < 300) return;
        List = before;
        Changed?.Invoke();
        app.Toasts.Show(ToastKind.Error, Texts.DevHost_Title, status == 0 ? Texts.Save_Unreachable : Texts.Save_Refused.Fill(("status", status)));
    }
}

/// <summary>Who an Expo token belongs to, with its projects.</summary>
public sealed record ExpoAccount(string Name, string Source, IReadOnlyList<(string Id, string Name)> Apps, string Error = "")
{
    private const string Me = "meActor { __typename ... on User { username } ... on Robot { firstName }";

    /// <summary>With a token Expo is asked; without one the program <c>eas</c> of this PC. Waits: off the UI thread.</summary>
    public static async Task<ExpoAccount> CheckAsync(string token)
    {
        if (token.Length == 0)
        {
            var said = await Task.Run(() => ConsoleProgram.Run("eas", "whoami"));
            var line = said.Output.Split('\n').Select(l => l.Trim()).LastOrDefault(l => l.Length > 0);
            return said.Ok && line is not null ? new(line, Environment.GetEnvironmentVariable("EXPO_TOKEN") is { Length: > 0 } ? "env" : "login", []) : new("", "", [], line ?? Texts.DevHost_EasFailed);
        }
        var answer = await AskAsync(token, $"{{ {Me} accounts {{ name apps(offset: 0, limit: 50) {{ id fullName }} }} }} }}");
        if (Of(answer, "data", "meActor") is not { ValueKind: JsonValueKind.Object }) answer = await AskAsync(token, $"{{ {Me} }} }}");
        if (Of(answer, "data", "meActor") is not { ValueKind: JsonValueKind.Object } me)
        {
            var error = Of(answer, "errors") is { ValueKind: JsonValueKind.Array } all && all.GetArrayLength() > 0 ? Text(all[0], "message") : "";
            return new("", "", [], error.Length > 0 ? error : Texts.DevHost_ExpoRefused);
        }
        var apps = new List<(string, string)>();
        if (Of(me, "accounts") is { ValueKind: JsonValueKind.Array } accounts)
        {
            foreach (var a in accounts.EnumerateArray())
            {
                if (Of(a, "apps") is not { ValueKind: JsonValueKind.Array } list) continue;
                apps.AddRange(list.EnumerateArray().Where(x => Text(x, "id").Length > 0).Select(x => (Text(x, "id"), Text(x, "fullName") is { Length: > 0 } n ? n : Text(x, "id"))));
            }
        }
        return new(Text(me, "username") is { Length: > 0 } user ? user : Text(me, "firstName") is { Length: > 0 } first ? first : "Expo", "settings", apps);
    }

    private static async Task<JsonElement?> AskAsync(string token, string query)
    {
        try
        {
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
            using var ask = new HttpRequestMessage(HttpMethod.Post, "https://api.expo.dev/graphql") { Content = new StringContent(JsonSerializer.Serialize(new { query }), Encoding.UTF8, "application/json") };
            ask.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var answer = await http.SendAsync(ask);
            using var doc = JsonDocument.Parse(await answer.Content.ReadAsStringAsync());
            return doc.RootElement.Clone();
        }
        catch (Exception e) when (e is HttpRequestException or TaskCanceledException or JsonException or FormatException) { return null; }
    }

    private static JsonElement? Of(JsonElement? from, params string[] path)
    {
        foreach (var p in path)
        {
            if (from is not { ValueKind: JsonValueKind.Object } o || !o.TryGetProperty(p, out var next)) return null;
            from = next;
        }
        return from;
    }

    private static string Text(JsonElement o, string key) => Of(o, key) is { ValueKind: JsonValueKind.String } s ? s.GetString()! : "";
}

/// <summary>A Mac reached over SSH for its simulators: <c>ssh://user@host:22</c> (SettingsW3Devices.swift).</summary>
public sealed record SshSource(string User, string Host, int? Port)
{
    public static SshSource? Read(string source) =>
        Uri.TryCreate(source, UriKind.Absolute, out var u) && u.Scheme == "ssh" && u.Host.Length > 0 && !u.Host.StartsWith('-') && !u.UserInfo.StartsWith('-')
            ? new(Uri.UnescapeDataString(u.UserInfo), u.Host, u.Port > 0 ? u.Port : null) : null;

    internal IReadOnlyList<string> Arguments(string identity)
    {
        List<string> a = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=accept-new"];
        if (identity.Length > 0) a.AddRange(["-i", identity, "-o", "IdentitiesOnly=yes"]);
        if (Port is { } p) a.AddRange(["-p", p.ToString()]);
        a.Add(User.Length > 0 ? $"{User}@{Host}" : Host);
        a.Add("xcrun simctl help >/dev/null && echo fondation-ok");
        return a;
    }

    /// <summary>Null when the simulators of that Mac answer; else what ssh said. Waits: off the UI thread.</summary>
    public string? Check(string identity)
    {
        var (ok, output) = ConsoleProgram.Run("ssh", [.. Arguments(identity)]);
        if (ok && output.Contains("fondation-ok", StringComparison.Ordinal)) return null;
        return output.Trim() is { Length: > 0 } said ? said : Texts.SshCheck_Exited.Fill(("status", ok ? 0 : 255));
    }
}

/// <summary>
/// What the Devices page of this device tells the machine: whether the agents may use devices, and the Macs reached
/// over SSH (DeviceAgentAccessSync, DeviceSourcesSync). Lives on the UI thread.
/// </summary>
public sealed class DeviceSync(AppModel app)
{
    public const string AccessPref = "pref.devices.agentAccess", SourcesPref = "pref.devices.sources", IdentityPref = "pref.devices.identity.";
    private const string AccessKey = "devices.agent_access", SourcesKey = "devices.sources";
    private bool read;
    private string sent = "";

    /// <summary>The machine first: its value is the one the agents have. Nothing is written before it answered.</summary>
    public async Task LoadAsync()
    {
        var answer = await app.Data.ReadAsync(AccessKey);
        if (answer.Answered)
        {
            read = true;
            var on = answer.Json != "false";
            if (app.Prefs.Bool(AccessPref) != on) app.Prefs.Set(AccessPref, on);
        }
        await PushSourcesAsync();
    }

    public async Task PushAccessAsync()
    {
        var on = app.Prefs.Bool(AccessPref);
        if (!read || app.Data.Cached(AccessKey) is var known && (known != "false") == on) return;
        await app.Data.WriteAsync(AccessKey, on ? "true" : "false");
    }

    /// <summary>A list that was never made here leaves the one of the machine alone.</summary>
    public async Task PushSourcesAsync()
    {
        if (app.Prefs.Text(SourcesPref) is not { Length: > 0 } json) return;
        string[] sources;
        try { sources = JsonSerializer.Deserialize<string[]>(json) ?? []; }
        catch (JsonException) { return; }
        var body = JsonSerializer.Serialize(sources.Select(s => new { source = s, identity = app.Prefs.Text(IdentityPref + s).Trim() is { Length: > 0 } i ? i : null }));
        if (body == sent) return;
        if (await app.Core.PutKvAsync(SourcesKey, body) is >= 200 and < 300) sent = body;
    }
}

/// <summary>A checkout of a project: the main one, or a worktree.</summary>
public sealed record Checkout(string Path, string? Branch, bool IsMain)
{
    public string Title => Branch is { Length: > 0 } b ? b : System.IO.Path.GetFileName(Path.TrimEnd('\\', '/'));
}

/// <summary>Which checkout the settings of a project speak of (SettingsCheckoutScope.swift).</summary>
public static partial class Checkouts
{
    private const string Key = "pref.settings.scopeCheckout";

    /// <summary>The path that was chosen for this project, or null: all of them.</summary>
    public static string? Chosen(Prefs prefs, string project) => prefs.Text(Key) is { Length: > 0 } t && t.Split('|', 2) is [var id, var path] && id == project ? path : null;

    public static void Choose(Prefs prefs, string project, string? path)
    {
        if (path is null) prefs.Reset(Key); else prefs.Set(Key, $"{project}|{path}");
    }

    /// <summary>Asks git. Waits: off the UI thread.</summary>
    public static IReadOnlyList<Checkout> List(string root)
    {
        var (ok, output) = ConsoleProgram.Run("git", "-C", root, "worktree", "list", "--porcelain");
        var found = ok ? Read(output) : [];
        return found.Count > 0 ? found : [new(root, null, true)];
    }

    [GeneratedRegex(@"\r?\n\r?\n")] private static partial Regex Blank();

    internal static IReadOnlyList<Checkout> Read(string porcelain)
    {
        var found = new List<Checkout>();
        foreach (var block in Blank().Split(porcelain))
        {
            var lines = block.Split('\n').Select(l => l.TrimEnd('\r')).ToList();
            if (lines.Find(l => l.StartsWith("worktree ", StringComparison.Ordinal)) is not { } path) continue;
            var branch = lines.Find(l => l.StartsWith("branch ", StringComparison.Ordinal))?[7..];
            const string Heads = "refs/heads/";
            found.Add(new(path[9..].Replace('/', '\\'), branch?.StartsWith(Heads, StringComparison.Ordinal) == true ? branch[Heads.Length..] : branch, found.Count == 0));
        }
        return found;
    }
}
