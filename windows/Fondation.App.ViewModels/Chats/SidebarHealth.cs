using System.Diagnostics;
using System.Runtime.InteropServices;
using Fondation.App.Core;
using Fondation.App.Shell;
using uniffi.fondation_client_core;

namespace Fondation.App.Chats;

/// <summary>What asks for the user at the foot of the sidebar, the most urgent first.</summary>
public enum HealthIssue { None, Connection, Memory, Providers, CheckFailed, Update }

/// <summary>
/// The health of the machine for the line at the foot of the sidebar (HostHealth, SidebarHealthFooter of
/// ShellViews.swift): the connection, the memory of the PC, accounts to set up, a newer daemon on the disk.
/// Lives on the UI thread.
/// </summary>
public sealed class SidebarHealth
{
    public const string DismissedKey = "fondation.shell.dismissedProviders";
    public const int CountdownFrom = 5;
    private static readonly TimeSpan LeastCheck = TimeSpan.FromMilliseconds(400);
    private readonly AppModel app;
    private readonly ProviderBook providers;
    private readonly Func<string?> daemonOnDisk;
    private readonly Func<bool> memoryIsLow;
    private bool failDismissed, later, untilClear;
    private DateTime untilTime;
    private DateTime? restarting;

    public SidebarHealth(AppModel app, ProviderBook providers, Func<string?>? daemonOnDisk = null, Func<bool>? memoryIsLow = null)
    {
        this.app = app;
        this.providers = providers;
        this.daemonOnDisk = daemonOnDisk ?? VersionOnDisk;
        this.memoryIsLow = memoryIsLow ?? LowMemory;
        providers.Changed += () => Changed?.Invoke();
        app.Facts.Changed += () => Changed?.Invoke();
        app.Shell.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(ShellViewModel.Link)) Changed?.Invoke(); };
    }

    public event Action? Changed;

    public bool Checking { get; private set; }
    public bool CheckFailed { get; private set; }
    public string? DiskVersion { get; private set; }
    public bool Pressure { get; private set; }

    /// <summary>Seconds before the restart; null: none is asked for.</summary>
    public int? Countdown { get; private set; }
    public bool Restarting => restarting is not null;

    /// <summary>Whole minutes since the restart.</summary>
    public int Waited => restarting is { } from ? (int)(DateTime.UtcNow - from).TotalMinutes : 0;

    public string RunningVersion => app.Facts.Machine?.Version ?? "?";

    internal List<ProviderInfo> ToSetUp => providers.List.FindAll(p => !p.available);

    private string Signature => string.Join(',', ToSetUp.Select(p => p.instanceId).Order(StringComparer.Ordinal));

    public HealthIssue Issue
    {
        get
        {
            if (app.Shell.Link.Phase != LinkPhase.Connected) return HealthIssue.Connection;
            if (Pressure && !untilClear && untilTime <= DateTime.Now) return HealthIssue.Memory;
            if (ToSetUp.Count > 0 && app.Prefs.Text(DismissedKey) != Signature) return HealthIssue.Providers;
            if (CheckFailed && !failDismissed && !Checking) return HealthIssue.CheckFailed;
            return DiskVersion is { } disk && RunningVersion is not "?" and var run && disk != run && !later ? HealthIssue.Update : HealthIssue.None;
        }
    }

    public string ProvidersTitle => ToSetUp is [var one] ? Texts.Health_NeedsSetup.Fill(("label", one.label)) : Texts.Health_NeedSetup.Fill(("count", ToSetUp.Count));

    internal IReadOnlyList<ThreadView> Working => [.. app.Facts.Threads.Where(t => Rust.IsRunWorking(t.status))];

    /// <summary>Looks at the memory of the PC; call it every few seconds.</summary>
    public void Look()
    {
        var low = memoryIsLow();
        if (low == Pressure) return;
        Pressure = low;
        if (!low) untilClear = false;
        app.Shell.Sidebar.LowMemory = low;
        if (app.Facts.Machine?.Memory is { Length: > 0 } memory) app.Shell.Sidebar.MemoryText = memory;
        Changed?.Invoke();
    }

    public void DismissMemory(DateTime? until)
    {
        if (until is { } at) untilTime = at; else untilClear = true;
        Changed?.Invoke();
    }

    public void DismissProviders()
    {
        app.Prefs.Set(DismissedKey, Signature);
        Changed?.Invoke();
    }

    public void DismissFailure()
    {
        failDismissed = true;
        Changed?.Invoke();
    }

    public void UpdateLater()
    {
        later = true;
        Changed?.Invoke();
    }

    public async Task CheckAsync()
    {
        if (Checking) return;
        Checking = true;
        Changed?.Invoke();
        var least = Task.Delay(LeastCheck);
        DiskVersion = await Task.Run(daemonOnDisk);
        await least;
        CheckFailed = DiskVersion is null;
        if (CheckFailed) failDismissed = false;
        Checking = false;
        Changed?.Invoke();
    }

    // Update everything

    public void StartCountdown()
    {
        Countdown = CountdownFrom;
        Changed?.Invoke();
    }

    /// <summary>Cancel: stops the count. False: nothing to stop, the dialog closes.</summary>
    public bool Cancel()
    {
        if (Countdown is null) return false;
        Countdown = null;
        Changed?.Invoke();
        return true;
    }

    /// <summary>Each second. True: the new daemon answers, the dialog closes.</summary>
    public bool Tick()
    {
        if (Countdown is { } left)
        {
            Countdown = left > 1 ? left - 1 : null;
            if (Countdown is null) Restart();
            Changed?.Invoke();
            return false;
        }
        if (restarting is not { } from) return false;
        var back = app.Shell.Link.Phase == LinkPhase.Connected && (DiskVersion is null || RunningVersion == DiskVersion) && DateTime.UtcNow - from > TimeSpan.FromSeconds(2);
        if (back) restarting = null;
        Changed?.Invoke();
        return back;
    }

    private void Restart()
    {
        restarting = DateTime.UtcNow;
        var supervisor = app.Session.Supervisor;
        if (supervisor.IsKeptReachable) _ = app.Core.PostAsync("/api/host/relaunch", new { target = "daemon" });
        else supervisor.Shutdown();
        app.Session.Retry();
    }

    /// <summary>For a terminal, when the daemon does not come back.</summary>
    public string RelaunchCommand => app.Session.Supervisor.IsKeptReachable
        ? "schtasks /Run /TN \"Fondation\\fondationd\"" : $"\"{Path.Combine(AppContext.BaseDirectory, "fondationd-launcher.exe")}\" up --data-dir \"{app.Session.Supervisor.DataDirectory}\"";

    private static string? VersionOnDisk()
    {
        var program = Path.Combine(AppContext.BaseDirectory, "fondationd.exe");
        if (!File.Exists(program)) return null;
        try
        {
            using var p = Process.Start(new ProcessStartInfo(program, "--version") { RedirectStandardOutput = true, CreateNoWindow = true, UseShellExecute = false });
            var words = p!.StandardOutput.ReadToEnd().Split([' ', '\n', '\r'], StringSplitOptions.RemoveEmptyEntries);
            p.WaitForExit(5000);
            // "fondationd 0.1.0 (e8f3ae3b0add)".
            return words.FirstOrDefault(w => char.IsAsciiDigit(w[0]));
        }
        catch (Exception e) when (e is System.ComponentModel.Win32Exception or InvalidOperationException) { return null; }
    }

    private static nint notification;

    private static bool LowMemory()
    {
        if (notification == 0) notification = CreateMemoryResourceNotification(0);
        return notification != 0 && QueryMemoryResourceNotification(notification, out var low) && low;
    }

    [DllImport("kernel32.dll")]
    private static extern nint CreateMemoryResourceNotification(int type);

    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool QueryMemoryResourceNotification(nint handle, [MarshalAs(UnmanagedType.Bool)] out bool state);
}
