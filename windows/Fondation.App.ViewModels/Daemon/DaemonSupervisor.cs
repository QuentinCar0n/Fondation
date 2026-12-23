using System.Diagnostics;

namespace Fondation.App.Daemon;

/// <summary>
/// Finds, starts and watches the daemon of this PC, as DaemonLauncher.swift does on the Mac:
/// <list type="number">
/// <item><c>FONDATION_DAEMON_URL</c> names a daemon: it is used as it is, with the token of
/// <c>FONDATION_DAEMON_TOKEN_FILE</c> or of <c>FONDATION_DAEMON_DATA_DIR</c>, or none.</item>
/// <item>A daemon that owns the data folder is adopted, never doubled. Slow is waited for.</item>
/// <item>The logon task of this account is installed: it owns the daemon, so the task is started.</item>
/// <item>Else fondationd.exe beside the app is started, through its launcher when it is there (the
/// launcher restarts a daemon that crashes, and ends all it started when it ends).</item>
/// </list>
/// <c>FONDATION_DAEMON_DATA_DIR</c> alone gives another data folder (development, tests); the logon
/// task is then left alone. The local machine needs no pairing: the endpoint carries the API token
/// of the data folder, read only once what listens is proven to be the daemon of that folder.
/// </summary>
public sealed class DaemonSupervisor(IDaemonHost host, Func<int?> savedPort, Action<int> savePort, Action<string> log)
{
    /// <summary>The port of <c>fondationd service install</c>.</summary>
    public const int PreferredPort = 7433;
    private const int ExitDataDirLocked = 75;
    private const int ExitDataDirNotPrivate = 77;

    private readonly object gate = new();
    private Task<DaemonEndpoint?>? running;
    private IDaemonProcess? owned;

    /// <summary>How long a daemon that listens may take to answer.</summary>
    public TimeSpan AnswerLimit { get; init; } = TimeSpan.FromSeconds(12);

    /// <summary>How long a daemon being started may take (a long migration, a cold disk).</summary>
    public TimeSpan StartLimit { get; init; } = TimeSpan.FromSeconds(60);

    public TimeSpan PollEvery { get; init; } = TimeSpan.FromMilliseconds(150);

    public DaemonStatus Status { get; private set; } = new(DaemonState.Starting, "Starting fondationd");

    /// <summary>The folder of the daemon in use, for the settings page and for messages.</summary>
    public string DataDirectory { get; private set; } = DaemonFolder.DefaultPath;

    /// <summary>Raised on any thread.</summary>
    public event Action<DaemonStatus>? StatusChanged;

    /// <summary>The daemon the app started ended by itself (raised on any thread).</summary>
    public event Action? OwnedExited;

    /// <summary>
    /// The daemon of this PC, started when none runs; null when that failed (<see cref="Status"/>
    /// says why). Callers at the same time share one attempt.
    /// </summary>
    public Task<DaemonEndpoint?> EnsureAsync()
    {
        lock (gate)
        {
            if (running is { IsCompleted: false }) return running;
            return running = Task.Run(EnsureCoreAsync);
        }
    }

    /// <summary>Ends the daemon the app started, when the app quits. One it found stays.</summary>
    public void Shutdown()
    {
        if (Interlocked.Exchange(ref owned, null) is { HasExited: false } p) p.Kill();
    }

    /// <summary>The daemon runs from the logon on, also without the app: the logon task is there (KeepReachableAgent).</summary>
    public bool IsKeptReachable => Text("FONDATION_DAEMON_DATA_DIR") is null && host.FindTask() is not null;

    /// <summary>False in a development folder or without the daemon beside the app: there is nothing to install.</summary>
    public bool CanKeepReachable => Text("FONDATION_DAEMON_URL") is null && Text("FONDATION_DAEMON_DATA_DIR") is null && LocateDaemon() is not null;

    /// <summary>
    /// Makes or removes the logon task, with the same port and folder. The daemon of the app ends first: two
    /// cannot hold one folder. "" when it is done, else why not. The caller then looks for the daemon again.
    /// </summary>
    public async Task<string> KeepReachableAsync(bool on)
    {
        if (!CanKeepReachable || LocateDaemon() is not { } program) return "Available in the installed Fondation app only.";
        if (IsKeptReachable == on) return "";
        var port = savedPort() ?? PreferredPort;
        Shutdown();
        var folder = new DaemonFolder(DataDirectory);
        for (var i = 0; on && i < 40 && folder.IsLocked; i++) await Task.Delay(125).ConfigureAwait(false);
        var (code, output) = await Task.Run(() => on
            ? host.Service(program, "install", "--port", port.ToString(), "--data-dir", DataDirectory)
            : host.Service(program, "uninstall")).ConfigureAwait(false);
        log($"logon task {(on ? "install" : "uninstall")}: {code}");
        return code == 0 ? "" : output.Length > 0 ? output : "The background daemon did not start. See fondationd.log.";
    }

    private async Task<DaemonEndpoint?> EnsureCoreAsync()
    {
        Set(DaemonState.Starting, "Starting fondationd");
        if (Text("FONDATION_DAEMON_URL") is { } text && Uri.TryCreate(text, UriKind.Absolute, out var url))
        {
            Set(DaemonState.Running, $"Daemon at {url.Authority}");
            return new DaemonEndpoint(url, ExplicitToken());
        }

        var chosen = Text("FONDATION_DAEMON_DATA_DIR");
        var task = chosen is null ? host.FindTask() : null;
        DataDirectory = chosen ?? task?.DataDirectory ?? DaemonFolder.DefaultPath;
        var folder = new DaemonFolder(DataDirectory);

        // Held by a daemon. Without a port yet it is starting: daemon.json comes once it listens.
        if (folder.IsLocked) return await AdoptAsync(folder, null).ConfigureAwait(false);

        if (task is not null)
        {
            log("starting the logon task");
            if (host.RunTask()) return await AdoptAsync(folder, null).ConfigureAwait(false);
            Set(DaemonState.Failed, @"Windows did not start the task \Fondation\fondationd");
            return null;
        }

        // The one this app started and lost sight of (a failed attempt before this one).
        Shutdown();
        if (Locate() is not { } program)
        {
            Set(DaemonState.NotFound, "fondationd.exe is not beside the app");
            return null;
        }
        var port = DaemonProbe.FreePort(savedPort() ?? PreferredPort);
        log($"starting {Path.GetFileName(program)} on port {port}");
        if (host.Start(program, DataDirectory, port) is not { } process)
        {
            Set(DaemonState.Failed, "Windows did not start fondationd.exe");
            return null;
        }
        owned = process;
        process.Exited += () => OnExited(process);
        return await AdoptAsync(folder, process).ConfigureAwait(false);
    }

    /// <summary>
    /// Waits for the daemon that owns the folder to answer. <paramref name="child"/>: the process
    /// just started, whose exit ends the wait unless another daemon took the folder first.
    /// </summary>
    private async Task<DaemonEndpoint?> AdoptAsync(DaemonFolder folder, IDaemonProcess? child)
    {
        var clock = Stopwatch.StartNew();
        TimeSpan? portSince = null;
        while (clock.Elapsed < StartLimit)
        {
            if (folder.LivePort is { } port)
            {
                if (await DaemonProbe.IsDaemonOfAsync(folder, port).ConfigureAwait(false))
                {
                    savePort(port);
                    Set(DaemonState.Running, $"Running on port {port}");
                    return new DaemonEndpoint(DaemonProbe.Url(port), folder.ReadToken());
                }
                portSince ??= clock.Elapsed;
                if (folder.IsLocked && clock.Elapsed - portSince > AnswerLimit)
                {
                    // It owns the folder, so a second daemon could not start; and nothing is sent
                    // to it until it proves who it is.
                    Set(DaemonState.Busy, "fondationd runs but does not answer");
                    return null;
                }
            }
            if (child is { HasExited: true } && !(child.ExitCode == ExitDataDirLocked && folder.IsLocked))
            {
                Set(DaemonState.Failed, child.ExitCode == ExitDataDirNotPrivate
                    ? $"Other accounts of this PC can write to {folder.Path}. fondationd.err.log has the command that makes it private."
                    : $"fondationd stopped at its start (code {child.ExitCode}). See fondationd.err.log.");
                return null;
            }
            await Task.Delay(PollEvery).ConfigureAwait(false);
        }
        Set(DaemonState.Failed, "fondationd did not start in time. See fondationd.err.log.");
        return null;
    }

    private void OnExited(IDaemonProcess process)
    {
        // Let go of at quit or for a new attempt: not ours to restart.
        if (Interlocked.CompareExchange(ref owned, null, process) != process) return;
        log($"fondationd ended with code {process.ExitCode}");
        OwnedExited?.Invoke();
    }

    private string? Text(string variable) => host.Variable(variable) is { Length: > 0 } v ? v : null;

    private string? ExplicitToken() =>
        Text("FONDATION_DAEMON_TOKEN_FILE") is { } file ? DaemonFolder.ReadToken(file)
        : Text("FONDATION_DAEMON_DATA_DIR") is { } dir ? new DaemonFolder(dir).ReadToken()
        : null;

    /// <summary>
    /// The program to start: <c>FONDATION_DEV_DAEMON</c>, else beside the app, else the folder
    /// docs/windows-daemon.md proposes. The launcher of the same folder goes first.
    /// </summary>
    private string? Locate()
    {
        if (LocateDaemon() is not { } daemon) return null;
        var launcher = Path.Combine(Path.GetDirectoryName(Path.GetFullPath(daemon))!, "fondationd-launcher.exe");
        return File.Exists(launcher) ? launcher : daemon;
    }

    private string? LocateDaemon()
    {
        string?[] candidates =
        [
            Text("FONDATION_DEV_DAEMON"),
            Path.Combine(AppContext.BaseDirectory, "fondationd.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Fondation", "bin", "fondationd.exe"),
        ];
        return candidates.FirstOrDefault(File.Exists);
    }

    private void Set(DaemonState state, string detail)
    {
        Status = new DaemonStatus(state, detail);
        log($"daemon {state}: {detail}");
        StatusChanged?.Invoke(Status);
    }
}
