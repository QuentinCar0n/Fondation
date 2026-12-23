using System.Text.Json;
using uniffi.fondation_client_core;

namespace Fondation.App.Core;

/// <summary>
/// The threads and the machine as the last shell describes them, by id, with the names of the providers.
/// Lives on the UI thread.
/// </summary>
public sealed class MachineFacts
{
    private readonly ICoreClient core;
    private Dictionary<string, ThreadView> threads = [];
    private readonly Dictionary<string, string> providers = [];

    public MachineFacts(ICoreClient core, Action<Action> post)
    {
        this.core = core;
        core.Event += e => { if (e is CoreEvent.ShellChanged or CoreEvent.ConnectionChanged) post(Take); };
        Take();
    }

    public event Action? Changed;

    public MachineInfo? Machine { get; private set; }

    internal IReadOnlyCollection<ThreadView> Threads => threads.Values;

    internal ThreadView? Thread(string? id) => id is null ? null : threads.GetValueOrDefault(id);

    /// <summary>The name of a provider by its instance id: "Claude".</summary>
    public string ProviderLabel(string id) => providers.GetValueOrDefault(id) is { Length: > 0 } label ? label : id;

    public Task RefreshAsync() => core.RefreshAsync();

    private void Take()
    {
        threads = (core.Shell?.Threads ?? []).DistinctBy(t => t.Id).ToDictionary(t => t.Id, t => t.Full);
        Machine = core.Shell?.Machine;
        Changed?.Invoke();
        var unknown = threads.Values.Select(t => t.providerInstanceId).Where(p => p.Length > 0 && !providers.ContainsKey(p)).Distinct().ToList();
        if (unknown.Count == 0 || core.Connection != CoreConnection.Online) return;
        // One the daemon does not know either is not asked for again.
        foreach (var p in unknown) providers[p] = "";
        _ = ReadProviders();
    }

    private async Task ReadProviders()
    {
        if ((await core.GetAsync("/api/providers")).Json is not { ValueKind: JsonValueKind.Array } list) return;
        foreach (var p in list.EnumerateArray())
        {
            if (p.TryGetProperty("instance_id", out var id) && p.TryGetProperty("label", out var label)) providers[id.GetString() ?? ""] = label.GetString() ?? "";
        }
        Changed?.Invoke();
    }
}
