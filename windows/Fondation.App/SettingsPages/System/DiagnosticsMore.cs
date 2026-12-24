using System.Text.Json;
using Fondation.App.Controls;
using Fondation.App.Core;
using Fondation.App.Platform;
using Fondation.App.Settings;
using Fondation.App.Theme;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using uniffi.fondation_client_core;

namespace Fondation.App.SettingsPages;

/// <summary>The counters of the daemon and of what it runs, every 3 s (ResourceMonitorPanel).</summary>
public sealed partial class ResourceMonitorPanel : LivePanel
{
    private const string Path = "/api/diagnostics/telemetry";
    private readonly AppServices services;
    private JsonElement? now;
    private string error = "";
    private bool retrying;

    public ResourceMonitorPanel(AppServices services) : base(TimeSpan.FromSeconds(3))
    {
        this.services = services;
        Draw();
    }

    protected override async Task ReadAsync()
    {
        using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        var answer = await services.Core.GetAsync(Path, stop.Token);
        if (answer.Json is { ValueKind: JsonValueKind.Object } o) (now, error) = (o, "");
        else error = Texts.Tele_NoAnswer;
        Draw();
    }

    private async Task RetryAsync()
    {
        retrying = true;
        Draw();
        var answer = await services.Core.PostAsync(Path + "/restart");
        retrying = false;
        await ReadAsync();
        if (answer.Ok) return;
        error = Texts.Tele_RetryFailed;
        Draw();
    }

    private static JsonElement Part(JsonElement? o, string key) => o is { ValueKind: JsonValueKind.Object } v && v.TryGetProperty(key, out var p) ? p : default;
    private static double Number(JsonElement o, string key) => Part(o, key) is { ValueKind: JsonValueKind.Number } n ? n.GetDouble() : 0;
    private static string Word(JsonElement o, string key) => Part(o, key) is { ValueKind: JsonValueKind.String } s ? s.GetString()! : "";

    /// <summary>In units of 1024, as memory is counted.</summary>
    internal static string Bytes(double b)
    {
        string[] units = ["bytes", "KB", "MB", "GB", "TB"];
        var u = 0;
        while (b >= 1024 && u < units.Length - 1) { b /= 1024; u++; }
        return u == 0 ? $"{b:0} bytes" : $"{(b < 10 && u > 1 ? DiagnosticsSheet.Show1(b) : $"{b:0}")} {units[u]}";
    }

    internal static string CpuTime(double ms)
    {
        var s = ms / 1000;
        if (s < 60) return DiagnosticsSheet.Show1(s) + "s";
        return s < 3600 ? $"{Math.Floor(s / 60):0}m {Math.Floor(s % 60):0}s" : $"{Math.Floor(s / 3600):0}h {Math.Floor(s / 60 % 60):0}m";
    }

    private void Draw()
    {
        var all = Part(now, "aggregate");
        var health = Part(now, "health");
        var native = Word(Part(health, "native"), "status") == "ok";
        var refresh = SoftButton.OfIcon(AppIcon.Refresh, Texts.Tele_RefreshTip, () => _ = ReadAsync(), 24, 14, "SettingsMuted").Named(Texts.Tele_Refresh);
        var badge = now is null ? null : Kit.Box(Kit.Text(Texts.Tele_Native, 11, native ? "Done" : "Amber", FontWeights.Medium), "SettingsFill", radius: 4, padding: new Thickness(6, 1, 6, 1));
        var age = now is null ? Texts.Tele_Waiting : Ago.Long((long)Number(now.Value, "readAt"), DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        string Or(string value) => now is null ? "..." : value;
        Border Tile(string title, string value, string detail) => Kit.Box(Kit.Column(3, Kit.Text(title, 11, "SettingsMuted"), Kit.Text(Or(value), 15, "SettingsStrong", FontWeights.SemiBold, mono: true), Kit.Text(now is null ? "" : detail, 11, "SettingsMuted").Tip(detail)), "SettingsFill", radius: 8, padding: new Thickness(12));
        var thermal = Word(Part(now, "power"), "thermalState") is { Length: > 0 } state ? state : Texts.Tele_Unknown;
        var tiles = new CardGrid(240, 12);
        foreach (var t in new[]
        {
            Tile(Texts.Diag_Cpu, DiagnosticsSheet.Percent(Number(all, "currentCpuPercent")), Texts.Tele_CpuTime.Fill(("time", CpuTime(Number(all, "cpuTimeMs"))))),
            Tile(Texts.Diag_Resident, Bytes(Number(all, "currentRssBytes")), Texts.Tele_Peaks.Fill(("bytes", Bytes(Number(all, "peakRssBytes"))))),
            Tile(Texts.Tele_Count, $"{Number(all, "processCount"):0}", Texts.Tele_Starts.Fill(("starts", Number(all, "processStarts")), ("exits", Number(all, "processExits")))),
            Tile(Texts.Tele_ReadRate, Bytes(Number(all, "ioReadBytesPerSecond")) + "/s", Texts.Tele_Observed.Fill(("bytes", Bytes(Number(all, "ioReadBytes"))))),
            Tile(Texts.Tele_WriteRate, Bytes(Number(all, "ioWriteBytesPerSecond")) + "/s", Texts.Tele_Observed.Fill(("bytes", Bytes(Number(all, "ioWriteBytes"))))),
            Tile(Texts.Tele_Speed, Part(now, "speedLimitPercent") is { ValueKind: JsonValueKind.Number } speed ? $"{speed.GetInt32()}%" : Texts.Tele_Unknown, Texts.Tele_Thermal.Fill(("state", thermal))),
        }) tiles.Children.Add(t);
        var column = Kit.Column(16, Kit.Column(10, Kit.Line(8, ("*", DiagnosticsSheet.Title(Texts.Diag_Monitor)), ("Auto", badge), ("Auto", Kit.Text(age, 11, "SettingsMuted")), ("Auto", refresh)), DiagnosticsSheet.Muted(Texts.Tele_Detail),
            DiagnosticsSheet.Muted(now is null ? Texts.Tele_Every : Texts.Diag_OnDemand, 11), error.Length == 0 ? null : Kit.Text(error, 12, "ErrorText", wrap: true), tiles), Host(health, native), Tree());
        // The page is made again every 3 s: the place of the reader is in the sheet around it.
        Content = column;
    }

    private StackPanel Host(JsonElement health, bool native)
    {
        var retry = now is not null && native && error.Length == 0 ? null : SoftButton.Action(retrying ? Texts.Tele_Working : Texts.Tele_Retry, () => _ = RetryAsync(), height: 24).With(b => b.IsEnabled = !retrying);
        StackPanel Part2(string title, string none, bool there, params (string Name, string Value)[] rows) => Kit.Column(6, [Kit.Text(title, 12, "SettingsStrong", FontWeights.Medium), .. there
            ? rows.Select(r => (UIElement)Kit.Line(8, ("*", Kit.Text(r.Name, 12, "SettingsMuted")), ("Auto", Kit.Text(r.Value, 12, "SettingsStrong")))) : [DiagnosticsSheet.Muted(none)]]);
        var power = Part(now, "power");
        string Choice(string key, string yes, string no) => Word(power, key) switch { "true" => yes, "false" => no, _ => Texts.Tele_Unknown };
        var idle = Choice("idle", Texts.Tele_Idle, Texts.Tele_Active) + (Part(power, "idleSeconds") is { ValueKind: JsonValueKind.Number } s ? $" · {s.GetDouble():0}s" : "");
        var session = Part(power, "suspended").ValueKind == JsonValueKind.True ? Texts.Tele_Suspended : Choice("locked", Texts.Tele_Locked, Texts.Tele_Unlocked);
        return Kit.Column(10, Kit.Line(8, ("*", DiagnosticsSheet.Title(Texts.Tele_Host)), ("Auto", retry)), Kit.Box(Kit.Line(24,
            ("*", Part2(Texts.Tele_HostState, Texts.Tele_Waiting, power.ValueKind == JsonValueKind.Object, (Texts.Tele_Power, Choice("onBattery", Texts.Tele_Battery, Texts.Tele_External)), (Texts.Tele_LowPower, Choice("lowPowerMode", Texts.Tele_Enabled, Texts.Tele_Disabled)),
                (Texts.Tele_Idle, idle), (Texts.Tele_Session, session), (Texts.Tele_ThermalRow, Word(power, "thermalState") is { Length: > 0 } t ? t : Texts.Tele_Unknown))),
            ("*", Part2(Texts.Tele_Health, Texts.Tele_WaitingHealth, health.ValueKind == JsonValueKind.Object, (Texts.Tele_NativeRow, native ? Texts.Tele_Healthy : Texts.Tele_Unavailable), (Texts.Tele_Time, Texts.Tele_Ms.Fill(("n", $"{Number(health, "collectionDurationMicros") / 1000:0}"))),
                (Texts.Tele_Scan, Texts.Tele_Retained.Fill(("kept", Number(health, "retainedProcessCount")), ("scanned", Number(health, "scannedProcessCount")))), (Texts.Tele_Inaccessible, $"{Number(health, "inaccessibleProcessCount"):0}"), (Texts.Tele_Restarts, $"{Number(health, "restartCount"):0}")))),
            "SettingsFill", radius: 8, padding: new Thickness(12)));
    }

    private StackPanel Tree()
    {
        double[] widths = [0, 86, 46, 62, 62, 66, 66, 70, 70, 52];
        string[] heads = [Texts.Diag_Process, Texts.Tele_Category, Texts.Diag_CpuColumn, Texts.Diag_CpuTime, Texts.Diag_Memory, Texts.Tele_ReadS, Texts.Tele_WriteS, Texts.Tele_ReadTotal, Texts.Tele_WriteTotal, Texts.Diag_Pid];
        var body = new StackPanel();
        if (Part(now, "processes") is { ValueKind: JsonValueKind.Array } list) foreach (var p in list.EnumerateArray())
        {
            var (command, kind) = (Word(p, "command"), Word(p, "category"));
            var name = DiagnosticsSheet.NameOf(command);
            var category = kind switch { "server" => Texts.Tele_Server, "provider" => Texts.Tele_Provider, "terminal" => Texts.Tele_Terminal, "backendChild" => Texts.Tele_Backend, _ => Texts.Tele_Unknown };
            string[] values = [category, DiagnosticsSheet.Percent(Number(p, "cpuPercent")), CpuTime(Number(p, "cpuTimeMs")), Bytes(Number(p, "rssBytes")), Bytes(Number(p, "ioReadBytesPerSecond")) + "/s", Bytes(Number(p, "ioWriteBytesPerSecond")) + "/s",
                Bytes(Number(p, "ioReadBytes")), Bytes(Number(p, "ioWriteBytes")), $"{Number(p, "pid"):0}"];
            body.Children.Add(DiagnosticsSheet.Line(24, [(0, Kit.Text(name, 11, "SettingsStrong", mono: true).Tip(command).Named((kind == "server" ? Texts.Tele_Root : Texts.Diag_Child).Fill(("name", name)))),
                .. values.Select((v, i) => (widths[i + 1], (UIElement?)(i == 0 ? DiagnosticsSheet.Cell(v, size: 11) : DiagnosticsSheet.Right(v, size: 11))))]));
        }
        return Kit.Column(6, Kit.Line(8, ("*", DiagnosticsSheet.Title(Texts.Tele_Tree)), ("Auto", Kit.Text(Texts.Tele_Identity, 11, "SettingsMuted"))), body.Children.Count == 0 ? DiagnosticsSheet.Muted(Texts.Tele_WaitingNative)
            : DiagnosticsSheet.Box(Kit.Column(0, DiagnosticsSheet.Line(24, [.. heads.Select((h, i) => (widths[i], (UIElement?)DiagnosticsSheet.Head(h, i > 1)))]), Kit.Rule("SettingsRowDivider"), body)));
    }
}

/// <summary>The errors that ended the app or nearly did, on this PC only unless they are shared (CrashReportsPanel).</summary>
public sealed partial class CrashesPanel : UserControl
{
    private readonly AppServices services;
    private readonly ContentPresenter list = new() { HorizontalContentAlignment = HorizontalAlignment.Stretch };
    private string? file;

    public CrashesPanel(AppServices services)
    {
        this.services = services;
        IsTabStop = false;
        var copy = SoftButton.Action(Texts.Crash_Copy, height: 24, icon: AppIcon.Copy).Id("fd.diagnostics.crashes.copy");
        copy.IsEnabled = false;
        var exports = new ContentPresenter { HorizontalContentAlignment = HorizontalAlignment.Stretch };
        Content = Kit.Column(14, Share(), exports, Kit.Line(8, ("*", DiagnosticsSheet.Muted(Texts.Crash_Kept)), ("Auto", copy)), list);
        DrawExport(exports, false, "");
        Loaded += async (_, _) =>
        {
            var crashes = await Task.Run(() => CrashLog.Records?.Crashes() ?? []);
            copy.IsEnabled = true;
            copy.Does(() => { if (services.Copy(Rust.CrashReportText(crashes, AboutPage.AppVersion, CrashLog.App.build), "")) ((TextBlock)((StackPanel)copy.Content).Children[^1]).Text = Texts.Crash_Copied; });
            Fill(crashes);
        };
    }

    private void Fill(List<DiagnosticRecord> all)
    {
        var recent = all.Where(c => c.atMs > DateTimeOffset.UtcNow.AddDays(-30).ToUnixTimeMilliseconds()).ToList();
        if (recent.Count == 0) { list.Content = DiagnosticsSheet.Muted(Texts.Crash_None).With(t => { t.HorizontalAlignment = HorizontalAlignment.Center; t.Margin = new Thickness(0, 46, 0, 46); }); return; }
        list.Content = Kit.Column(6, [.. recent.Select(c => Kit.Box(Kit.Column(3,
            [Kit.Text(Texts.Crash_Line.Fill(("date", services.Clock.Full(c.atMs)), ("version", c.appVersion), ("build", c.build)), 12, "SettingsMuted"),
                Kit.Text(c.summary, 13, "SettingsStrong", FontWeights.Medium, wrap: true).With(t => { t.MaxLines = 2; t.IsTextSelectionEnabled = true; }), .. c.frames.Take(4).Select(f => Kit.Text(f, 11, "SettingsMuted", mono: true))]), "SettingsFill", radius: 8, padding: new Thickness(8)))]);
    }

    private Border Share()
    {
        var can = CrashLog.UploadUrl is not null;
        var rows = new Rows(services);
        var on = rows.Bool(CrashLog.ShareKey);
        return Kit.Box(Kit.Line(12, ("*", Kit.Column(2, Kit.Text(Texts.Crash_Share, 13, "SettingsStrong", FontWeights.Medium), DiagnosticsSheet.Muted(can ? Texts.Crash_ShareDetail : Texts.Crash_ShareNone))),
            ("Auto", Rows.Live(on, (v, set) => Fields.Switch(v && can, x => { set(x); if (x) _ = CrashLog.UploadAsync(services, TimeSpan.FromSeconds(5)); }, Texts.Crash_Share).With(s => s.IsEnabled = can)))), "SettingsFill", radius: 8, padding: new Thickness(10));
    }

    private void DrawExport(ContentPresenter at, bool busy, string error)
    {
        var go = SoftButton.Action(busy ? Texts.Crash_Exporting : Texts.Crash_Export, async () =>
        {
            DrawExport(at, true, "");
            var (made, wrong) = await CrashLog.ExportAsync(services);
            file = made ?? file;
            DrawExport(at, false, wrong);
        }, icon: AppIcon.Download).Id("fd.diagnostics.export");
        go.IsEnabled = !busy;
        at.Content = Kit.Column(6, Kit.Line(8, ("*", DiagnosticsSheet.Muted(Texts.Crash_ExportDetail)), ("Auto", file is null || busy ? null : SoftButton.Action(Texts.Crash_Show, () => RepositoriesSection.Reveal(file), icon: AppIcon.Folder).Id("fd.diagnostics.show")), ("Auto", go)),
            error.Length == 0 ? null : Kit.Text(Texts.Crash_ExportFailed.Fill(("error", error)), 12, "ErrorText", wrap: true));
    }
}

/// <summary>
/// The errors of the app on this PC, in its own folder, redacted by the core before they are kept. There is no MetricKit
/// here: an error that nobody handled is written down on its way out.
/// </summary>
internal static class CrashLog
{
    public const string ShareKey = "diagnostics.shareCrashReports";

    public static ReportUser User { get; } = new(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), Environment.UserName);
    public static ReportApp App { get; } = new("windows", Environment.OSVersion.Version.ToString(3), AboutPage.AppVersion, AboutPage.AppVersion);

    /// <summary>Null when its folder cannot be made.</summary>
    public static DiagnosticRecords? Records { get; } = Open();

    /// <summary>Where shared reports go; null in a build without an address.</summary>
    public static string? UploadUrl { get; } = Rust.DiagnosticsUploadUrl(Environment.GetEnvironmentVariable("FONDATION_DIAGNOSTICS_UPLOAD_URL"));

    private static DiagnosticRecords? Open()
    {
        try { Directory.CreateDirectory(AppPaths.Core); return new DiagnosticRecords(AppPaths.Core, User); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return null; }
    }

    /// <summary>Called while the app may be about to end: it must not throw.</summary>
    public static void Save(Exception error)
    {
        try
        {
            var at = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var detail = error.ToString();
            var frames = (error.StackTrace ?? "").Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0).Take(12).ToList();
            Records?.Save([new(Rust.DiagnosticId(at, detail), DiagnosticKind.Crash, at, App.appVersion, App.build, $"{error.GetType().Name}: {error.Message}", frames, detail, "app")]);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ObjectDisposedException or uniffi.fondation_client_core.InternalException) { }
    }

    public static async Task UploadAsync(AppServices services, TimeSpan wait)
    {
        await Task.Delay(wait);
        if (UploadUrl is not { } url || Records is not { } records || services.Core.Native is not { } client || !services.Prefs.Bool(ShareKey)) return;
        await client.UploadDiagnostics(records, App, url);
    }

    /// <summary>A zip in the folder Downloads: reports, the end of the logs, the versions. The core takes out what names a person or a secret.</summary>
    public static async Task<(string? File, string Error)> ExportAsync(AppServices services)
    {
        if (Records is not { } records) return (null, AppPaths.Core);
        var attachments = new List<ReportAttachment>();
        if (services.Core.Native is { } client && services.Core.Connection == CoreConnection.Online && await client.MachineDiagnostics() is { } machine) attachments.Add(machine);
        var data = services.Session.Supervisor.DataDirectory;
        var sharing = services.Prefs.Bool(ShareKey);
        return await Task.Run<(string?, string)>(() =>
        {
            foreach (var path in new[] { AppPaths.Log, Path.Combine(data, "fondationd.log"), Path.Combine(data, "fondationd.err.log"), Path.Combine(data, "logs", "fondationd.log") }.Where(File.Exists))
            {
                if (Rust.LogTail(path) is { } tail) attachments.Add(new(Path.GetFileName(path), tail));
            }
            if (Rust.ExportDiagnostics(records, [], attachments, new(App, sharing, UploadUrl is not null, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds())) is not { } made) return (null, "");
            try
            {
                var folder = Path.Combine(User.home, "Downloads");
                if (!Directory.Exists(folder)) folder = User.home;
                var file = Path.Combine(folder, made.fileName);
                File.WriteAllBytes(file, made.zip);
                return (file, "");
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return (null, e.Message); }
        });
    }
}
