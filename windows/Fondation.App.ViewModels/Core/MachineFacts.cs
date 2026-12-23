using System.Text.Json;

namespace Fondation.App.Core;

/// <summary>What the daemon says of a thread beyond <see cref="ThreadInfo"/>.</summary>
public sealed record ThreadFacts(string Id, JsonElement Json)
{
    public string Title => Text("title") ?? "";
    public string? ProjectId => Text("project_id");
    public string? ParentId => Text("parent_thread_id");
    public string? Provider => Text("provider_instance_id");
    public string? Branch => Text("branch");
    public string? LinkOrigin => Text("link_origin");
    public string? PendingKind => Text("pending_request_kind");
    public bool Pinned => Is("pinned");
    public bool IsSideChat => Is("is_side_chat");
    public long? SnoozedUntilMs => Number("snoozed_until_ms");
    public long? SettledAtMs => Number("settled_at_ms");
    public long? ArchivedAtMs => Number("archived_at_ms");
    public uint PendingApprovals => (uint)(Number("pending_approvals") ?? 0);

    /// <summary><c>running</c>, <c>paused_usage_limit</c>... with its fields in <see cref="Run"/>.</summary>
    public string RunKind => RunText("kind") ?? "idle";
    public JsonElement? Run => Json.TryGetProperty("run_state", out var r) && r.ValueKind == JsonValueKind.Object ? r : null;

    public string? RunText(string name) => Run is { } r && r.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
    public long? RunNumber(string name) => Run is { } r && r.TryGetProperty(name, out var v) && v.TryGetInt64(out var n) ? n : null;
    public bool RunIs(string name) => Run is { } r && r.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.True;

    private string? Text(string name) => Json.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
    private long? Number(string name) => Json.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number ? v.GetInt64() : null;
    private bool Is(string name) => Json.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.True;
}

/// <summary>Who answers, and which protocol it speaks.</summary>
public sealed record MachineInfo(string Id, string Name, string Version, ushort Protocol, ushort MinProtocol);

/// <summary>
/// <c>GET /api/shell</c> as the daemon gives it, read again a moment after each change of the shell. The
/// core's ThreadView holds a title and a status only; until it holds the rest (asked for in the report)
/// pins, snoozes, branches and run states come from here. Lives on the UI thread.
/// </summary>
public sealed class MachineFacts
{
    private readonly ICoreClient core;
    private readonly TimeSpan calm;
    private Dictionary<string, ThreadFacts> threads = [];
    private bool reading, again;

    public MachineFacts(ICoreClient core, Action<Action> post, TimeSpan? calm = null)
    {
        this.core = core;
        this.calm = calm ?? TimeSpan.FromMilliseconds(250);
        core.Event += e => { if (e is CoreEvent.ShellChanged or CoreEvent.ConnectionChanged) post(() => _ = RefreshAsync()); };
    }

    public event Action? Changed;

    public MachineInfo? Machine { get; private set; }

    public IReadOnlyCollection<ThreadFacts> Threads => threads.Values;

    /// <summary>The name of a provider by its instance id: "Claude".</summary>
    public string ProviderLabel(string? id) => id is not null && providers.TryGetValue(id, out var label) ? label : id ?? "";

    private Dictionary<string, string> providers = [];

    public ThreadFacts? Thread(string? id) => id is null ? null : threads.GetValueOrDefault(id);

    /// <summary>One request at a time: a burst of changes ends in one more read.</summary>
    public async Task RefreshAsync()
    {
        if (reading) { again = true; return; }
        reading = true;
        try
        {
            do
            {
                again = false;
                if (await core.GetAsync("/api/shell") is { Json: { } json }) Take(json);
                if (threads.Values.Any(t => t.Provider is { } p && !providers.ContainsKey(p))) await ReadProviders();
                if (calm > TimeSpan.Zero) await Task.Delay(calm);
            }
            while (again);
        }
        finally { reading = false; }
    }

    private async Task ReadProviders()
    {
        if ((await core.GetAsync("/api/providers")).Json is not { ValueKind: JsonValueKind.Array } list) return;
        providers = list.EnumerateArray().Where(p => p.TryGetProperty("instance_id", out _))
            .GroupBy(p => p.GetProperty("instance_id").GetString() ?? "").ToDictionary(g => g.Key, g => g.First().TryGetProperty("label", out var l) ? l.GetString() ?? g.Key : g.Key);
        // One that the daemon does not know is not asked for again.
        foreach (var t in threads.Values) if (t.Provider is { } p) providers.TryAdd(p, p);
        Changed?.Invoke();
    }

    private void Take(JsonElement shell)
    {
        if (shell.TryGetProperty("active_threads", out var list) && list.ValueKind == JsonValueKind.Array)
        {
            threads = list.EnumerateArray().Where(t => t.TryGetProperty("id", out _)).Select(t => new ThreadFacts(t.GetProperty("id").GetString()!, t))
                .DistinctBy(t => t.Id).ToDictionary(t => t.Id);
        }
        if (shell.TryGetProperty("environment", out var e))
        {
            string Text(string name) => e.TryGetProperty(name, out var v) ? v.GetString() ?? "" : "";
            ushort Number(string name) => e.TryGetProperty(name, out var v) && v.TryGetUInt16(out var n) ? n : (ushort)0;
            Machine = new MachineInfo(Text("environment_id"), Text("name"), Text("daemon_version"), Number("protocol_version"), Number("min_protocol_version"));
        }
        Changed?.Invoke();
    }
}
