using Fondation.App.Core;
using Fondation.App.Daemon;

namespace Fondation.App.Shell;

public enum LinkPhase { Connecting, Connected, Reconnecting, Unavailable }

/// <summary>How the app stands with its daemon, in words for the sidebar banner.</summary>
public sealed record Link(LinkPhase Phase, string Detail);

/// <summary>
/// Keeps the core attached to the daemon of this PC for as long as the app runs: finds or starts it,
/// attaches with the local token, and does both again when the daemon ends, moves to another port or
/// stays silent. A daemon that keeps failing is tried again after 1, 2, 4... 30 s, 8 times, then only
/// when the user asks.
/// </summary>
public sealed class AppSession(ICoreClient core, DaemonSupervisor supervisor, Action<string> log) : IDisposable
{
    private const int MaxFailures = 8;
    private readonly CancellationTokenSource stop = new();
    private volatile TaskCompletionSource wake = New();
    private bool everOnline;
    private Task? loop;

    /// <summary>The core retries alone; past this time without it online, the daemon is looked for again.</summary>
    public TimeSpan LostAfter { get; init; } = TimeSpan.FromSeconds(5);

    /// <summary>A daemon that stayed up this long was healthy: the next failure counts from zero.</summary>
    public TimeSpan StableAfter { get; init; } = TimeSpan.FromSeconds(60);

    /// <summary>The first delay between tries, doubled each time up to 30 times itself.</summary>
    public TimeSpan RetryUnit { get; init; } = TimeSpan.FromSeconds(1);

    public DaemonSupervisor Supervisor => supervisor;

    /// <summary>Raised on any thread when <see cref="Link"/> may have changed.</summary>
    public event Action? LinkChanged;

    public Link Link
    {
        get
        {
            if (core.Connection == CoreConnection.Online) return new Link(LinkPhase.Connected, "");
            if (core.Connection == CoreConnection.Incompatible)
            {
                return new Link(LinkPhase.Unavailable, "This app and the daemon are of versions that do not work together. Update both.");
            }
            var s = supervisor.Status;
            if (s.State is DaemonState.Busy or DaemonState.Failed or DaemonState.NotFound) return new Link(LinkPhase.Unavailable, s.Detail);
            return everOnline ? new Link(LinkPhase.Reconnecting, "The daemon does not answer") : new Link(LinkPhase.Connecting, s.Detail);
        }
    }

    public void Start()
    {
        supervisor.StatusChanged += _ => LinkChanged?.Invoke();
        supervisor.OwnedExited += Wake;
        core.Event += e =>
        {
            if (e is not CoreEvent.ConnectionChanged c) return;
            if (c.State == CoreConnection.Online) everOnline = true;
            LinkChanged?.Invoke();
        };
        loop = Task.Run(LoopAsync);
    }

    private volatile bool paused;

    /// <summary>"Disconnect server": the app stops following its daemon until <see cref="Retry"/>.</summary>
    public void Disconnect()
    {
        paused = true;
        core.Disconnect();
        Wake();
    }

    /// <summary>Looks for the daemon now (the Retry button).</summary>
    public void Retry()
    {
        paused = false;
        retryAsked = true;
        Wake();
    }

    /// <summary>The logon task on or off, then the daemon is looked for again. "" when it is done.</summary>
    public async Task<string> KeepReachableAsync(bool on)
    {
        var problem = await supervisor.KeepReachableAsync(on).ConfigureAwait(false);
        Retry();
        return problem;
    }

    private volatile bool retryAsked;

    public void Dispose()
    {
        stop.Cancel();
        Wake();
        supervisor.Shutdown();
        core.Dispose();
    }

    private async Task LoopAsync()
    {
        var failures = 0;
        while (!stop.IsCancellationRequested)
        {
            wake = New();
            var endpoint = await supervisor.EnsureAsync().ConfigureAwait(false);
            if (stop.IsCancellationRequested)
            {
                // Quit while the daemon was starting: Dispose came before there was one to end.
                supervisor.Shutdown();
                return;
            }
            if (endpoint is not null)
            {
                var from = Environment.TickCount64;
                try { await core.ConnectLocalAsync(endpoint.BaseUrl, endpoint.ApiToken).ConfigureAwait(false); }
                catch (Exception e) when (e is not OutOfMemoryException)
                {
                    // Still attached: the core tries again by itself, and the wait below sees it if it cannot.
                    log($"first load failed: {e.GetType().Name}");
                }
                await LostAsync().ConfigureAwait(false);
                if (Environment.TickCount64 - from >= StableAfter.TotalMilliseconds) failures = 0;
            }
            if (stop.IsCancellationRequested) return;
            LinkChanged?.Invoke();
            if (!retryAsked)
            {
                // Nothing to start, or too many tries: only the user can change that.
                var again = !paused && supervisor.Status.State != DaemonState.NotFound && failures < MaxFailures;
                var delay = again ? RetryUnit * Math.Min(30, 1 << failures) : Timeout.InfiniteTimeSpan;
                failures++;
                // The end of the daemon is known: a new signal is Retry, or quitting.
                wake = New();
                if (!retryAsked) await Task.WhenAny(wake.Task, Task.Delay(delay, stop.Token)).ConfigureAwait(false);
            }
            if (retryAsked) failures = 0;
            retryAsked = false;
        }
    }

    /// <summary>Returns when the daemon must be looked for again.</summary>
    private async Task LostAsync()
    {
        var offlineFrom = Environment.TickCount64;
        while (!stop.IsCancellationRequested)
        {
            var state = core.Connection;
            // The same versions would meet again: only Retry ends this.
            if (state is CoreConnection.Online or CoreConnection.Incompatible) offlineFrom = Environment.TickCount64;
            if (Environment.TickCount64 - offlineFrom >= LostAfter.TotalMilliseconds)
            {
                log("the daemon is lost");
                return;
            }
            if (await Task.WhenAny(wake.Task, Task.Delay(250)).ConfigureAwait(false) == wake.Task) return;
        }
    }

    private void Wake() => wake.TrySetResult();

    private static TaskCompletionSource New() => new(TaskCreationOptions.RunContinuationsAsynchronously);
}
