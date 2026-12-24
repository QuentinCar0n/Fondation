using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Settings;

/// <summary>The MCP servers of the machine with their sign-ins, and those of the agents of this PC. Lives on the UI thread.</summary>
public sealed class McpServersModel(AppModel app)
{
    private readonly HashSet<string> busy = [];

    public event Action? Changed;

    /// <summary>Null until the machine answered once.</summary>
    internal IReadOnlyList<McpServerGroup>? Groups { get; private set; }

    /// <summary>Null while the files of the agents are read.</summary>
    internal IReadOnlyList<AgentMcpServer>? Found { get; private set; }

    /// <summary>What went wrong last, under the list.</summary>
    public string Notice { get; private set; } = "";

    /// <summary>The folder of the user, where the agents have their files.</summary>
    public string Home { get; init; } = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    public IReadOnlyCollection<string> Names => [.. (Groups ?? []).SelectMany(g => g.servers).Select(s => s.name)];
    public IReadOnlyList<string> Agents => [.. (Found ?? []).SelectMany(s => s.agents).Distinct().Order()];

    public bool Busy(string server) => busy.Contains(server);

    public async Task LoadAsync()
    {
        var servers = await app.Core.RunAsync(Rust.McpPlan(new McpCall.Servers()));
        if (servers.Ok && Rust.McpServerGroups(servers.Body, null) is { } first)
        {
            // The states take longer: the machine may ask each server.
            Groups ??= first;
            Changed?.Invoke();
            var states = await app.Core.RunAsync(Rust.McpPlan(new McpCall.States()));
            Groups = Rust.McpServerGroups(servers.Body, states.Ok ? states.Body : null) ?? Groups;
        }
        else Groups ??= [];
        Changed?.Invoke();
    }

    public async Task ScanAsync()
    {
        Found = await Task.Run(() => Rust.AgentMcpServers([.. Rust.AgentMcpFiles().Select(f =>
        {
            try { return File.ReadAllText(Path.Combine(Home, f.path)); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
        })])).ConfigureAwait(true);
        Changed?.Invoke();
    }

    internal Task EnableAsync(McpServerRow server, bool on) => Rust.McpServerEnabledPlan(server.json, on) is { } plan ? RunAsync(server.name, plan) : Task.CompletedTask;

    internal Task SaveAsync(McpServerDraft draft) => RunAsync(draft.name, Rust.McpServerSavePlan(draft));

    public Task RemoveAsync(string server) => RunAsync(server, Rust.McpServerDeletePlan(server));

    public Task CheckAsync(string server) => BusyAsync(server, new McpCall.Check(server), "");

    public Task SignOutAsync(string server) => BusyAsync(server, new McpCall.SignOut(server), Texts.Servers_SignOutFailed.Fill(("name", server)));

    private async Task BusyAsync(string server, McpCall call, string failure)
    {
        if (!busy.Add(server)) return;
        Notice = "";
        Changed?.Invoke();
        var answer = await app.Core.RunAsync(Rust.McpPlan(call));
        busy.Remove(server);
        if (!answer.Ok) Notice = failure;
        await LoadAsync();
    }

    private async Task RunAsync(string server, CallPlan plan)
    {
        var answer = await app.Core.RunAsync(plan);
        if (!answer.Ok) app.Toasts.Show(ToastKind.Error, Texts.Servers_NotSaved.Fill(("name", server)), answer.Failure);
        await LoadAsync();
    }
}
