using System.Text.Json;
using System.Text.Json.Nodes;
using Fondation.App.Core;
using Fondation.App.Settings;

namespace Fondation.App.Conversation;

public enum McpCardState { Asks, SignedIn, TurnedOff, Muted }

/// <summary>
/// The sign-in to an MCP server (FondationAPI+McpSignIn.swift). The daemon does it and keeps the tokens: here only the
/// address to open and the one the browser came back with pass through.
/// </summary>
public sealed class McpSignIn(ICoreClient core, Prefs prefs)
{
    private const string MutedKey = "fondation.mcp.signin.muted", DoneKey = "fondation.mcp.signin.done";
    private readonly HashSet<string> off = [];

    /// <summary>A card changes when another one of the same server is answered.</summary>
    public event Action? Changed;

    public McpCardState StateOf(string server) => Has(DoneKey, server) ? McpCardState.SignedIn : off.Contains(server) ? McpCardState.TurnedOff : Has(MutedKey, server) ? McpCardState.Muted : McpCardState.Asks;

    private bool Has(string key, string server) => prefs.Text(key).Split('\n').Contains(server);

    private void Add(string key, string server)
    {
        if (!Has(key, server)) prefs.Set(key, string.Join('\n', prefs.Text(key).Split('\n', StringSplitOptions.RemoveEmptyEntries).Append(server)));
        Changed?.Invoke();
    }

    public void Mute(string server) => Add(MutedKey, server);

    public async Task TurnOffAsync(string server)
    {
        var answer = await core.GetAsync("/api/mcp-servers");
        if (!answer.Ok) return;
        JsonObject? config;
        try { config = (JsonNode.Parse(answer.Body) as JsonArray)?.OfType<JsonObject>().FirstOrDefault(s => (string?)s["name"] == server); }
        catch (JsonException) { return; }
        if (config is null) return;
        config["enabled"] = false;
        if (!(await core.RequestAsync("POST", "/api/mcp-servers", config.ToJsonString())).Ok) return;
        off.Add(server);
        Changed?.Invoke();
    }

    /// <summary>The page to approve on, or what went wrong.</summary>
    public async Task<(Uri? Page, string Problem)> StartAsync(string server)
    {
        var (json, problem) = await PostAsync("/api/mcp-oauth/sign-in/start", new { server });
        if (problem.Length > 0) return (null, problem);
        var page = json is { } j && j.TryGetProperty("authorization_url", out var raw) && Uri.TryCreate(raw.GetString(), UriKind.Absolute, out var url) && url.Scheme is "https" or "http" ? new Uri(j.GetProperty("authorization_url").GetString()!) : null;
        return page is null ? (null, Texts.Mcp_NoWay.Fill(("server", server))) : (page, "");
    }

    /// <summary>"" once signed in.</summary>
    public async Task<string> FinishAsync(string server, string address)
    {
        var (_, problem) = await PostAsync("/api/mcp-oauth/sign-in/complete", new { server, callback_url = address.Trim() });
        if (problem.Length == 0) Add(DoneKey, server);
        return problem;
    }

    private async Task<(JsonElement? Json, string Problem)> PostAsync(string path, object body)
    {
        using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        var answer = await core.PostAsync(path, body, stop.Token);
        if (answer.Status == 0) return (null, Texts.Mcp_NotReached);
        if (answer.Ok) return (answer.Json, "");
        try
        {
            using var json = JsonDocument.Parse(answer.Body);
            if (json.RootElement.ValueKind == JsonValueKind.Object && json.RootElement.TryGetProperty("detail", out var why) && why.GetString() is { Length: > 0 } text) return (null, text);
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException) { }
        return (null, Texts.Mcp_Wrong);
    }
}
