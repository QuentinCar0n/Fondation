using System.Text.Json;
using Fondation.App.Core;

namespace Fondation.App.Conversation;

/// <summary>An account of the machine, as its last check left it.</summary>
public sealed record ProviderState(string Id, string Label, string Driver, bool Available, string? Version, string? AuthRequired, string? Binary)
{
    /// <summary>"Not now" holds for this very state only.</summary>
    public string Signature => $"{(Available ? "true" : "false")}|{Version}|{AuthRequired}|{Binary}";
}

/// <summary>
/// The card over the timeline when the account of the thread does not answer, or answers again
/// (ProviderStatusBanner). Lives on the UI thread.
/// </summary>
public sealed class ProviderWatch
{
    private const string DismissedKey = "providerBannerDismissed.";
    private readonly AppModel app;
    private readonly HashSet<string> down = [];
    private IReadOnlyList<ProviderState> all = [];
    private long asked = -Every;

    /// <summary>The daemon checks its accounts by itself; the app asks what it found once a minute at most.</summary>
    private const long Every = 60_000;

    internal ProviderWatch(AppModel app)
    {
        this.app = app;
        app.Shell.ThreadChanged += (_, _) => { Changed?.Invoke(); _ = ReadAsync(false); };
        app.Core.Event += e =>
        {
            if (e is CoreEvent.ConnectionChanged { State: CoreConnection.Online }) app.Post(() => _ = ReadAsync(true));
        };
    }

    public event Action? Changed;

    public bool Refreshing { get; private set; }

    /// <summary>The account of the open thread that was down and answers again; null after 6 s, or once closed.</summary>
    public ProviderState? Ready { get; private set; }

    /// <summary>The account of the open thread when it does not answer, and "Not now" was not said to this state.</summary>
    public ProviderState? Down => Current is { Available: false } p && app.Prefs.Text(DismissedKey + p.Id) != p.Signature ? p : null;

    private ProviderState? Current => app.Facts.Thread(app.Shell.ThreadId)?.providerInstanceId is { } id ? all.FirstOrDefault(p => p.Id == id) : null;

    /// <summary>The ready card belongs to the account of the open thread.</summary>
    public bool ShowsReady => Ready is { } r && r.Id == Current?.Id;

    public void Dismiss(ProviderState p)
    {
        app.Prefs.Set(DismissedKey + p.Id, p.Signature);
        Changed?.Invoke();
    }

    public void CloseReady()
    {
        Ready = null;
        Changed?.Invoke();
    }

    public async Task RefreshAsync()
    {
        if (Refreshing) return;
        Refreshing = true;
        Changed?.Invoke();
        await ReadAsync(true);
        Refreshing = false;
        Changed?.Invoke();
    }

    private async Task ReadAsync(bool now)
    {
        if (app.Core.Connection != CoreConnection.Online || (!now && Environment.TickCount64 - asked < Every)) return;
        asked = Environment.TickCount64;
        if ((await app.Core.GetAsync("/api/providers")).Json is { ValueKind: JsonValueKind.Array } list) Take([.. list.EnumerateArray().Select(Read)]);
    }

    internal void Take(IReadOnlyList<ProviderState> next)
    {
        all = next;
        foreach (var p in next)
        {
            if (!p.Available) down.Add(p.Id);
            else if (down.Remove(p.Id)) Ready = p;
        }
        Changed?.Invoke();
    }

    private static ProviderState Read(JsonElement p)
    {
        string? Text(string field) => p.TryGetProperty(field, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        return new(Text("instance_id") ?? "", Text("label") ?? "", Text("driver_kind") ?? "", !p.TryGetProperty("available", out var there) || there.ValueKind != JsonValueKind.False, Text("version"), Text("auth_required"), Text("binary"));
    }
}
