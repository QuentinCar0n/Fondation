using System.Diagnostics;
using System.Text.Json;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Notices;

/// <summary>
/// Toasts about the daemon: a provider that was updated since the last start (ProviderUpdateToasts.swift), requests
/// that take too long (SlowRequestWatch). The words are the core's (<c>notices/daemon_toasts</c>).
/// </summary>
public sealed class DaemonToasts(AppModel app, ProviderBook providers, Func<bool> inFront)
{
    private const string VersionsKey = "fondation.providerVersions";
    private static readonly TimeSpan First = TimeSpan.FromSeconds(3), Every = TimeSpan.FromSeconds(20);
    private Toast? slow, busy;
    private bool told;

    /// <summary>From here a request is slow, and past this it is given up (<c>FONDATION_SLOW_MS</c>, <c>FONDATION_BUSY_TIMEOUT_S</c> in a debug build).</summary>
    public uint SlowMs { get; init; } = Number("FONDATION_SLOW_MS", 2_000);
    public uint BusyMs { get; init; } = Number("FONDATION_BUSY_TIMEOUT_S", 10) * 1_000;

    private static uint Number(string name, uint otherwise) => uint.TryParse(Environment.GetEnvironmentVariable(name), out var n) ? n : otherwise;

    public void Start(CancellationToken stop)
    {
        providers.Changed += TellUpdates;
        if (providers.Loaded) TellUpdates();
        _ = WatchAsync(stop);
    }

    /// <summary>Once for each start of the app, when the daemon gave its list.</summary>
    private void TellUpdates()
    {
        if (told || !providers.Loaded || providers.List.Count == 0) return;
        told = true;
        providers.Changed -= TellUpdates;
        Dictionary<string, string> before;
        var simulated = Environment.GetEnvironmentVariable("FONDATION_PROVIDER_VERSIONS_BEFORE");
        try
        {
            before = simulated is null ? JsonSerializer.Deserialize<Dictionary<string, string>>(app.Prefs.Text(VersionsKey)) ?? []
                : simulated.Split(',').Select(p => p.Split('=', 2)).Where(p => p.Length == 2).ToDictionary(p => p[0], p => p[1]);
        }
        catch (JsonException) { before = []; }
        var news = Rust.ProviderReleases([.. providers.List.Select(p => new ProviderRelease(p.instanceId, p.label, p.version, p.available))], before);
        foreach (var t in news.toasts) app.Toasts.Show(t.failed ? ToastKind.Error : ToastKind.Success, t.title, t.detail);
        if (simulated is null) app.Prefs.Set(VersionsKey, JsonSerializer.Serialize(news.versions));
    }

    private async Task WatchAsync(CancellationToken stop)
    {
        try
        {
            await Task.Delay(First, stop);
            while (true)
            {
                // Behind other windows nobody sees the toast.
                if (inFront() && app.Core.Connection == CoreConnection.Online) await ProbeAsync();
                await Task.Delay(Every, stop);
            }
        }
        catch (OperationCanceledException) { }
    }

    internal async Task ProbeAsync()
    {
        var probes = new List<ProbeTime>();
        foreach (var path in new[] { "api/health", "api/shell" })
        {
            using var limit = new CancellationTokenSource(TimeSpan.FromMilliseconds(BusyMs));
            var clock = Stopwatch.StartNew();
            var answer = await app.Core.GetAsync("/" + path, limit.Token);
            probes.Add(new(path, (uint)clock.ElapsedMilliseconds, answer.Status == 0 && limit.IsCancellationRequested));
        }
        Show(Rust.SlowRequests(probes, Host(), SlowMs, BusyMs));
    }

    /// <summary>The name of this PC, or the address of another machine.</summary>
    private string Host() => app.Core.BaseUrl is { IsLoopback: false } u ? u.Host : Environment.MachineName is { Length: > 0 } name ? name : Texts.Slow_ThisPc;

    internal void Show(SlowRequests now)
    {
        bool Shown(Toast? t) => t is not null && app.Toasts.Toasts.Contains(t);
        if (now.busy is { } b)
        {
            if (!Shown(busy)) busy = app.Toasts.Show(ToastKind.Warning, b.title, b.detail, details: now.requests);
        }
        else if (busy is not null) { app.Toasts.Close(busy); busy = null; }

        if (now.slow is not { } s)
        {
            if (slow is not null) app.Toasts.Close(slow);
            slow = null;
        }
        // The same toast, with the requests of now.
        else if (Shown(slow)) slow!.Details = now.requests;
        else slow = app.Toasts.Show(ToastKind.Warning, s.title, s.detail, details: now.requests, stays: true);
    }
}
