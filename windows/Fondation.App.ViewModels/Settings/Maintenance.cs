using System.Text.Json;
using System.Text.RegularExpressions;
using Fondation.App.Composer;
using Fondation.App.Core;
using Fondation.App.Shell;

namespace Fondation.App.Settings;

/// <summary>
/// When work that nobody asked for may run (BackgroundActivity): the profile, or in "advanced" a policy and the
/// intervals the user chose.
/// </summary>
public static class BackgroundActivity
{
    public const string ProfileKey = "pref.maint.backgroundProfile", PolicyKey = "pref.maint.backgroundPolicy", ActiveKey = "pref.maint.hostPowerActiveSecs", IdleKey = "pref.maint.hostPowerIdleSecs",
        HealthKey = "pref.providers.healthIntervalSecs";

    public static readonly IReadOnlyList<string> Keys = [ProfileKey, PolicyKey, ActiveKey, IdleKey, HealthKey];

    /// <summary><c>balanced</c>, <c>performance</c>, <c>battery-saver</c> or <c>advanced</c>; "saver" is an old name.</summary>
    public static string Profile(Prefs prefs) => prefs.Text(ProfileKey) switch { "performance" => "performance", "saver" or "battery-saver" => "battery-saver", "advanced" => "advanced", _ => "balanced" };

    public static string Policy(Prefs prefs) => prefs.Text(PolicyKey) is "performance" or "battery-saver" ? prefs.Text(PolicyKey) : "balanced";

    public static bool IsChanged(Prefs prefs) => Profile(prefs) != "balanced" || Policy(prefs) != "balanced" || prefs.Number(ActiveKey) != 15 || prefs.Number(IdleKey) != 60 || prefs.Number(HealthKey) != 300;

    public static void Reset(Prefs prefs)
    {
        foreach (var k in Keys) prefs.Reset(k);
    }

    public static void ResetTuning(Prefs prefs)
    {
        foreach (var k in Keys.Where(k => k != ProfileKey)) prefs.Reset(k);
    }

    /// <summary>What the PC says of itself.</summary>
    public sealed record Host(bool AppInFront, bool Locked, bool EnergySaver, bool OnBattery);

    public static bool Allows(Prefs prefs, Host host)
    {
        var profile = Profile(prefs) is "advanced" ? Policy(prefs) : Profile(prefs);
        if (profile == "performance") return true;
        return host is { AppInFront: true, Locked: false, EnergySaver: false } && (profile != "battery-saver" || !host.OnBattery);
    }

    /// <summary>How long until the PC is asked again, never under 5 s.</summary>
    public static TimeSpan Interval(Prefs prefs, bool appInFront) => TimeSpan.FromSeconds(Math.Max(5, prefs.Number(appInFront ? ActiveKey : IdleKey, appInFront ? 15 : 60)));
}

public sealed record CleanupPart(int Removed, int Kept, int Failed, long Bytes);

/// <summary>What a clean up did, as <c>pref.storage.lastCleanupReport</c> keeps it.</summary>
public sealed record CleanupReport(long FinishedAtMs, CleanupPart Logs, CleanupPart Browser);

/// <summary>Old captures of the browser and old logs of this PC, and the room of the database (SettingsPagesSystem.swift). UI thread.</summary>
public sealed partial class StorageCleanup(AppModel app)
{
    public const string BrowserKey = "pref.maint.deleteBrowserArtifactsDays", LogsKey = "pref.maint.deleteLogsDays", LastKey = "pref.maint.lastCleanup", ReportKey = "pref.storage.lastCleanupReport";

    public event Action? Changed;
    public bool Running { get; private set; }
    public int BrowserDays => (int)app.Prefs.Number(BrowserKey);
    public int LogDays => (int)app.Prefs.Number(LogsKey);

    /// <summary>The captures of the browser of the app.</summary>
    public string BrowserFolder { get; init; } = Path.Combine(AppPaths.Root, "BrowserArtifacts");

    /// <summary>Where the app and its daemon write their logs.</summary>
    public IReadOnlyList<string> LogFolders { get; init; } = [AppPaths.Root, app.Session.Supervisor.DataDirectory, Path.Combine(app.Session.Supervisor.DataDirectory, "logs")];

    public CleanupReport? Last
    {
        get
        {
            try { return app.Prefs.Text(ReportKey) is { Length: > 0 } json ? JsonSerializer.Deserialize<CleanupReport>(json) : null; }
            catch (JsonException) { return null; }
        }
    }

    public string? LastText(long nowMs)
    {
        if (Last is not { } last) return null;
        var failed = last.Logs.Failed + last.Browser.Failed;
        return Texts.Maint_LastRun.Fill(("when", Ago.Long(last.FinishedAtMs, nowMs)), ("bytes", FileSize.Of(last.Logs.Bytes + last.Browser.Bytes)))
            + (failed == 0 ? "" : failed == 1 ? Texts.Maint_OneLeft : Texts.Maint_ManyLeft.Fill(("n", failed)));
    }

    public async Task RunAsync()
    {
        if (Running) return;
        Running = true;
        Changed?.Invoke();
        var now = DateTime.UtcNow;
        var (browserDays, logDays) = (BrowserDays, LogDays);
        var (browser, logs) = await Task.Run(() => (Clean(Items(BrowserFolder), browserDays, now), Clean(LogFolders.Distinct(StringComparer.OrdinalIgnoreCase).SelectMany(OldLogs), logDays, now)));
        if (app.Core.Connection == CoreConnection.Online) await app.Core.PostAsync("/api/diagnostics/reclaim");
        else app.Toasts.Show(ToastKind.Error, Texts.Maint_CleanupFailed.Fill(("machine", app.Core.Shell?.EnvironmentName is { Length: > 0 } n ? n : Texts.Daemon_ThisPc)), Texts.Maint_NotConnected);
        int removed = browser.Removed + logs.Removed, kept = browser.Kept + logs.Kept, failed = browser.Failed + logs.Failed;
        app.Prefs.Set(LastKey, (failed > 0 ? Texts.Maint_CountsFailed.Fill(("failed", failed)) : Texts.Maint_Counts).Fill(("removed", removed), ("kept", kept)));
        app.Prefs.Set(ReportKey, JsonSerializer.Serialize(new CleanupReport(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), logs, browser)));
        Running = false;
        Changed?.Invoke();
    }

    /// <summary>app.log.1, server.trace.1.ndjson, fondationd.log.3.gz: never a log that is still written, nor any other file.</summary>
    [GeneratedRegex(@"(\.log|\.ndjson)(\.\d+)?\.gz$|\.log\.\d+$|\.ndjson\.\d+$|\.\d+\.(log|ndjson)$", RegexOptions.IgnoreCase)] private static partial Regex Rotated();

    internal static bool IsOldLog(string name) => Rotated().IsMatch(name);

    private static IEnumerable<FileSystemInfo> OldLogs(string folder) => Items(folder).Where(i => i is FileInfo && IsOldLog(i.Name));

    private static IReadOnlyList<FileSystemInfo> Items(string folder)
    {
        try { return Directory.Exists(folder) ? [.. new DirectoryInfo(folder).EnumerateFileSystemInfos()] : []; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return []; }
    }

    private static CleanupPart Clean(IEnumerable<FileSystemInfo> items, int days, DateTime now)
    {
        int removed = 0, kept = 0, failed = 0;
        long bytes = 0;
        // A rule that is off touches nothing.
        if (days <= 0) return new(0, 0, 0, 0);
        foreach (var i in items)
        {
            try
            {
                if (i.LastWriteTimeUtc > now.AddDays(-days)) { kept++; continue; }
                // A link goes, what it points to stays.
                var link = i.Attributes.HasFlag(FileAttributes.ReparsePoint);
                var size = i is FileInfo f ? f.Length : link ? 0 : ((DirectoryInfo)i).EnumerateFiles("*", SearchOption.AllDirectories).Sum(x => x.Length);
                if (i is DirectoryInfo d && !link) d.Delete(true); else i.Delete();
                removed++;
                bytes += size;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { failed++; }
        }
        return new(removed, kept, failed, bytes);
    }
}
