using Fondation.App.Core;
using Fondation.App.Settings;
using uniffi.fondation_client_core;

namespace Fondation.App.Conversation;

/// <summary>
/// The sign-ins to the MCP servers that a thread asks for. The rules, the words and the calls are the core's
/// (<c>logic/mcp</c>); the daemon does the sign-in and keeps the tokens. Lives on the UI thread.
/// </summary>
public sealed class McpSignIn(ICoreClient core, Prefs prefs)
{
    private readonly HashSet<string> off = [];

    /// <summary>A card changes when another one of the same server is answered.</summary>
    public event Action? Changed;

    internal McpNotice Of(string server, string? summary) => Rust.McpNotice(prefs.State, server, summary, null, off.Contains(server));

    public void Mute(string server)
    {
        Rust.MuteMcpSignIn(prefs.State, server);
        Changed?.Invoke();
    }

    public async Task TurnOffAsync(string server)
    {
        var servers = await RunAsync(Rust.McpPlan(new McpCall.Servers()));
        if (!servers.Ok || Rust.McpTurnOffPlan(servers.Body, server) is not { } plan || !(await RunAsync(plan)).Ok) return;
        off.Add(server);
        Changed?.Invoke();
    }

    /// <summary>Asks the daemon for the page to approve on; the sheet then has it, or says what went wrong.</summary>
    internal async Task StartAsync(McpSignInSheet sheet)
    {
        if (sheet.Start() is not { } plan) return;
        var answer = await RunAsync(plan);
        sheet.Started((ushort)answer.Status, answer.Body);
    }

    /// <summary>True once signed in.</summary>
    internal async Task<bool> FinishAsync(McpSignInSheet sheet, string server, string address)
    {
        if (sheet.Finish(address) is not { } plan) return false;
        var answer = await RunAsync(plan);
        if (!sheet.Finished((ushort)answer.Status, answer.Body)) return false;
        Rust.MarkMcpSignedIn(prefs.State, server);
        Changed?.Invoke();
        return true;
    }

    private async Task<CoreAnswer> RunAsync(CallPlan plan)
    {
        using var stop = new CancellationTokenSource(TimeSpan.FromMilliseconds(plan.timeoutMs));
        var query = plan.query.Count == 0 ? "" : "?" + string.Join('&', plan.query.Select(q => $"{q.name}={Uri.EscapeDataString(q.value)}"));
        return await core.RequestAsync(plan.method.ToString().ToUpperInvariant(), plan.path + query, plan.body, stop.Token);
    }
}
